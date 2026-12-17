import AppKit
import SwiftUI
import HubCore

/// One theme group inside a module.
///
/// A module has a single settings page now; these groups are the headings that page is
/// divided into — reading order, with the group people reach for most often first. Search and
/// the keyboard aim at a heading and scroll to it instead of switching to a separate page.
///
/// Group ids are only unique *inside* a module: `appearance` is both the app bar's and the
/// Launcher's, and `apps` likewise. A group is therefore always addressed by
/// `SettingsGroupID`, never by its bare id.
struct SettingsPage: Identifiable, Hashable {
    let id: String
    let zh: String
    let en: String
    let symbol: String
    /// Extra words the search field should match. Option names are included so typing
    /// "不透明度" or "opacity" lands on the group that owns it.
    let keywords: [String]
    func title(english: Bool) -> String { english ? en : zh }
    func matches(_ query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return false }
        if zh.lowercased().contains(needle) || en.lowercased().contains(needle) { return true }
        return keywords.contains { $0.lowercased().contains(needle) }
    }
}

/// A group's full address: the module it belongs to plus the group id inside it.
///
/// Search results, scroll anchors and the keyboard all use this, so two modules can own a
/// group with the same id without their entries colliding in a list or a `Set`.
struct SettingsGroupID: Hashable, Identifiable {
    let module: HubModule
    let group: String
    var id: String { module.rawValue + "/" + group }
}

enum SettingsCatalog {
    /// The groups of one module, in page order. Order is deliberate: what most people change
    /// first comes first, and every group holds the controls the old sub-page held.
    static func pages(for module: HubModule) -> [SettingsPage] {
        switch module {
        case .dock:
            return [
                .init(id: "appearance", zh: "外观与尺寸", en: "Look & size", symbol: "paintpalette",
                      keywords: ["图标大小", "间距", "圆角", "不透明度", "描边", "倒影", "运行标记", "液态玻璃", "透明", "磨砂", "icon size", "spacing", "corner", "opacity", "border", "reflection", "indicator", "预设", "preset", "liquid glass", "clear", "frosted", "tinted"]),
                .init(id: "interaction", zh: "点击与悬停", en: "Click & hover", symbol: "hand.tap",
                      keywords: ["点击", "悬停", "放大", "倍率", "锁定", "自动隐藏", "启动反馈", "弹跳", "转圈", "click", "hover", "magnify", "lock", "auto hide", "launch feedback", "bounce", "spinner"]),
                .init(id: "preview", zh: "窗口预览", en: "Window previews", symbol: "macwindow.on.rectangle",
                      keywords: ["预览", "停留", "缩略图", "窗口数量", "preview", "delay", "thumbnail"]),
                .init(id: "apps", zh: "应用与排列", en: "Apps & order", symbol: "square.grid.2x2",
                      keywords: ["排列", "顺序", "固定", "系统 Dock", "导入", "order", "pin", "system dock", "import"]),
                .init(id: "folders", zh: "文件夹与废纸篓", en: "Folders & Trash", symbol: "folder",
                      keywords: ["文件夹", "堆栈", "废纸篓", "分隔线", "folder", "stack", "trash", "divider"]),
                .init(id: "scenes", zh: "工作场景", en: "Scenes", symbol: "square.stack.3d.up",
                      keywords: ["场景", "切换", "scene", "switch"])
            ]
        case .launcher:
            return [
                .init(id: "appearance", zh: "外观与网格", en: "Look & grid", symbol: "square.grid.3x3",
                      keywords: ["全屏", "窗口", "分页", "滚动", "行列", "图标大小", "名称", "背景", "full screen", "window", "paged", "scroll", "columns", "rows", "icon size", "names", "background"]),
                .init(id: "browsing", zh: "浏览与手势", en: "Browsing & gestures", symbol: "hand.draw",
                      keywords: ["触发角", "捏合", "首页", "屏幕", "hot corner", "pinch", "return home", "screen"]),
                .init(id: "apps", zh: "应用管理", en: "App management", symbol: "app.badge",
                      keywords: ["排序", "隐藏", "来源", "扫描", "搜索", "sort", "hidden", "sources", "scan", "search"]),
                .init(id: "layout", zh: "布局与备份", en: "Layout & backups", symbol: "externaldrive",
                      keywords: ["整理", "空位", "分组", "备份", "导入", "导出", "reorganize", "slots", "group", "backup", "import", "export"])
            ]
        case .switcher:
            return [
                .init(id: "list", zh: "窗口列表", en: "Window list", symbol: "list.bullet.rectangle",
                      keywords: ["窗口", "排序", "最近", "window", "recent"]),
                .init(id: "display", zh: "预览与显示", en: "Previews & display", symbol: "rectangle.on.rectangle",
                      keywords: ["缩略图", "最小化", "隐藏", "显示器", "分组", "卡片", "悬停", "排除", "thumbnail", "minimized", "hidden", "display", "group", "card", "hover", "exclude"]),
                .init(id: "behavior", zh: "切换行为", en: "Switching", symbol: "arrow.left.arrow.right",
                      keywords: ["快捷键", "切换", "数字", "松开", "搜索", "同应用", "shortcut", "switch", "number", "release", "search", "same app"]),
                .init(id: "workspace", zh: "工作台与专注", en: "Workbench & focus", symbol: "square.stack.3d.up",
                      keywords: ["工作台", "专注", "批量", "最小化", "布局", "workbench", "focus", "batch", "minimize", "layout"])
            ]
        case .layout:
            return [
                .init(id: "rules", zh: "布局规则", en: "Layout rules", symbol: "rectangle.split.2x2",
                      keywords: ["分屏", "间距", "窗口", "tile", "gap", "window"]),
                .init(id: "snap", zh: "边缘吸附", en: "Edge snapping", symbol: "arrow.down.right.and.arrow.up.left",
                      keywords: ["吸附", "边缘", "snap", "edge"]),
                .init(id: "titlebar", zh: "标题栏操作", en: "Title bar", symbol: "macwindow",
                      keywords: ["双击", "标题栏", "最大化", "double click", "title bar", "maximize"])
            ]
        case .files:
            return [
                .init(id: "menu", zh: "菜单项目", en: "Menu items", symbol: "list.bullet",
                      keywords: ["右键", "菜单", "路径", "终端", "context menu", "path", "terminal"]),
                .init(id: "templates", zh: "新建模板", en: "New file templates", symbol: "doc.badge.plus",
                      keywords: ["新建", "模板", "new file", "template"]),
                .init(id: "archive", zh: "压缩与解压", en: "Compression", symbol: "archivebox",
                      keywords: ["压缩", "解压", "zip", "extract", "compress"])
            ]
        case .capture:
            return [
                .init(id: "capture", zh: "截图与输出", en: "Capture & output", symbol: "camera.viewfinder",
                      keywords: ["截图", "区域", "窗口", "格式", "jpeg", "质量", "快捷键", "capture", "area", "window", "format", "quality", "shortcut"]),
                .init(id: "recognition", zh: "识字与翻译", en: "Text & translation", symbol: "character.bubble",
                      keywords: ["识别", "文字", "翻译", "语言包", "目标语言", "ocr", "translation", "language", "recognize"]),
                .init(id: "history", zh: "历史与工具", en: "History & tools", symbol: "clock.arrow.circlepath",
                      keywords: ["历史", "识别", "二维码", "取色", "编辑", "贴图", "标注", "长截图", "马赛克", "history", "qr", "color", "edit", "pin", "annotate", "scrolling", "mosaic"])
            ]
        case .recorder:
            return [
                .init(id: "recording", zh: "录制与控制", en: "Recording & controls", symbol: "record.circle",
                      keywords: ["录制", "范围", "暂停", "倒计时", "时长", "快捷键", "record", "range", "pause", "countdown", "duration", "shortcut"]),
                .init(id: "video", zh: "画面与格式", en: "Video & format", symbol: "film",
                      keywords: ["格式", "帧率", "分辨率", "质量", "gif", "mp4", "format", "fps", "resolution", "quality"]),
                .init(id: "audio", zh: "声音与指针", en: "Audio & pointer", symbol: "waveform",
                      keywords: ["音频", "麦克风", "鼠标", "点击", "声音", "audio", "microphone", "cursor", "pointer", "click", "sound"])
            ]
        case .mouse:
            return [.init(id: "scrolling", zh: "滚动与速度", en: "Scrolling", symbol: "computermouse",
                          keywords: ["滚动", "速度", "方向", "scroll", "speed", "direction"])]
        case .shelf:
            return [.init(id: "shelf", zh: "暂存架", en: "Shelf", symbol: "tray.full",
                          keywords: ["暂存", "文件", "shelf", "files"])]
        }
    }

