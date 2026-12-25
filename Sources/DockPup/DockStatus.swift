// Copyright (C) 2026 Gwokhou
// SPDX-License-Identifier: GPL-3.0-or-later

enum DockStatus: String {
    case starting = "Starting"
    case paused = "Paused"
    case sleeping = "Sleeping; waiting to wake"
    case singleDisplay = "Single display; no guarding needed"
    case unsupportedDisplays = "Only one external display is supported"
    case wrongOrientation = "Set the system Dock position to Bottom"
    case sharedSpaces = "Enable ‘Displays have separate Spaces’"
    case coveredEdge = "Offset the displays to expose at least 8 points of the external display’s bottom edge"
    case permissionRequired = "Accessibility access required; use Grant Accessibility Access…"
    case tapFailed = "Could not create the event tap; check permissions and retry"
    case settling = "Waiting for the display layout to settle"
    case waiting = "Waiting for idle input before moving the Dock"
    case interrupted = "Input detected; waiting to retry"
    case retrying = "Extended idle wait before retrying"
    case timedOut = "Idle wait timed out; use Move Dock / Retry"
    case guarding = "Dock confirmed on external display; guarding"
    case moving = "Moving the Dock; use the mouse or keyboard to interrupt"
    case unreadable = "Could not read the Dock position; check visually and retry"
    case moveFailed = "Dock move failed; check display arrangement and retry"

    var symbolName: String {
        switch self {
        case .guarding:
            return "lock.display"
        case .sleeping, .singleDisplay:
            return "display"
        case .paused:
            return "pause.circle"
        case .starting, .settling, .waiting, .interrupted, .retrying, .moving:
            return "arrow.triangle.2.circlepath"
        case .unsupportedDisplays, .wrongOrientation, .sharedSpaces, .coveredEdge,
             .permissionRequired, .tapFailed, .timedOut, .unreadable, .moveFailed:
            return "exclamationmark.triangle"
        }
    }
}
