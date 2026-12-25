// Copyright (C) 2026 Gwokhou
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import ApplicationServices
import OSLog

final class DockController {
    enum RefreshReason: String {
        case launch = "Launch"
        case manual = "Manual retry"
        case toggle = "Locking toggled"
        case permissions = "Permissions changed"
        case displays = "Displays changed"
        case wake = "Wake / unlock"
        case dockLaunch = "Dock launched"
    }

    var onChange: (() -> Void)?
    private(set) var enabled = true
    private(set) var status = DockStatus.starting
    private(set) var targetName = "Waiting for a display"
    private(set) var blockedMoves = 0
    private(set) var lastReason = RefreshReason.launch
    var menuOpen = false

    private let logger = Logger(subsystem: "local.g.lockdog", category: "Dock")
    private let eventTag: Int64 = 0x4C6F636B446F67
    private var layout: [Display] = [] {
        didSet {
            let external = layout.first { CGDisplayIsBuiltin($0.id) == 0 }
            targetName = external?.name ?? layout.first?.name ?? "No display detected"
        }
    }
    private var target: Display?
    private var guardEdges: [CGRect] = []
    private var destination: CGPoint?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var recoveryTimer: Timer?
    private var settleWork: DispatchWorkItem?
    private let dockQueue = DispatchQueue(label: "local.g.lockdog.position", qos: .userInitiated)
    private var pendingCheck: UUID?
    private let waitWindow: TimeInterval = 20
    private var idleRequired: TimeInterval = 0
    private var retryDelay: TimeInterval = 0
    private var retryAfter: TimeInterval = 0
    private var canRetryMove = false
    private var waitDeadline: TimeInterval = 0
    private var finalWait = false
    private var migrationBegan: TimeInterval = 0
    private var originalCursor: CGPoint?
    private var previousMotionPoint: CGPoint?
    private var nextDockCheck: TimeInterval = 0
    private var lastInput = ProcessInfo.processInfo.systemUptime
    private var sleeping = false

