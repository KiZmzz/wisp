import SwiftUI
import HubCore

/// The launcher's settings, split into four pages. Only the selected page is built.
struct LauncherSettingsView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    let page: String
    @State private var hiddenQuery = ""
    @State private var showingReorganize = false

    var body: some View {
        SettingsForm {
            switch page {
            case "browsing": browsing
            case "apps": apps
            case "layout": layout
            default: appearance
            }
        }
        .sheet(isPresented: $showingReorganize) { LauncherReorganizeSheet(state: state, currentPage: 0) }
    }

    // MARK: - 外观与网格

    private var appearance: some View {
        Group {
            SettingsSection(state.text("快速打开", "Launch")) {
                SettingsRow(state.text("启动台全屏/窗口面板", "Launchpad overlay")) {
                    Button(state.text("打开启动台", "Open Launchpad")) { coordinator.showLauncher() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }

            SettingsSection(state.text("显示与网格", "Display & grid")) {
                SettingsRow(state.text("显示模式", "Display mode")) {
                    Picker("", selection: state.binding(\.launcher.windowed)) {
                        Text(state.text("全屏", "Full screen")).tag(false)
                        Text(state.text("窗口", "Window")).tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                SettingsRow(state.text("翻页方式", "Paging style")) {
                    Picker("", selection: state.binding(\.launcher.scrolling)) {
                        Text(state.text("分页", "Paged")).tag(false)
                        Text(state.text("纵向滚动", "Scroll")).tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                SettingsRow(state.text("网格行列", "Grid dimensions")) {
                    HStack(spacing: 12) {
                        Stepper(state.text("\(state.preferences.launcher.columns) 列", "\(state.preferences.launcher.columns) cols"), value: state.binding(\.launcher.columns), in: 4...12)
                        Stepper(state.text("\(state.preferences.launcher.rows) 行", "\(state.preferences.launcher.rows) rows"), value: state.binding(\.launcher.rows), in: 3...8)
                    }
                    .font(.system(size: 12).monospacedDigit())
                }
                SettingsSlider(state.text("图标大小", "Icon size"), value: state.binding(\.launcher.iconSize), in: 40...128, step: 2) {
                    "\(Int($0)) pt"
                }
                SettingsToggle(state.text("隐藏应用名称", "Hide app names"), isOn: state.binding(\.launcher.hideNames))
                SettingsRow(state.text("背景样式", "Background style")) {
                    Picker("", selection: state.binding(\.launcher.background)) {
                        Text(state.text("模糊壁纸", "Blurred wallpaper")).tag("blur")
                        Text(state.text("系统壁纸", "System wallpaper")).tag("wallpaper")
                        Text(state.text("液态玻璃", "Liquid glass")).tag("glass")
                    }
                    .labelsHidden()
                    .frame(width: 170)
                }
                SettingsToggle(
                    state.text("全屏时盖住程序坞与菜单栏", "Cover Dock and menu bar in full screen"),
                    isOn: state.binding(\.launcherCoversSystemUI)
                )
            }

            ShortcutSection(actions: [.launcher], coordinator: coordinator, state: state)
        }
    }

    // MARK: - 浏览与手势

    private var browsing: some View {
        SettingsSection(
            state.text("屏幕与触发手势", "Display & gestures"),
            footer: state.text("在启动台中按住 ⌘ 点选或框选可批量移动、建夹与隐藏；在搜索栏旁或背景空白处右键可打开快捷菜单。", "Hold ⌘ to click or drag-select multiple apps for moving, grouping or hiding. Right-click the background or beside Search for the context menu.")
        ) {
            SettingsRow(state.text("重新打开时回到第一页", "Return to first page")) {
                Picker("", selection: state.binding(\.launcher.returnHomeAfter)) {
                    Text(state.text("从不", "Never")).tag(0.0)
                    Text(state.text("始终", "Always")).tag(-1.0)
                    Text(state.text("5 秒后", "After 5 s")).tag(5.0)
                    Text(state.text("15 秒后", "After 15 s")).tag(15.0)
                    Text(state.text("30 秒后", "After 30 s")).tag(30.0)
                    Text(state.text("1 分钟后", "After 1 min")).tag(60.0)
                    Text(state.text("5 分钟后", "After 5 min")).tag(300.0)
                }
                .labelsHidden()
                .frame(width: 170)
            }
            SettingsRow(state.text("显示在哪个显示器", "Target display")) {
                Picker("", selection: state.binding(\.launcher.screen)) {
                    Text(state.text("指针所在显示器", "Pointer display")).tag("cursor")
                    Text(state.text("当前活动显示器", "Active display")).tag("active")
                    Text(state.text("主显示器", "Main display")).tag("main")
                    Text(state.text("程序坞所在显示器", "Dock display")).tag("dock")
                }
                .labelsHidden()
                .frame(width: 170)
            }
            SettingsRow(state.text("屏幕触发角", "Hot corner")) {
                Picker("", selection: state.binding(\.launcher.hotCorner)) {
                    Text(state.text("关闭", "Off")).tag("off")
                    Text(state.text("左上角", "Top left")).tag("topLeft")
                    Text(state.text("右上角", "Top right")).tag("topRight")
                    Text(state.text("左下角", "Bottom left")).tag("bottomLeft")
                    Text(state.text("右下角", "Bottom right")).tag("bottomRight")
                }
                .labelsHidden()
                .frame(width: 170)
            }
            if LauncherHotCorner.systemConflict(state.preferences.launcher.hotCorner) {
                SettingsNote(.warning, state.text("该角已被 macOS 系统触发角占用，请先在系统设置中释放。", "This corner is already assigned in macOS System Settings."))
            }
            SettingsRow(state.text("触控板捏合手势", "Trackpad pinch gesture")) {
                Picker("", selection: state.binding(\.launcher.pinch)) {
                    Text(state.text("关闭", "Off")).tag("off")
                    Text(state.text("三指捏合", "Three-finger pinch")).tag("three")
                    Text(state.text("四指或五指捏合", "Four or five fingers")).tag("fourOrFive")
                    Text(state.text("五指捏合", "Five-finger pinch")).tag("five")
                }
                .labelsHidden()
                .frame(width: 170)
            }
            if state.preferences.launcher.pinch != "off" {
                if state.launcherGestureReady {
                    SettingsNote(.success, state.text("全局捏合已就绪：向内合拢打开，向外张开关闭", "Global pinch ready: pinch in to open, spread to close"))
                } else {
                    SettingsNote(.warning, state.text("触控板全局手势需要辅助功能权限。", "Global trackpad gesture requires Accessibility access."), actionTitle: state.text("权限中心", "Permissions")) {
                        coordinator.showPermissions()
                    }
                }
            }
        }
    }

    // MARK: - 应用管理

    private var apps: some View {
        Group {
            SettingsSection(
                state.text("排序规则", "Sorting rules"),
                footer: state.text("自动排序不会覆盖手动排列的数据；切回「自定义」即可恢复自由拖拽排序。", "Automatic sorting preserves your custom arrangement. Switch back to Custom to drag items freely.")
            ) {
                SettingsRow(state.text("排序方式", "Sort order")) {
                    Picker("", selection: state.binding(\.launcher.sort)) {
                        ForEach(LauncherSort.allCases, id: \.self) { Text($0.title(english: state.english)).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }
                SettingsToggle(state.text("降序排列", "Descending order"), isOn: state.binding(\.launcher.descending))
                    .disabled(state.preferences.launcher.sort == .custom)
                SettingsRow(state.text("文件夹位置", "Folder placement")) {
                    placement(state.binding(\.launcher.folders))
                }
                .disabled(state.preferences.launcher.sort == .custom)
                SettingsRow(state.text("系统应用位置", "Apple app placement")) {
                    placement(state.binding(\.launcher.appleApps))
                }
                .disabled(state.preferences.launcher.sort == .custom)
                SettingsToggle(state.text("同时排序文件夹内应用", "Also sort apps inside folders"), isOn: state.binding(\.launcher.sortFolderContents))
                    .disabled(state.preferences.launcher.sort == .custom)
            }

            SettingsSection(
                state.text("扫描目录与搜索", "App sources & search"),
                footer: state.text("默认扫描系统与用户「应用程序」目录，可额外添加自定义目录。", "System and user Applications folders are scanned by default."),
                accessory: {
                    HStack(spacing: 8) {
                        Text(state.text("共 \(state.apps.count) 个应用", "\(state.apps.count) apps"))
                            .font(SettingsStyle.detail)
                            .foregroundStyle(.secondary)
                        Button(state.text("重新扫描", "Rescan")) { coordinator.catalog.refresh() }
                            .disabled(state.isScanning)
                        Button(state.text("添加目录…", "Add folder…")) { LauncherLibraryActions.addSource(coordinator: coordinator) }
                    }
                }
            ) {
                ForEach(state.preferences.launcher.sourceFolders, id: \.self) { path in
                    HStack(spacing: 8) {
                        Image(systemName: "folder").font(.system(size: 11.5)).foregroundStyle(.secondary)
                        Text(path).font(.system(size: 11.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button(state.text("移除", "Remove")) {
                            state.update { $0.launcher.sourceFolders.removeAll { $0 == path } }
                            coordinator.catalog.refresh()
                        }
                        .controlSize(.small)
                    }
                    .settingsRowPadding(compact: true)
                }
                SettingsToggle(state.text("搜索结果按最近使用优先排序", "Prioritize recently used apps in search"), isOn: state.binding(\.launcherRecents))
                SettingsToggle(state.text("在搜索结果中显示已隐藏的应用", "Include hidden apps in search results"), isOn: state.binding(\.launcher.searchHidden))
            }

            SettingsSection(
                state.text("隐藏的应用", "Hidden apps"),
                accessory: {
                    if !state.preferences.hiddenApps.isEmpty {
                        Button(state.text("全部取消隐藏", "Unhide all")) {
                            state.update { $0.hiddenApps = [] }
                        }
                    }
                }
            ) {
                let hiddenList = state.launcherApps.filter {
                    state.preferences.hiddenApps.contains($0.id) && (hiddenQuery.isEmpty || $0.matches(hiddenQuery))
                }
                if state.preferences.hiddenApps.isEmpty {
                    SettingsNote(.info, state.text("当前没有隐藏的应用。可在启动台中右键应用图标选择隐藏。", "No hidden apps. Right-click an app in Launchpad to hide it."))
                } else {
                    TextField(state.text("筛选隐藏的应用", "Filter hidden apps"), text: $hiddenQuery)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .settingsRowPadding(compact: true)
                    ForEach(hiddenList) { app in
                        HStack(spacing: 8) {
                            AsyncFileImage(url: app.url).frame(width: 20, height: 20)
                            Text(app.name).font(.system(size: 12))
                            Spacer(minLength: 8)
                            Button(state.text("取消隐藏", "Unhide")) {
                                state.update { $0.hiddenApps.removeAll { $0 == app.id } }
                            }
                            .controlSize(.small)
                        }
                        .settingsRowPadding(compact: true)
                    }
                }
            }
        }
    }

    private func placement(_ value: Binding<LauncherPlacement>) -> some View {
        Picker("", selection: value) {
            ForEach(LauncherPlacement.allCases, id: \.self) { Text($0.title(english: state.english)).tag($0) }
        }
        .labelsHidden()
        .frame(width: 160)
    }

    // MARK: - 布局与备份

    private var layout: some View {
        Group {
            SettingsSection(
                state.text("网格整理", "Grid organization"),
                footer: state.text("执行整理或导入前会自动保存一份原布局快照。", "A backup snapshot is automatically saved before reorganizing or importing.")
            ) {
                SettingsRow(state.text("整理页面与文件夹", "Reorganize pages & folders")) {
                    HStack(spacing: 6) {
                        Button(state.text("整理布局…", "Reorganize…")) { showingReorganize = true }
                        Button(state.text("消除空位", "Compact slots")) { reorganize(ungroup: false) }
                        Button(state.text("解散所有文件夹", "Ungroup all")) { reorganize(ungroup: true) }
                    }
                    .controlSize(.small)
                }
            }

            SettingsSection(
                state.text("备份与迁移", "Backups & migration"),
                footer: state.launcherDataNotice ?? state.text("仅读取系统启动台或 LaunchOS 的排列与文件夹，不会修改原数据。", "Reads System Launchpad or LaunchOS layouts without modifying their files.")
            ) {
                SettingsRow(state.text("备份文件", "Backup files")) {
                    HStack(spacing: 6) {
                        Button(state.text("导出备份…", "Export…")) { LauncherLibraryActions.export(state) }
                        Button(state.text("导入备份…", "Import…")) { LauncherLibraryActions.importBackup(state) }
                        Button(state.text("查看自动备份", "Show backups")) {
                            NSWorkspace.shared.open(state.directory.appendingPathComponent("Launcher Backups"))
                        }
                    }
                    .controlSize(.small)
                }
                SettingsRow(state.text("从外部布局导入", "Import external layout")) {
                    HStack(spacing: 6) {
                        Button(state.text("导入系统启动台", "From System Launchpad")) { LauncherLibraryActions.importSystem(state) }
                        Button(state.text("导入 LaunchOS", "From LaunchOS")) { LauncherLibraryActions.importLaunchOS(state) }
                    }
                    .controlSize(.small)
                }
            }

            SettingsSection(state.text("启动项", "Startup")) {
                LauncherLoginToggle(state: state)
            }
        }
    }

    private func reorganize(ungroup: Bool) {
        do {
            try LauncherLibraryActions.checkpoint(state)
            let items = ungroup ? LauncherLayout.ungroup(Set(state.launcherItems.filter(\.isFolder).map(\.id)), items: state.launcherItems) : state.launcherItems
            state.saveLauncher(items.filter { !$0.isEmptySlot })
            state.update { $0.launcher.sort = .custom }
        } catch { state.report(error) }
    }
}
