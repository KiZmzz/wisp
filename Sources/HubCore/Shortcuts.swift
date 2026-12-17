import Foundation

/// Keyboard modifiers of a global hotkey.
///
/// Raw values are the Carbon `cmdKey` / `shiftKey` / `optionKey` / `controlKey`
/// masks, so a stored combination can be handed to `RegisterEventHotKey`
/// without a translation table and survives a round trip through JSON.
public struct ShortcutModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let command = ShortcutModifiers(rawValue: 256)
    public static let shift = ShortcutModifiers(rawValue: 512)
    public static let option = ShortcutModifiers(rawValue: 2048)
    public static let control = ShortcutModifiers(rawValue: 4096)
    /// The four modifiers a hotkey may carry. Caps Lock and the numeric-pad
    /// flag are deliberately excluded: they are not user intent.
    public static let bindable: ShortcutModifiers = [.control, .option, .shift, .command]

    /// Modifier glyphs in the order macOS renders them: ⌃⌥⇧⌘.
    public var glyphs: String {
        var text = ""
        if contains(.control) { text += "⌃" }
        if contains(.option) { text += "⌥" }
        if contains(.shift) { text += "⇧" }
        if contains(.command) { text += "⌘" }
        return text
    }

    /// Spoken names, used for accessibility and for menus that avoid glyphs.
    public func names(english: Bool) -> String {
        var parts: [String] = []
        if contains(.control) { parts.append(english ? "Control" : "Control") }
        if contains(.option) { parts.append(english ? "Option" : "Option") }
        if contains(.shift) { parts.append(english ? "Shift" : "Shift") }
        if contains(.command) { parts.append(english ? "Command" : "Command") }
        return parts.joined(separator: " ")
    }
}

/// Virtual key codes as exported by Carbon's `Events.h`. Kept as a table so
/// `HubCore` stays free of AppKit and the values can be asserted in tests.
public enum KeyCode {
    public static let a: UInt32 = 0, s: UInt32 = 1, d: UInt32 = 2, f: UInt32 = 3, h: UInt32 = 4
    public static let g: UInt32 = 5, z: UInt32 = 6, x: UInt32 = 7, c: UInt32 = 8, v: UInt32 = 9
    public static let b: UInt32 = 11, q: UInt32 = 12, w: UInt32 = 13, e: UInt32 = 14, r: UInt32 = 15
    public static let y: UInt32 = 16, t: UInt32 = 17, o: UInt32 = 31, u: UInt32 = 32, i: UInt32 = 34
    public static let p: UInt32 = 35, l: UInt32 = 37, j: UInt32 = 38, k: UInt32 = 40, n: UInt32 = 45, m: UInt32 = 46
    public static let one: UInt32 = 18, two: UInt32 = 19, three: UInt32 = 20, four: UInt32 = 21
    public static let five: UInt32 = 23, six: UInt32 = 22, seven: UInt32 = 26, eight: UInt32 = 28
    public static let nine: UInt32 = 25, zero: UInt32 = 29
    public static let equal: UInt32 = 24, minus: UInt32 = 27, rightBracket: UInt32 = 30, leftBracket: UInt32 = 33
    public static let quote: UInt32 = 39, semicolon: UInt32 = 41, backslash: UInt32 = 42, comma: UInt32 = 43
    public static let slash: UInt32 = 44, period: UInt32 = 47, grave: UInt32 = 50
    public static let `return`: UInt32 = 36, tab: UInt32 = 48, space: UInt32 = 49
    public static let delete: UInt32 = 51, forwardDelete: UInt32 = 117, escape: UInt32 = 53, help: UInt32 = 114
    public static let home: UInt32 = 115, end: UInt32 = 119, pageUp: UInt32 = 116, pageDown: UInt32 = 121
    public static let leftArrow: UInt32 = 123, rightArrow: UInt32 = 124, downArrow: UInt32 = 125, upArrow: UInt32 = 126
    public static let f1: UInt32 = 122, f2: UInt32 = 120, f3: UInt32 = 99, f4: UInt32 = 118, f5: UInt32 = 96
    public static let f6: UInt32 = 97, f7: UInt32 = 98, f8: UInt32 = 100, f9: UInt32 = 101, f10: UInt32 = 109
    public static let f11: UInt32 = 103, f12: UInt32 = 111, f13: UInt32 = 105, f14: UInt32 = 107, f15: UInt32 = 113
    public static let f16: UInt32 = 106, f17: UInt32 = 64, f18: UInt32 = 79, f19: UInt32 = 80, f20: UInt32 = 90

