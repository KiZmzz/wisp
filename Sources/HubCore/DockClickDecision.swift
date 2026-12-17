import Foundation

public enum DockClickDecision: Equatable {
    case open, hide, showAll, focus, minimize
    public static func decide(mode: String, running: Bool, active: Bool, windowCount: Int, accessibility: Bool) -> Self {
        guard running else { return .open }
        if mode == "activate" { return .open }
        guard mode == "smart" else { return active ? .hide : .open }
        // Activation of all windows is available without AX. A missing grant
        // must not turn an ordinary click into hiding the entire application.
        guard accessibility else { return .showAll }
        if windowCount > 1 { return .showAll }
        if windowCount == 1 { return active ? .minimize : .focus }
        // An empty cache is not evidence that the application has no windows.
        // Showing its windows is safer than hiding it while AX is unavailable.
        return .showAll
    }
}
