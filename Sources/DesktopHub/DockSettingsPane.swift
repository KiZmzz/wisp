import SwiftUI
import HubCore

/// The app bar's settings, split into pages: look, click and hover, previews, apps and order,
/// folders and Trash, scenes. Only the selected page is built, so the live preview exists
/// once — on the page that owns it — instead of in every page's hidden hierarchy.
struct DockSettingsView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    let page: String
    @State private var addingFolder = false
    @State private var sceneName = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SettingsForm {
            switch page {
            case "interaction": interaction
            case "preview": preview
            case "apps": apps
            case "folders": folders
            case "scenes": scenes
            default: appearance
            }
        }
        .fileImporter(isPresented: $addingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            state.update { $0.dockStacks = DockStackReader.toggling(url.path, in: $0.dockStacks) }
        }
    }

    // MARK: - 外观与尺寸

    private var appearance: some View {
        Group {
            DockBarPreviewCard(state: state)

            SettingsSection(state.text("位置与尺寸", "Position & size")) {
                SettingsRow(state.text("屏幕边缘位置", "Position on screen")) {
                    HStack(spacing: 10) {
                        ForEach(["bottom", "left", "right"], id: \.self) { edge in
                            DockEdgeChoice(edge: edge, state: state)
                        }
                    }
                }
                SettingsSlider(state.text("图标大小", "Icon size"), value: state.binding(\.dockIconSize), in: 32...96) {
                    String(format: "%.0f pt", $0)
                }
                if DockFit.fittedIconSize(slots: fittedSlots, available: 1440, preferred: state.preferences.dockIconSize) < state.preferences.dockIconSize - 0.01 {
                    SettingsNote(.warning, state.text("当前图标数量较多，已自动缩小以适应屏幕宽度。", "Icons have been scaled down to fit the screen width."))
                }
                SettingsToggle(state.text("在所有显示器上显示", "Show on every display"), isOn: state.binding(\.dockAllScreens))
            }

            SettingsSection(
                state.text("底板与视觉样式", "Plate & styling"),
                footer: state.text("背景不透明度仅影响玻璃底板，应用图标始终保持不透明。", "Background opacity affects only the glass plate; app icons remain fully opaque.")
            ) {
                SettingsRow(
                    state.text("液态玻璃", "Liquid Glass"),
                    help: state.text("仅作用于应用栏底板：向左更通透（Clear），向右更磨砂（Regular）。点「跟随系统」可同步 macOS 系统的液态玻璃滑块。", "Applies to the Dock bar plate only: drag left for clearer glass, right for stronger frost. Click System to match macOS's Liquid Glass setting.")
                ) {
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.on.rectangle")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .help(state.text("通透", "Clear"))
                        SettingsSliderEdit(value: Binding(
                            get: { state.preferences.dockGlassFrost },
                            set: { next in
                                state.update {
                                    $0.dockGlassFrost = next
                                    $0.liquidGlassStyle = next >= 0.65 ? .frosted : .clear
                                }
                            }
                        )) { frost, editingChanged in
                            Slider(value: frost, in: 0...1, onEditingChanged: editingChanged)
                                .accessibilityLabel(state.text("液态玻璃", "Liquid Glass"))
                            .frame(width: 148)
                            Image(systemName: "rectangle.fill.on.rectangle.fill")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                                .help(state.text("磨砂", "Tinted"))
                            Text(String(format: "%.0f%%", frost.wrappedValue * 100))
                                .font(.system(size: 11.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 34, alignment: .trailing)
                        }
                        Button(state.text("跟随系统", "System")) {
                            let sysTint = max(0, min(1, LiquidGlassAppearance.readSystemGlassTintAmount()))
                            let mapped = sysTint <= 0.01 ? 0.20 : max(0.65, min(1.0, sysTint))
                            state.update {
                                $0.liquidGlassStyle = .system
                                $0.dockGlassFrost = mapped
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                SettingsRow(state.text("快速预设", "Quick presets")) {
                    HStack(spacing: 6) {
                        ForEach(DockAppearancePreset.allCases) { preset in
                            Button(presetTitle(preset)) { state.update { $0.applyDockAppearance(preset) } }
                                .buttonStyle(.bordered)
                        }
                    }
                    .controlSize(.small)
                }
                SettingsSlider(state.text("图标间距", "Icon spacing"), value: state.binding(\.dockSpacing), in: 0...24) {
                    String(format: "%.0f pt", $0)
                }
                SettingsSlider(state.text("距屏幕边缘距离", "Screen edge margin"), value: state.binding(\.dockEdgeGap), in: 0...24) {
                    String(format: "%.0f pt", $0)
                }
                SettingsSlider(state.text("底板圆角", "Corner radius"), value: state.binding(\.dockCornerScale), in: 0...0.6) {
                    String(format: "%.2f", $0)
                }
                SettingsSlider(state.text("背景不透明度", "Background opacity"), value: state.binding(\.dockOpacity), in: 0.2...1.0) {
                    String(format: "%.0f%%", $0 * 100)
                }
                SettingsSlider(state.text("外框描边", "Border width"), value: state.binding(\.dockBorderWidth), in: 0...4) {
                    String(format: "%.1f pt", $0)
                }
                SettingsToggle(state.text("图标倒影", "Icon reflections"), isOn: state.binding(\.dockReflections))
                SettingsRow(state.text("运行中应用标记", "Running app indicator")) {
                    Picker(state.text("运行标记", "Running indicator"), selection: state.binding(\.dockIndicator)) {
                        Text(state.text("圆点", "Dot")).tag("dot")
                        Text(state.text("短横", "Dash")).tag("dash")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
        }
    }

    // MARK: - 点击与悬停

    private var hoverChoices: [SettingsChoiceOption<String>] {
        [
            .init(id: "magnify",
                  title: state.text("连续透镜", "Lens"),
                  detail: state.text("指针附近的一排图标一起放大并相互推开，越远越小。", "A run of icons around the pointer grows and pushes apart, easing off with distance.")),
            .init(id: "scale",
                  title: state.text("单图标放大", "Scale"),
                  detail: state.text("只有指针下的图标放大，两侧图标位置不动。", "Only the icon under the pointer grows; its neighbours keep their place.")),
            .init(id: "none",
                  title: state.text("无", "None"),
                  detail: state.text("悬停不改变图标大小。", "Hovering does not change icon sizes.")),
        ]
    }

    private var interaction: some View {
        Group {
            VStack(alignment: .leading, spacing: 8) {
                Text(state.text("指针悬停放大", "Pointer hover magnification"))
                    .font(SettingsStyle.sectionTitle)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .frame(minHeight: 18, alignment: .bottom)
                // Each effect explains what the pointer actually does to the row; a segmented
                // control of three nouns made people try all three to find out.
                SettingsChoiceGroup(options: hoverChoices, selection: state.binding(\.dockHoverEffect))
                SettingsSection {
                    SettingsSlider(state.text("最大放大倍率", "Maximum magnification"), value: state.binding(\.dockHoverScale), in: 1.0...1.5) {
                        String(format: "%.2f×", $0)
                    }
                    .disabled(state.preferences.dockHoverEffect == "none")
                }
            }

            SettingsSection(
                state.text("应用启动反馈", "Launch feedback"),
                footer: LaunchFeedbackStyle(rawValue: state.preferences.dockLaunchFeedback)?.detail(english: state.english)
            ) {
                SettingsRow(
                    state.text("反馈样式", "Feedback style"),
                    help: state.text("三种样式共用真实启动状态：已发送请求、进程已启动、超过 8 秒较慢、超过 30 秒未确认、失败与完成。", "All three styles reflect real launch phases: request sent, process started, slow (>8 s), unconfirmed (>30 s), failure and ready.")
                ) {
                    Picker("", selection: state.binding(\.dockLaunchFeedback)) {
                        ForEach(LaunchFeedbackStyle.allCases) { style in
                            Text(style.title(english: state.english)).tag(style.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                if reduceMotion {
                    SettingsNote(.info, state.text("系统已开启「减弱动态效果」，当前使用静态标记提示；你的样式选择仍会保留。", "Reduce Motion is enabled in macOS, so a static indicator is used while keeping your choice."))
                }
            }

            SettingsSection(
                state.text("点击与栏行为", "Click & bar behavior"),
                footer: state.text("开启「隐藏系统 Dock」后可避免与 Wisp 应用栏重叠；关闭该项、停用应用栏或退出应用时会自动恢复原系统 Dock 设置。", "Hiding the system Dock prevents overlap. Its original setting is restored when turned off, when the module is disabled, or when Wisp quits.")
            ) {
                SettingsRow(
                    state.text("点击应用图标时", "When clicking an app icon"),
                    help: state.text("智能模式：多窗口时前置全部窗口并恢复最小化窗口；单窗口时激活或再次点击最小化。悬停或右键可选择单个窗口。", "Smart mode brings all windows forward and restores minimized ones, or toggles a single window. Hover or right-click to pick a specific window.")
                ) {
                    Picker(state.text("点击应用图标", "Click an app icon"), selection: state.binding(\.dockClickAction)) {
                        Text(state.text("智能窗口切换", "Smart window switching")).tag("smart")
                        Text(state.text("激活 / 隐藏应用", "Activate / hide app")).tag("toggle")
                        Text(state.text("始终激活应用", "Always activate app")).tag("activate")
                    }
                    .labelsHidden()
                    .frame(width: 190)
                }
                SettingsToggle(state.text("锁定图标排列位置", "Lock icon positions"), isOn: state.binding(\.dockLocked))
                SettingsToggle(state.text("单独分组显示最小化窗口", "Group minimized windows separately"), isOn: state.binding(\.dockShowsMinimized))
                SettingsToggle(state.text("自动隐藏应用栏", "Automatically hide and show the app bar"), isOn: state.binding(\.dockAutoHide))
                SettingsToggle(state.text("隐藏系统程序坞 (Dock)", "Hide the system Dock"), isOn: state.binding(\.hidesSystemDock))
            }
        }
    }

    // MARK: - 窗口预览

    private var preview: some View {
        SettingsSection(
            state.text("悬停窗口预览", "Hover window previews"),
            footer: state.text("缩略图需要屏幕录制权限；未授权时预览面板仍会列出窗口标题并可直接点击切换。", "Window thumbnails require Screen Recording access. Without it, window titles are still listed for direct switching.")
        ) {
            SettingsToggle(state.text("指针停留时显示窗口预览", "Show window previews on pointer hover"), isOn: state.binding(\.dockPreviewOnHover))
            SettingsSlider(state.text("触发停留延迟", "Hover delay"), value: state.binding(\.dockPreviewDelay), in: 0...1.5) {
                String(format: "%.2f s", $0)
            }
            .disabled(!state.preferences.dockPreviewOnHover)
            SettingsRow(state.text("触发条件", "Show preview for")) {
                Picker(state.text("哪些应用显示", "Which apps show it"), selection: state.binding(\.dockPreviewMinWindows)) {
                    Text(state.text("所有运行中的应用", "Every running app")).tag(1)
                    Text(state.text("仅 2 个及以上窗口", "Apps with 2+ windows")).tag(2)
                }
                .labelsHidden()
                .frame(width: 190)
            }
            .disabled(!state.preferences.dockPreviewOnHover)
            SettingsToggle(state.text("在预览中显示窗口缩略图", "Include live window thumbnails"), isOn: state.binding(\.previews))
            if state.preferences.previews {
                PermissionNote(.screen, coordinator: coordinator, state: state)
            }
        }
    }

    // MARK: - 应用与排列

    private var apps: some View {
        Group {
            SettingsSection(
                state.text("系统程序坞", "System Dock"),
                footer: state.text("跟随开启时，系统程序坞里固定的应用、文件夹和留白会立刻反映到应用栏，之后系统程序坞的改动也会继续同步。运行中的应用仍补在文件夹前面。关闭跟随后，可用下面的按钮把当前系统程序坞另存为一个场景。", "While following is on, pinned apps, folders and spacers match the system Dock and keep matching as it changes. Running apps still appear ahead of folders. Turn following off to keep a scene of your own; the button below saves the system Dock as a scene.")
            ) {
                SettingsToggle(
                    state.text("跟随系统程序坞", "Follow the system Dock"),
                    isOn: Binding(get: { state.preferences.dockMirrorsSystemDock }, set: { on in
                        state.update {
                            $0.dockMirrorsSystemDock = on
                            if !on { $0.dockMirrorBaselineSaved = false }
                        }
                    })
                )
                SettingsRow(state.text("另存为场景", "Save as a scene"), detail: state.systemDockImportMessage) {
                    Button(state.text(state.systemDockImportBusy ? "正在读取…" : "保存为场景", state.systemDockImportBusy ? "Reading…" : "Save as scene")) {
                        coordinator.systemDockImporter.importLayout()
                    }
                    .controlSize(.small)
                    .disabled(state.systemDockImportBusy)
                }
            }

            SettingsSection(
                state.text("当前固定顺序", "Current pinned order"),
                footer: state.text("可在桌面应用栏上直接拖拽图标调整顺序，或从启动台拖入新应用。", "Drag icons directly on the app bar to reorder them, or drag apps from Launchpad to pin them."),
                accessory: {
                    Button(state.text("重置默认顺序", "Reset order")) { resetOrder() }
                        .buttonStyle(.link)
                        .font(.system(size: 12))
                }
            ) {
                ForEach(Array(currentOrder.enumerated()), id: \.offset) { index, item in
                    HStack(spacing: 10) {
                        Text("\(index + 1)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, alignment: .trailing)
                        switch item {
                        case .app(let id):
                            AsyncFileImage(url: state.appIndex[id]?.url).frame(width: 20, height: 20)
                            Text(state.appIndex[id]?.name ?? id).font(.system(size: 12.5)).lineLimit(1)
                        case .stack(let path):
                            Image(systemName: "folder.fill").font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 20)
                            Text((path as NSString).lastPathComponent).font(.system(size: 12.5)).lineLimit(1)
                        case .spacer:
                            Image(systemName: "line.diagonal").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 20)
                            Text(state.text("分隔线", "Divider")).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .settingsRowPadding(compact: true)
                }
            }
        }
    }

    private enum OrderEntry { case app(String), stack(String), spacer }
    private var currentOrder: [OrderEntry] {
        DockLayout.presented(state.preferences.dockItems, appIDs: DockLayout.appIDs(state.preferences.dockItems),
                             order: state.preferences.dockItemOrder).map { item in
            switch item.kind {
            case .app: return .app(item.value)
            case .stack: return .stack(item.value)
            case .spacer: return .spacer
            }
        }
    }

    // MARK: - 文件夹与废纸篓

    private var folders: some View {
        Group {
            SettingsSection(
                state.text("文件夹堆栈", "Folder stacks"),
                footer: state.text("每个堆栈可在弹出面板顶部单独修改视图、排序和数量上限；以上三项是新堆栈的默认值。", "Each stack can override its view style, sort order and item limit in its popover; these values are the defaults for unconfigured stacks."),
                accessory: {
                    Button(state.text("添加文件夹…", "Add folder…")) { addingFolder = true }
                }
            ) {
                SettingsRow(state.text("默认视图样式", "Default view style")) {
                    Picker("", selection: state.binding(\.dockStackDefaults.viewStyle)) {
                        Text(state.text("网格", "Grid")).tag(DockStackOptions.ViewStyle.grid)
                        Text(state.text("列表", "List")).tag(DockStackOptions.ViewStyle.list)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                SettingsRow(state.text("默认排序方式", "Default sort order")) {
                    Picker("", selection: state.binding(\.dockStackDefaults.sortOrder)) {
                        Text(state.text("名称", "Name")).tag(DockStackOptions.SortOrder.name)
                        Text(state.text("类型", "Kind")).tag(DockStackOptions.SortOrder.kind)
                        Text(state.text("添加日期", "Date added")).tag(DockStackOptions.SortOrder.dateAdded)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                SettingsToggle(
                    state.text("显示文件夹中的全部项目", "Show all items in folder"),
                    detail: state.text("像系统程序坞文件夹一样完整展示并支持滚动浏览。", "Shows every item in a scrollable grid, matching the system Dock."),
                    isOn: state.binding(\.dockStackDefaults.showAll)
                )
                if !state.preferences.dockStackDefaults.showAll {
                    SettingsSlider(
                        state.text("默认显示上限", "Default item limit"),
                        value: Binding(
                            get: { Double(state.preferences.dockStackDefaults.limit) },
                            set: { value in state.update { $0.dockStackDefaults.limit = DockStackOptions.clamp(Int(value.rounded())) } }
                        ),
                        in: 4...200,
                        step: 4
                    ) {
                        state.text("\(Int($0)) 项", "\(Int($0)) items")
                    }
                }
                SettingsToggle(state.text("在堆栈图标上显示新增角标", "Show badge for newly added items"), isOn: state.binding(\.dockShowsStackCount))

                ForEach(state.preferences.dockStacks, id: \.self) { path in
                    HStack(spacing: 10) {
                        AsyncFileImage(url: URL(fileURLWithPath: path)).frame(width: 20, height: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text((path as NSString).lastPathComponent).font(.system(size: 12.5))
                            Text(path).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        Button(state.text("移除", "Remove")) {
                            state.update { $0.dockStacks = DockStackReader.toggling(path, in: $0.dockStacks) }
                        }
                        .controlSize(.small)
                    }
                    .settingsRowPadding(compact: true)
                }
            }

            SettingsSection(
                state.text("分隔线与废纸篓", "Dividers & Trash"),
                footer: state.text("可在应用栏上拖动分隔线调整位置，或右键移除。废纸篓需要「完全磁盘访问」权限以读取空/满状态。", "Drag dividers on the bar to reposition them, or right-click to remove. Full Disk Access lets the Trash icon reflect whether the bin is empty or full.")
            ) {
                SettingsRow(
                    state.text("应用栏分隔线", "Bar dividers"),
                    detail: state.text("当前 \(DockLayout.spacers(state.preferences.dockItems).count) 个分隔线", "\(DockLayout.spacers(state.preferences.dockItems).count) dividers")
                ) {
                    HStack(spacing: 6) {
                        Button(state.text("添加分隔线", "Add divider")) {
                            state.addSpacer(.divider, before: nil, after: false)
                        }
                        if !DockLayout.spacers(state.preferences.dockItems).isEmpty {
                            Button(state.text("全部移除", "Remove all")) {
                                state.update { p in
                                    let ids = Set(DockLayout.spacers(p.dockItems).map(\.id))
                                    p.dockItems.removeAll { ids.contains($0.id) }
                                    p.dockItemOrder.removeAll { ids.contains($0) }
                                }
                            }
                        }
                    }
                    .controlSize(.small)
                }
                SettingsToggle(state.text("在应用栏末尾显示废纸篓", "Show Trash at the end of the bar"), isOn: state.binding(\.dockShowsTrash))
                if state.preferences.dockShowsTrash {
                    PermissionNote(.fullDisk, coordinator: coordinator, state: state)
                }
            }
        }
    }

    // MARK: - 工作场景

    private var scenes: some View {
        SettingsSection(
            state.text("工作场景", "Work scenes"),
            footer: state.text("为工作、开发或日常保留不同的固定应用与堆栈组合。切换场景只改变应用栏排列，不会关闭运行中的应用。", "Maintain separate sets of pinned apps and stacks for work, coding or leisure. Switching scenes updates the bar without quitting apps.")
        ) {
            ForEach(state.preferences.dockScenes) { scene in
                let active = state.preferences.activeDockSceneID == scene.id
                HStack(spacing: 10) {
                    Button {
                        state.update { $0.selectDockScene(scene.id) }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: active ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(active ? SettingsStyle.brand : .secondary)
                            Text(scene.name)
                                .font(.system(size: 13, weight: active ? .medium : .regular))
                            if active {
                                Text(state.text("当前使用", "Active"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button(state.text("删除", "Delete")) {
                        state.update { $0.removeDockScene(scene.id) }
                    }
                    .controlSize(.small)
                    .disabled(state.preferences.dockScenes.count < 2)
                }
                .settingsRowPadding(compact: true)
            }

            HStack(spacing: 8) {
                TextField(state.text("新场景名称（基于当前排列创建）", "New scene name (from current bar)"), text: $sceneName)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit { createScene() }
                Button(state.text("保存为新场景", "Save scene")) { createScene() }
                    .controlSize(.small)
                    .disabled(sceneName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || state.preferences.dockScenes.count >= 20)
            }
            .settingsRowPadding()
        }
    }

    // MARK: - Helpers

    private func presetTitle(_ preset: DockAppearancePreset) -> String {
        switch preset {
        case .compact: return state.text("紧凑", "Compact")
        case .balanced: return state.text("均衡", "Balanced")
        case .spacious: return state.text("舒展", "Spacious")
        }
    }
    private func createScene() {
        state.update { $0.createDockScene(name: sceneName, originalName: state.text("默认", "Default")) }
        sceneName = ""
    }
    private var fittedSlots: [DockBarSlot] {
        let apps = DockLayout.appIDs(state.preferences.dockItems).compactMap { state.appIndex[$0] }
        return apps.map { DockBarSlot.tile($0.id) } + [DockBarSlot.tile("trash"), DockBarSlot.tile("settings")]
    }
    private func resetOrder() {
        state.update { $0.dockAppOrder = []; $0.dockItemOrder = []; $0.dockItems = HubPreferences.defaultDockItems }
    }
}

/// A tiny screen with the bar drawn on the chosen edge.
struct DockEdgeChoice: View {
    let edge: String
    @ObservedObject var state: HubState
    private var selected: Bool { state.preferences.dockEdge == edge }

    var body: some View {
        Button { state.update { $0.dockEdge = edge } } label: {
            VStack(spacing: 4) {
                ZStack(alignment: alignment) {
                    RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.05))
                    RoundedRectangle(cornerRadius: 5).stroke(selected ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: selected ? 1.5 : 1)
                    bar.frame(width: barWidth, height: barHeight).padding(4)
                }
                .frame(width: 54, height: 36)
                Text(title).font(.system(size: 10.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
            }
        }
        .buttonStyle(.plain)
        .help(title)
    }

    private var title: String {
        switch edge {
        case "left": return state.text("左侧", "Left")
        case "right": return state.text("右侧", "Right")
        default: return state.text("底部", "Bottom")
        }
    }
    private var alignment: Alignment {
        switch edge {
        case "left": return .leading
        case "right": return .trailing
        default: return .bottom
        }
    }
    private var bar: some View {
        RoundedRectangle(cornerRadius: 2).fill(selected ? Color.accentColor : Color.primary.opacity(0.45))
    }
    private var barWidth: CGFloat { edge == "bottom" ? 38 : 5 }
    private var barHeight: CGFloat { edge == "bottom" ? 5 : 24 }
}

/// A compact live miniature of the bar, drawn from the same metrics and lens maths as the
/// real one. It exists only on the appearance page.
struct DockBarPreviewCard: View {
    @ObservedObject var state: HubState
    @ObservedObject private var glass = LiquidGlassAppearance.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let preferences = state.preferences
        let metrics = preferences.dockMetrics
        let layout = previewLayout(preferences)
        let natural = DockBarLayout.length(layout, iconSize: metrics.iconSize, spacing: metrics.iconSpacing)
        let usesLens = preferences.dockHoverEffect == "magnify" && metrics.magnifies
        let lensPush = usesLens ? DockMagnification.displacement(distance: .infinity, metrics: metrics) : 0
        let totalBarWidth = natural + 2 * lensPush
        let referenceWidth = max(320, totalBarWidth)
        let pointer = natural / 2
        let centers = DockBarLayout.centers(layout, iconSize: metrics.iconSize, spacing: metrics.iconSpacing)
        let scale = metrics.magnifies ? preferences.dockHoverScale : 1
        let corner = CGFloat(metrics.cornerRadius)
        let recipe = DockGlassRecipe.resolve(
            frost: preferences.dockGlassFrost,
            opacity: preferences.dockOpacity,
            reduceTransparency: reduceTransparency || glass.reduceTransparency
        )

        return SettingsSection(state.text("实时预览", "Live preview"), footer: caption) {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.78, green: 0.24, blue: 0.16),
                        Color(red: 0.14, green: 0.56, blue: 0.74),
                        Color(red: 0.88, green: 0.54, blue: 0.20)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .opacity(0.82)

                GeometryReader { geometry in
                    let shrink = min(1, max(0.1, (geometry.size.width - 28) / referenceWidth))
                    let icon = metrics.iconSize * shrink
                    let shape = RoundedRectangle(cornerRadius: corner * shrink, style: .continuous)
                    HStack(spacing: CGFloat(metrics.iconSpacing * shrink)) {
                        ForEach(Array(layout.enumerated()), id: \.element.id) { index, slot in
                            let center = index < centers.count ? centers[index] : 0
                            let tile = slot.kind == .tile
                            let magnified = tile && preferences.dockHoverEffect != "none"
                            let s = magnified ? DockMagnification.scale(distance: center - pointer, metrics: metrics) : 1
                            let shift = (tile && usesLens) ? DockMagnification.displacement(distance: center - pointer, metrics: metrics) : 0
                            let clamped = s > 1 ? 1 + (s - 1) * (scale - 1) / max(0.0001, scale - 1) : 1
                            previewSymbol(slot, icon: icon, preferences: preferences)
                                .scaleEffect(clamped, anchor: .bottom)
                                .offset(x: tile ? CGFloat(shift * shrink) : 0)
                                .frame(width: CGFloat(slot.width(iconSize: metrics.iconSize) * shrink), height: icon, alignment: .bottom)
                        }
                    }
                    .padding(.horizontal, CGFloat((DockBarLayout.padding + lensPush) * shrink))
                    .padding(.vertical, 6)
                    .background {
                        shape
                            .fill(.clear)
                            .glassEffect(recipe.style == .clear ? .clear : .regular, in: shape)
                            .opacity(recipe.plateAlpha)
                    }
                    .overlay {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.65), .white.opacity(0.16), .white.opacity(0.34)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.8
                        )
                        .opacity(recipe.rimAlpha)
                    }
                    .overlay {
                        if preferences.dockBorderWidth > 0 {
                            shape.stroke(Color.primary.opacity(0.28), lineWidth: CGFloat(preferences.dockBorderWidth))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }
            .frame(height: min(92, DockBarLayout.barHeight(iconSize: metrics.iconSize, reflections: preferences.dockReflections) + 18))
            .padding(.horizontal, SettingsStyle.rowHorizontal)
            .padding(.vertical, 10)
        }
    }

    /// The same pinned order the bar draws: apps, then the file separator, folders and
    /// spacers where they actually sit. Dropping anything that is missing from the app
    /// index is what made this miniature disagree with both the bar and the system Dock.
    private func previewLayout(_ preferences: HubPreferences) -> [DockBarSlot] {
        var layout: [DockBarSlot] = []
        var sawApp = false
        var separatedFiles = false
        for item in preferences.dockItems {
            switch item.kind {
            case .app:
                sawApp = true
                layout.append(.tile(item.id))
            case .stack:
                if sawApp, !separatedFiles {
                    layout.append(.separator("files-separator"))
                    separatedFiles = true
                }
                layout.append(.tile(item.id))
            case .spacer:
                if let spacer = item.spacer { layout.append(.spacer(item.id, spacer)) }
            }
        }
        if preferences.dockShowsTrash { layout.append(.tile("trash")) }
        return layout
    }

    @ViewBuilder private func previewSymbol(_ slot: DockBarSlot, icon: CGFloat, preferences: HubPreferences) -> some View {
        if slot.id == "trash" {
            Image(systemName: "trash").resizable().scaledToFit()
                .frame(width: icon * 0.62, height: icon * 0.62)
                .foregroundStyle(.secondary)
                .frame(width: icon, height: icon)
        } else if slot.kind == .separator {
            Rectangle().fill(Color.primary.opacity(0.25))
                .frame(width: 1, height: icon * 0.65)
        } else if let item = preferences.dockItems.first(where: { $0.id == slot.id }) {
            switch item.kind {
            case .app:
                AsyncFileImage(url: state.appIndex[item.value]?.url).frame(width: icon, height: icon)
            case .stack:
                AsyncFileImage(url: URL(fileURLWithPath: item.value)).frame(width: icon, height: icon)
            case .spacer:
                Rectangle().fill(Color.primary.opacity(0.25)).frame(width: 1, height: icon * 0.65)
            }
        }
    }

    private var caption: String {
        let preferences = state.preferences
        let size = String(format: "%.0f pt", state.preferences.dockIconSize)
        let hover: String
        switch preferences.dockHoverEffect {
        case "none": hover = state.text("悬停无放大", "no hover scaling")
        case "scale": hover = state.text("悬停单图标放大", "hover scales icon")
        default: hover = state.text("悬停透镜放大", "hover lens magnification")
        }
        let lens = preferences.dockHoverEffect == "none" ? "" : String(format: state.text("（最高 %.2f×）", " (up to %.2f×)"), preferences.dockHoverScale)
        return state.text("图标 \(size)，\(hover)\(lens)。", "Icons at \(size), \(hover)\(lens).")
    }
}