    static func page(_ id: String, in module: HubModule) -> SettingsPage? {
        pages(for: module).first { $0.id == id }
    }

    /// The group a module opens on, and the anchor the page starts at.
    static func firstGroup(_ module: HubModule) -> String { pages(for: module).first?.id ?? "" }

    /// Every group, addressed by module and group. Used by the sidebar's search field.
    static var allGroups: [(id: SettingsGroupID, page: SettingsPage)] {
        HubModule.allCases.flatMap { module in
            pages(for: module).map { (SettingsGroupID(module: module, group: $0.id), $0) }
        }
    }

    /// Compatibility for callers that only need the module.
    static var all: [(module: HubModule, page: SettingsPage)] {
        allGroups.map { (module: $0.id.module, page: $0.page) }
    }
}

/// Which group the page is showing, tracked without invalidating the view tree.
///
/// The keyboard steps from the heading under the page's top edge — not from the last group a
/// search opened — otherwise ⌥⌘↓ after scrolling by hand would jump somewhere unrelated. The
/// value is deliberately a plain property: a `@Published` one would re-render the whole window
/// every time a heading crosses the top while scrolling.
@MainActor
final class SettingsScrollTracker: ObservableObject {
    /// The heading the reader is looking at. Sticky headings sit at the page's top edge while
    /// pinned, so the current one is the last whose top has not passed that edge yet — keeping
    /// the number even while the group's own content is what fills the viewport.
    private(set) var visible: SettingsGroupID?
    private var tops: [SettingsGroupID: CGFloat] = [:]
    private var stamps: [SettingsGroupID: Int] = [:]
    private var stamp = 0

