import Foundation

/// One observation of a close that has already been requested.
///
/// The switcher used to treat "still in the accessibility window list after a short poll"
/// as "waiting for a save confirmation". Those are different facts. A window can leave the
/// window server while accessibility still lists it, a process can exit, a sheet can be
/// up, or the window can simply still be there with nothing asking. Callers poll; this
/// type only decides what a single reading means.
public struct SwitcherCloseReading: Equatable {
    public var processExited: Bool
    public var windowServerGone: Bool
    public var ax: SwitcherCloseAX
    public var sheet: Bool

    public init(processExited: Bool, windowServerGone: Bool, ax: SwitcherCloseAX, sheet: Bool) {
        self.processExited = processExited
        self.windowServerGone = windowServerGone
        self.ax = ax
        self.sheet = sheet
    }
}

public enum SwitcherCloseAX: Equatable {
    case gone
    case present
    case unreadable
}

/// What the switcher should do with the card after one reading.
public enum SwitcherCloseVerdict: Equatable {
    /// The window is gone. The dissolve may finish and the card may leave the grid.
    case closed
    /// A sheet or dialog is holding the window. The card stays, and the app has to come
    /// forward so the question can be answered.
    case confirmation
    /// The window is still on screen and nothing is asking. Not a save dialog.
    case refused
    /// The list could not be read, so "closed" cannot be claimed.
    case unconfirmed
}

public enum SwitcherCloseSettlement {
    /// Positive evidence that the window left wins over a stale accessibility element.
    /// A sheet only matters while the window is still there. "Present" is not a guess
    /// about unsaved changes.
    public static func verdict(_ reading: SwitcherCloseReading) -> SwitcherCloseVerdict {
        if reading.processExited || reading.windowServerGone || reading.ax == .gone {
            return .closed
        }
        if reading.sheet { return .confirmation }
        switch reading.ax {
        case .present: return .refused
        case .unreadable, .gone: return .unconfirmed
        }
    }
}