    /// Modifier keys themselves. They can never terminate a combination.
    public static let modifiers: Set<UInt32> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
    /// Keys that are acceptable without any modifier: they do not produce text.
    public static let modifierFree: Set<UInt32> = [
        f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16, f17, f18, f19, f20, help
    ]

    private static let names: [UInt32: String] = [
        a: "A", s: "S", d: "D", f: "F", h: "H", g: "G", z: "Z", x: "X", c: "C", v: "V",
        b: "B", q: "Q", w: "W", e: "E", r: "R", y: "Y", t: "T", o: "O", u: "U", i: "I",
        p: "P", l: "L", j: "J", k: "K", n: "N", m: "M",
        one: "1", two: "2", three: "3", four: "4", five: "5",
        six: "6", seven: "7", eight: "8", nine: "9", zero: "0",
        equal: "=", minus: "-", rightBracket: "]", leftBracket: "[", quote: "'",
        semicolon: ";", backslash: "\\", comma: ",", slash: "/", period: ".", grave: "`",
        `return`: "↩", tab: "⇥", space: "Space", delete: "⌫", forwardDelete: "⌦", escape: "⎋", help: "Help",
        home: "↖", end: "↘", pageUp: "⇞", pageDown: "⇟",
        leftArrow: "←", rightArrow: "→", downArrow: "↓", upArrow: "↑",
        f1: "F1", f2: "F2", f3: "F3", f4: "F4", f5: "F5", f6: "F6", f7: "F7", f8: "F8", f9: "F9", f10: "F10",
        f11: "F11", f12: "F12", f13: "F13", f14: "F14", f15: "F15", f16: "F16", f17: "F17", f18: "F18",
        f19: "F19", f20: "F20"
    ]

    public static func name(_ code: UInt32) -> String { names[code] ?? "Key \(code)" }
    public static func isModifierKey(_ code: UInt32) -> Bool { modifiers.contains(code) }
    public static func allowsModifierFree(_ code: UInt32) -> Bool { modifierFree.contains(code) }
}

/// One recorded key combination. An unbound combination carries the sentinel
/// key code so "never bound" is a stored value rather than a missing one.
public struct KeyCombo: Codable, Equatable, Hashable, Sendable {
    static let unboundKeyCode: UInt32 = 0xFFFF_FFFF
    public static let none = KeyCombo(keyCode: unboundKeyCode, modifiers: [])
    public var keyCode: UInt32
    public var modifiers: ShortcutModifiers
    public init(keyCode: UInt32, modifiers: ShortcutModifiers) {
        self.keyCode = keyCode; self.modifiers = modifiers
    }
    public var isBound: Bool { keyCode != Self.unboundKeyCode }
    /// A bound combination that is safe to register globally.
    public var isUsable: Bool {
        isBound && !KeyCode.isModifierKey(keyCode) && (!modifiers.isEmpty || KeyCode.allowsModifierFree(keyCode))
    }
    /// Rendered form, for example `⌃⌥Space`.
    public var display: String { isBound ? modifiers.glyphs + KeyCode.name(keyCode) : "" }

    /// Combinations macOS keeps for itself. Registering one either fails or
    /// shadows a system behaviour the user still expects, so they are never
    /// registered and the settings pane asks for a different combination.
    public var isReservedBySystem: Bool {
        guard modifiers == [.command] else { return false }
        return [KeyCode.q, KeyCode.space, KeyCode.tab, KeyCode.grave].contains(keyCode)
    }