    private var keyboardIdle: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
    }

    private var dockAtBottom: Bool {
        (CFPreferencesCopyAppValue("orientation" as CFString, "com.apple.dock" as CFString) as? String ?? "bottom") == "bottom"
    }

    init() {
        NotificationCenter.default.addObserver(self, selector: #selector(displayChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(willSleep), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(didWake), name: name, object: nil)
        }
        workspace.addObserver(self, selector: #selector(applicationLaunched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
    }

    func toggle() {
        enabled.toggle()
        refresh(reason: .toggle)
    }

    func refresh(reason: RefreshReason) {
        stop()
        lastReason = reason
        target = nil
        destination = nil
        guardEdges = []

        let displays = Display.connected()
        layout = displays
        guard enabled else { setStatus(.paused); return }
        guard !sleeping else { setStatus(.sleeping); return }
        guard displays.count > 1 else { setStatus(.singleDisplay); return }
        let external = displays.filter { CGDisplayIsBuiltin($0.id) == 0 }
        guard external.count == 1, let selected = external.first else {
            setStatus(.unsupportedDisplays)
            return
        }
        target = selected
        guard dockAtBottom else { setStatus(.wrongOrientation); return }
        guard NSScreen.screensHaveSeparateSpaces else {
            setStatus(.sharedSpaces)
            return
        }
        guard let edge = selected.exposedBottomEdges(among: displays).filter({ $0.width >= 8 }).max(by: { $0.width < $1.width }) else {
            setStatus(.coveredEdge)
            return
        }
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            setStatus(.permissionRequired)
            return
        }
        destination = CGPoint(x: edge.midX, y: selected.frame.maxY - 1)
        guardEdges = displays.filter { $0.id != selected.id }.flatMap { $0.exposedBottomEdges(among: displays) }
        guard startTap(options: .listenOnly) else {
            setStatus(.tapFailed)
            return
        }
        lastInput = ProcessInfo.processInfo.systemUptime
        idleRequired = reason == .manual ? 0.4 : 0.8
        retryDelay = 0
        retryAfter = 0
        canRetryMove = reason != .manual
        waitDeadline = lastInput + waitWindow
        finalWait = false
        nextDockCheck = 0
        setStatus(.waiting)
        startRecoveryTimer(interval: 0.15)
    }

    func stop() {
        settleWork?.cancel()
        settleWork = nil
        finishRecovery()
        stopTap()
    }

    func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
        if AXIsProcessTrusted() && !CGPreflightPostEventAccess() { CGRequestPostEventAccess() }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func setStatus(_ state: DockStatus) {
        status = state
        logger.notice("\(self.lastReason.rawValue, privacy: .public): \(state.rawValue, privacy: .public)")
        onChange?()
    }

    private func startRecoveryTimer(interval: TimeInterval) {
        recoveryTimer?.invalidate()
        recoveryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.recover()
        }
        recoveryTimer?.tolerance = interval / 10
    }

    private func startTap(options: CGEventTapOptions) -> Bool {
        // Only the confirmed guard needs to filter events. Recovery observes input passively.
        let types: [CGEventType] = options == .defaultTap ? [.mouseMoved] :
                                   [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                    .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                    .otherMouseDown, .otherMouseUp, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let controller = Unmanaged<DockController>.fromOpaque(context).takeUnretainedValue()
            controller.handle(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }
        // Intercept before the Dock when possible; fall back to the session tap.
        for location in [CGEventTapLocation.cghidEventTap, .cgSessionEventTap] {
            if let created = CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: options,
                                               eventsOfInterest: mask, callback: callback,
                                               userInfo: Unmanaged.passUnretained(self).toOpaque()) {
                tap = created
                tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)
                CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
                CGEvent.tapEnable(tap: created, enable: true)
                return true
            }
        }
        return false
    }

    private func stopTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tapSource = nil
        tap = nil
    }

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            originalCursor = nil
            lastInput = ProcessInfo.processInfo.systemUptime
            if AXIsProcessTrusted(), CGPreflightPostEventAccess(), let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            } else {
                DispatchQueue.main.async { [weak self] in self?.refresh(reason: .permissions) }
            }
            return
        }
        guard event.getIntegerValueField(.eventSourceUserData) != eventTag else { return }
        if recoveryTimer != nil {
            lastInput = ProcessInfo.processInfo.systemUptime
            // Discard the saved position when input resumes to avoid pulling the cursor back.
            originalCursor = nil
        }
        guard status == .guarding, !menuOpen, type == .mouseMoved,
              let edge = guardEdges.first(where: { $0.contains(event.location) }),
              NSEvent.pressedMouseButtons == 0 else { return }
        var point = event.location
        point.y = edge.minY - 1
        event.location = point
        event.setIntegerValueField(.mouseEventDeltaY, value: 0)
        CGWarpMouseCursorPosition(point)
        blockedMoves += 1
    }

    private func checkDock(_ completion: @escaping (DockController, CGRect?) -> Void) {
        guard pendingCheck == nil else { return }
        let id = UUID()
        pendingCheck = id
        dockQueue.async { [weak self] in
            let frame = DockController.currentDockFrame()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingCheck == id else { return }
                self.pendingCheck = nil
                completion(self, frame)
            }
        }
    }

    private func dockIsOnTarget(_ frame: CGRect?) -> Bool {
        guard let frame, let target else { return false }
        return target.frame.contains(CGPoint(x: frame.midX, y: frame.minY + 1))
    }

    private func canKeepWaiting(at now: TimeInterval) -> Bool {
        guard now >= waitDeadline else { return true }
        guard !finalWait, now < waitDeadline + waitWindow else {
            stop()
            setStatus(.timedOut)
            return false
        }
        finalWait = true
        waitDeadline += waitWindow
        startRecoveryTimer(interval: 0.5)
        setStatus(.retrying)
        return true
    }

    private func readyToMove(at now: TimeInterval) -> Bool {
        !menuOpen && now >= retryAfter && now - lastInput >= idleRequired &&
            NSEvent.pressedMouseButtons == 0 && keyboardIdle >= idleRequired
    }

    private func confirmGuard() {
        guard Display.connected() == layout else { scheduleRefresh(reason: .displays); return }
        finishRecovery()
        stopTap()
        guard startTap(options: .defaultTap) else { setStatus(.tapFailed); return }
        setStatus(.guarding)
    }

    private func recover() {
        guard !menuOpen else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if status == .moving {
            guard originalCursor != nil, keyboardIdle > now - migrationBegan else {
                originalCursor = nil
                pendingCheck = nil
                lastInput = now
                retryDelay = retryDelay == 0 ? 2 : 4
                retryAfter = now + retryDelay
                nextDockCheck = 0
                startRecoveryTimer(interval: finalWait ? 0.5 : 0.15)
                setStatus(.interrupted)
                return
            }
            continueMove(at: now)
            return
        }
        guard canKeepWaiting(at: now) else { return }
        let ready = readyToMove(at: now)
        guard pendingCheck == nil, ready || now >= nextDockCheck else { return }
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { refresh(reason: .permissions); return }
        nextDockCheck = now + 1
        checkDock { controller, frame in
            if controller.dockIsOnTarget(frame) {
                controller.confirmGuard()
            } else if ready {
                controller.beginMoveIfIdle()
            }
        }
    }

    private func beginMoveIfIdle() {
        guard Display.connected() == layout else { scheduleRefresh(reason: .displays); return }
        let now = ProcessInfo.processInfo.systemUptime
        guard readyToMove(at: now), now < waitDeadline,
              let position = CGEvent(source: nil)?.location else { return }
        originalCursor = position
        migrationBegan = now
        nextDockCheck = now + 0.15
        previousMotionPoint = nil
        startRecoveryTimer(interval: 0.02)
        setStatus(.moving)
    }

    private func continueMove(at now: TimeInterval) {
        guard let destination else { return }
        // Stop pushing before waiting for a final position read, even if the Dock is unresponsive.
        let limit: TimeInterval = lastReason == .manual ? 3 : 1.2
        guard now - migrationBegan < limit else {
            finishRecovery()
            if canRetryMove, now + 1 < waitDeadline {
                canRetryMove = false
                retryAfter = now + 1
                nextDockCheck = 0
                startRecoveryTimer(interval: 0.15)
                setStatus(.waiting)
                return
            }
            checkDock { controller, frame in
                if controller.dockIsOnTarget(frame) {
                    controller.confirmGuard()
                } else {
                    controller.stop()
                    controller.setStatus(frame == nil ? .unreadable : .moveFailed)
                }
            }
            return
        }
        if now >= nextDockCheck, pendingCheck == nil {
            nextDockCheck = now + 0.15
            checkDock { controller, frame in
                if controller.dockIsOnTarget(frame) { controller.confirmGuard() }
            }
        }
        // Approach from inside the display before pushing against its bottom edge.
        let progress = min(1, (now - migrationBegan) / 0.2)
        let point = CGPoint(x: destination.x, y: destination.y - 64 * (1 - progress))
        let deltaY = progress < 1 ? point.y - (previousMotionPoint?.y ?? point.y) : 8
        previousMotionPoint = point
        postMove(to: point, deltaY: deltaY)
    }

    private func finishRecovery() {
        pendingCheck = nil
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        previousMotionPoint = nil
        guard var point = originalCursor else { return }
        originalCursor = nil
        guard !sleeping, keyboardIdle > ProcessInfo.processInfo.systemUptime - migrationBegan,
              AXIsProcessTrusted(), CGPreflightPostEventAccess(),
              Display.connected() == layout, layout.contains(where: { $0.frame.contains(point) }) else { return }
        // Keep cursor restoration clear of guarded edges to avoid triggering another move.
        if let edge = guardEdges.first(where: { $0.contains(point) }) { point.y = edge.minY - 1 }
        postMove(to: point)
    }

    private func postMove(to point: CGPoint, deltaY: CGFloat = 0) {
        // Share the current session state throughout the approach and edge push.
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }
        source.localEventsSuppressionInterval = 0
        guard let event = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: eventTag)
        event.setIntegerValueField(.mouseEventDeltaX, value: 0)
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(deltaY.rounded()))
        event.post(tap: .cghidEventTap)
    }

    private static func currentDockFrame() -> CGRect? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &children) == .success,
              let elements = children as? [AXUIElement] else { return nil }
        for element in elements {
            AXUIElementSetMessagingTimeout(element, 0.05)
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            guard role as? String == kAXListRole else { continue }
            var positionValue: CFTypeRef?
            var sizeValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
                  AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
                  let positionValue, CFGetTypeID(positionValue) == AXValueGetTypeID(),
                  let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID() else { continue }
            var position = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
                  AXValueGetValue(sizeValue as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { continue }
            return CGRect(origin: position, size: size)
        }
        return nil
    }

    private func scheduleRefresh(reason: RefreshReason) {
        guard !sleeping else { return }
        let displays = Display.connected()
        let unchanged = displays == layout
        guard enabled else {
            if !unchanged { refresh(reason: reason) }
            return
        }
        if unchanged, reason == .displays, status == .singleDisplay { return }
        // Identical notifications must not reset the idle deadline or restart an active move.
        if unchanged, reason != .dockLaunch, settleWork != nil || recoveryTimer != nil { return }
        if !unchanged || status != .guarding || reason == .dockLaunch {
            stop()
            layout = displays
            lastReason = reason
            setStatus(.settling)
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.settleWork = nil
            guard Display.connected() == self.layout else {
                self.scheduleRefresh(reason: .displays)
                return
            }
            // Keep the live guard when only unrelated screen parameters changed.
            if self.status == .guarding, self.dockAtBottom, NSScreen.screensHaveSeparateSpaces,
               AXIsProcessTrusted(), CGPreflightPostEventAccess(),
               let tap = self.tap, CGEvent.tapIsEnabled(tap: tap) {
                self.checkDock { controller, frame in
                    if !controller.dockIsOnTarget(frame) { controller.refresh(reason: reason) }
                }
            } else {
                self.refresh(reason: reason)
            }
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    @objc private func displayChanged() {
        // Return from the display notification before querying the new screen configuration.
        DispatchQueue.main.async { [weak self] in self?.scheduleRefresh(reason: .displays) }
    }
    @objc private func willSleep() { sleeping = true; stop(); setStatus(enabled ? .sleeping : .paused) }
    @objc private func didWake() { sleeping = false; scheduleRefresh(reason: .wake) }
    @objc private func applicationLaunched(_ note: Notification) {
        if (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == "com.apple.dock" {
            scheduleRefresh(reason: .dockLaunch)
        }
    }
}
