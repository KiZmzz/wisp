import Foundation

/// The line under a switcher card.
///
/// The window title is the right label when it names a document. It is the wrong label
/// when it is exactly some other running application's name: the card then looks like
/// that other app. WorkBuddy AI's window is titled "WorkBuddy", and WorkBuddy is a
/// different application, so the card has to keep the name of the app that owns it.
public enum SwitcherCardLabel {
    public static func text(appName: String, title: String, otherAppNames: [String]) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return appName }
        let collides = otherAppNames.contains {
            $0.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        return collides ? appName : trimmed
    }
}