    private enum CodingKeys: String, CodingKey { case keyCode, modifiers }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keyCode = try container.decode(UInt32.self, forKey: .keyCode)
        modifiers = ShortcutModifiers(rawValue: try container.decode(UInt32.self, forKey: .modifiers))
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(keyCode, forKey: .keyCode)
        try container.encode(modifiers.rawValue, forKey: .modifiers)
    }
}

/// Every action that can be driven by a global hotkey.
public enum ShortcutAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case launcher, switcher, switcherApp, switcherSearch
    case captureArea, captureWindow, captureScreen, pickColor
    case recordToggle
    case tileLeft, tileRight, tileMaximize, tileCenter, tileRestore
    case toggleShelf
    case openSettings
    case focusMode

    public var id: String { rawValue }

    /// The owning module. Actions that belong to no module stay available
    /// whatever is switched on.
    public var module: HubModule? {
        switch self {
        case .launcher: return .launcher
        case .switcher, .switcherApp, .switcherSearch: return .switcher
        case .captureArea, .captureWindow, .captureScreen, .pickColor: return .capture
        case .recordToggle: return .recorder
        case .tileLeft, .tileRight, .tileMaximize, .tileCenter, .tileRestore: return .layout
        case .toggleShelf: return .shelf
        case .openSettings: return nil
        case .focusMode: return .switcher
        }
    }

    /// Shipped binding. Actions without one are opt-in.
    public var defaultCombo: KeyCombo {
        let both: ShortcutModifiers = [.control, .option]
        switch self {
        case .launcher: return KeyCombo(keyCode: KeyCode.space, modifiers: both)
        case .switcher: return KeyCombo(keyCode: KeyCode.tab, modifiers: both)
        case .captureArea: return KeyCombo(keyCode: KeyCode.four, modifiers: both)
        case .recordToggle: return KeyCombo(keyCode: KeyCode.five, modifiers: both)
        case .tileLeft: return KeyCombo(keyCode: KeyCode.leftArrow, modifiers: both)
        case .tileRight: return KeyCombo(keyCode: KeyCode.rightArrow, modifiers: both)
        case .toggleShelf: return KeyCombo(keyCode: KeyCode.s, modifiers: both)
        case .captureWindow, .captureScreen, .pickColor, .openSettings, .switcherApp, .switcherSearch, .focusMode: return .none
        case .tileMaximize, .tileCenter, .tileRestore: return .none
        }
    }

    public var symbol: String {
        switch self {
        case .launcher: return "square.grid.3x3.fill"
        case .switcher: return "rectangle.on.rectangle"
        case .switcherApp: return "macwindow.on.rectangle"
        case .switcherSearch: return "magnifyingglass"
        case .captureArea: return "camera.viewfinder"
        case .captureWindow: return "macwindow.on.rectangle"
        case .captureScreen: return "display"
        case .pickColor: return "eyedropper"
        case .recordToggle: return "record.circle"
        case .tileLeft: return "rectangle.lefthalf.filled"
        case .tileRight: return "rectangle.righthalf.filled"
        case .tileMaximize: return "arrow.up.left.and.arrow.down.right"
        case .tileCenter: return "rectangle.center.inset.filled"
        case .tileRestore: return "arrow.uturn.backward"
        case .toggleShelf: return "tray.full"
        case .openSettings: return "gearshape"
        case .focusMode: return "scope"
        }
    }

    public func title(english: Bool) -> String {
        let names: [ShortcutAction: (String, String)] = [
            .launcher: ("打开启动台", "Open Launchpad"),
            .switcher: ("打开窗口切换", "Open window switcher"),
            .switcherApp: ("切换当前应用的窗口", "Switch current app windows"),
            .switcherSearch: ("搜索窗口", "Search windows"),
            .captureArea: ("区域截图", "Capture area"),
            .captureWindow: ("窗口截图", "Capture window"),
            .captureScreen: ("全屏截图", "Capture display"),
            .pickColor: ("屏幕取色", "Pick screen color"),
            .recordToggle: ("开始 / 停止录屏", "Start / stop recording"),
            .tileLeft: ("当前窗口放到左半屏", "Tile front window left"),
            .tileRight: ("当前窗口放到右半屏", "Tile front window right"),
            .tileMaximize: ("当前窗口最大化", "Maximize the front window"),
            .tileCenter: ("当前窗口居中", "Centre the front window"),
            .tileRestore: ("恢复当前窗口的位置", "Restore the front window position"),
            .toggleShelf: ("显示 / 隐藏暂存架", "Show / hide the shelf"),
            .openSettings: ("打开 Wisp 设置", "Open Wisp settings"),
            .focusMode: ("进入 / 退出专注模式", "Enter / leave focus mode")
        ]
        let value = names[self]!; return english ? value.1 : value.0
    }
}