    func record(_ group: SettingsGroupID, top: CGFloat) {
        if let known = tops.keys.first, known.module != group.module {
            tops.removeAll()
            stamps.removeAll()
        }
        stamp += 1
        tops[group] = top
        stamps[group] = stamp
        // A heading sitting exactly at the edge wins even if another heading's stale position also
        // reads zero — a group that scrolled out of the lazy stack stops reporting, so its last
        // number would otherwise keep tying with the group actually there. Among equals, the one
        // that reported last is the one on screen.
        let atEdge = tops.filter { abs($0.value) <= 1.5 }
        if let current = atEdge.max(by: { (stamps[$0.key] ?? 0) < (stamps[$1.key] ?? 0) })?.key {
            visible = current
            return
        }
        let passed = tops.filter { $0.value <= 1 }.max { $0.value < $1.value }?.key
        visible = passed ?? tops.filter { $0.value > 1 }.min { $0.value < $1.value }?.key
    }

    /// The group to continue from, when the report belongs to the module on screen.
    func group(in module: HubModule) -> String? {
        guard let visible, visible.module == module else { return nil }
        return visible.group
    }
}

/// The arithmetic behind ⌥⌘↑/↓ (groups) and ⌥⌘←/→ (modules), kept pure so the edges can be
/// tested without a window: `nil` means "there is nothing to move to".
enum SettingsStep {
    static func next(keyCode: UInt16, current: Int, count: Int) -> Int? {
        guard count > 1, current >= 0, current < count else { return nil }
        switch keyCode {
        case 125: return current + 1 < count ? current + 1 : nil   // down
        case 126: return current > 0 ? current - 1 : nil           // up
        case 124: return current + 1 < count ? current + 1 : nil   // right
        case 123: return current > 0 ? current - 1 : nil           // left
        default: return nil
        }
    }
}

/// Keyboard navigation for the settings window.
///
/// A plain SwiftUI sidebar has no notion of "the next group", and Tab only reaches the rows
/// when the system-wide keyboard-navigation setting is on. These four chords work with any
/// focus, so both the rail and the page are usable from the keyboard either way:
///
/// - ⌥⌘↑ / ⌥⌘↓  scroll to the previous / next group of the open module and light it up
/// - ⌥⌘← / ⌥⌘→  previous / next module
///
/// The monitor is local to this app and returns every event it does not handle, so typing in
/// the search field and the rest of the app's shortcuts are untouched. While the input method
/// is composing (marked text), every event is passed straight through: taking the arrows then
/// would drop the composition.
struct SettingsKeyboard: ViewModifier {
    let coordinator: HubCoordinator
    let tracker: SettingsScrollTracker
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    Self.handle(event, coordinator: coordinator, tracker: tracker) ? nil : event
                }
            }
            .onDisappear {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }
    }

    /// True while the focused text system holds composed but not yet committed text.
    static func isComposing() -> Bool {
        guard let window = NSApp?.keyWindow ?? NSApp?.mainWindow,
              let editor = window.firstResponder as? NSTextView else { return false }
        return editor.hasMarkedText()
    }

    /// Returns true when the event was consumed.
    static func handle(_ event: NSEvent, coordinator: HubCoordinator, tracker: SettingsScrollTracker) -> Bool {
        guard !isComposing() else { return false }
        // Arrow keys carry `.function` and `.numericPad`; comparing the raw mask would never
        // match, so only the four modifiers a person actually presses are considered.
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard flags == [.command, .option] else { return false }
        switch event.keyCode {
        case 126, 125:
            guard let module = coordinator.selectedModule else { return false }
            let groups = SettingsCatalog.pages(for: module)
            guard groups.count > 1 else { return false }
            // The heading under the top edge is the one the person is reading; fall back to
            // the last group a search or the keyboard opened, then to the first group.
            let currentID = tracker.group(in: module) ?? coordinator.pageID(for: module)
            let current = groups.firstIndex { $0.id == currentID } ?? 0
            guard let next = SettingsStep.next(keyCode: event.keyCode, current: current, count: groups.count) else { return true }
            coordinator.reveal(groups[next].id, in: module)
            PerfLog.mark("settings.key", "key=\(event.keyCode == 125 ? "down" : "up") module=\(module.rawValue) group=\(groups[next].id) from=\(currentID)")
            return true
        case 123, 124:
            let modules = HubModule.allCases
            let current = coordinator.selectedModule.flatMap { modules.firstIndex(of: $0) } ?? 0
            guard let next = SettingsStep.next(keyCode: event.keyCode, current: current, count: modules.count) else { return true }
            let module = modules[next]
            coordinator.selectPage(coordinator.pageID(for: module), in: module)
            PerfLog.mark("settings.key", "key=\(event.keyCode == 124 ? "right" : "left") module=\(module.rawValue) group=\(coordinator.pageID(for: module))")
            return true
        default:
            return false
        }
    }
}