/// A binding problem that can be found without touching the system, so the
/// settings pane can warn before a key is ever registered. `taken` is the one
/// case that can only be learned from `RegisterEventHotKey`.
public struct ShortcutConflict: Equatable, Sendable, Identifiable {
    public enum Kind: String, Equatable, Sendable { case duplicate, modifierRequired, reserved, taken }
    public let kind: Kind
    public let action: ShortcutAction
    public let other: ShortcutAction?
    public let combo: KeyCombo
    public init(kind: Kind, action: ShortcutAction, other: ShortcutAction?, combo: KeyCombo) {
        self.kind = kind; self.action = action; self.other = other; self.combo = combo
    }
    public var id: String { kind.rawValue + ":" + action.rawValue + ":" + (other?.rawValue ?? "") }

    public func message(english: Bool) -> String {
        switch kind {
        case .duplicate:
            let a = action.title(english: english), b = other?.title(english: english) ?? ""
            return english
                ? "“\(a)” and “\(b)” share \(combo.display). Only one can take effect."
                : "“\(a)”与“\(b)”使用了相同的快捷键 \(combo.display)，只有一个会生效。"
        case .modifierRequired:
            let a = action.title(english: english)
            return english
                ? "“\(a)” has no modifier key and would swallow normal typing."
                : "“\(a)”没有修饰键，会拦截普通输入。"
        case .reserved:
            let a = action.title(english: english)
            return english
                ? "macOS keeps \(combo.display) for itself, so “\(a)” was not registered."
                : "\(combo.display) 由 macOS 保留，“\(a)”未生效。"
        case .taken:
            let a = action.title(english: english)
            return english
                ? "\(combo.display) is already used by another app, so “\(a)” did not register."
                : "\(combo.display) 已被其他应用占用，“\(a)”未能注册。"
        }
    }
}

public enum ShortcutInspector {
    /// Combinations that are switched on and bound. `HotkeyService` applies a
    /// further filter for combinations the system will not accept.
    public static func active(_ preferences: HubPreferences) -> [(action: ShortcutAction, combo: KeyCombo)] {
        ShortcutAction.allCases.compactMap { action in
            if let module = action.module, !preferences.enabled.contains(module) { return nil }
            let combo = preferences.shortcut(action)
            return combo.isBound ? (action, combo) : nil
        }
    }

    public static func conflicts(_ preferences: HubPreferences) -> [ShortcutConflict] {
        var result: [ShortcutConflict] = []
        var owners: [KeyCombo: ShortcutAction] = [:]
        for entry in active(preferences) {
            if !entry.combo.isUsable {
                result.append(ShortcutConflict(kind: .modifierRequired, action: entry.action, other: nil, combo: entry.combo))
            } else if entry.combo.isReservedBySystem {
                result.append(ShortcutConflict(kind: .reserved, action: entry.action, other: nil, combo: entry.combo))
            }
            if let first = owners[entry.combo] {
                result.append(ShortcutConflict(kind: .duplicate, action: entry.action, other: first, combo: entry.combo))
            } else {
                owners[entry.combo] = entry.action
            }
        }
        return result
    }
}
