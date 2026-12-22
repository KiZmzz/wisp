import SwiftUI
import HubCore
import AVFoundation

/// Native macOS 26/27 Liquid Glass settings window built on `NavigationSplitView`,
/// native `.sidebar` list presentation, unified Liquid Glass toolbar with history
/// navigation, and balanced System Settings grouped cards.
struct DashboardView: View {
    @ObservedObject var coordinator: HubCoordinator
    @ObservedObject var state: HubState
    /// Which group heading is under the page's top edge. Shared with the keyboard monitor so
    /// ⌥⌘↓ continues from what is on screen. A caller may hand one in (a test reading where the
    /// page actually landed); otherwise the view owns it.
    private let suppliedTracker: SettingsScrollTracker?
    @StateObject private var ownTracker = SettingsScrollTracker()
    private var tracker: SettingsScrollTracker { suppliedTracker ?? ownTracker }

    init(coordinator: HubCoordinator, state: HubState, tracker: SettingsScrollTracker? = nil) {
        self.coordinator = coordinator
        self.state = state
        self.suppliedTracker = tracker
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            SettingsSidebar(coordinator: coordinator, state: state)
                .navigationSplitViewColumnWidth(min: 210, ideal: SettingsStyle.sidebarWidth, max: 260)
        } detail: {
            SettingsDetail(coordinator: coordinator, state: state, tracker: tracker)
        }
        .navigationSplitViewStyle(.balanced)
        .modifier(SettingsKeyboard(coordinator: coordinator, tracker: tracker))
        .alert("Wisp", isPresented: Binding(get: { state.notice != nil }, set: { if !$0 { state.notice = nil } })) {
            Button(state.text("好", "OK")) { state.notice = nil }
        } message: { Text(state.notice ?? "") }
    }
}

// MARK: - Sidebar

private struct SettingsSidebar: View {
    @ObservedObject var coordinator: HubCoordinator
    @ObservedObject var state: HubState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var query: String { coordinator.settingsQuery.trimmingCharacters(in: .whitespaces) }

    private static let coreModules: [HubModule] = [.dock, .launcher, .switcher, .layout]
    private static let toolModules: [HubModule] = [.capture, .recorder, .files, .mouse, .shelf]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            searchField
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 8)

            if query.isEmpty {
                navigationList
            } else {
                searchResults
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .modifier(SidebarGlassPanel(reduceTransparency: reduceTransparency, dark: colorScheme == .dark))
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .padding(.bottom, 8)
        .padding(.top, 4)
    }

    // MARK: Search Pill

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(state.text("搜索设置", "Search"), text: $coordinator.settingsQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
            if !coordinator.settingsQuery.isEmpty {
                Button { coordinator.settingsQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(state.text("清除搜索", "Clear search"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background {
            if reduceTransparency {
                Capsule().fill(Color(nsColor: .controlBackgroundColor))
            } else {
                Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06))
            }
        }
        .overlay(
            Capsule().strokeBorder(
                Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                lineWidth: 0.6
            )
        )
    }

    // MARK: Liquid Glass Sidebar List

    private var navigationList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                sidebarButton(active: coordinator.route == .overview) {
                    coordinator.select(.overview)
                } content: { active in
                    overviewRow(active: active)
                }

                sidebarSectionHeader(state.text("核心体验", "Core"))
                ForEach(Self.coreModules) { module in
                    sidebarButton(active: coordinator.route == .module(module)) {
                        coordinator.select(.module(module))
                    } content: { active in
                        moduleRow(module, active: active)
                    }
                }

                sidebarSectionHeader(state.text("效率工具", "Tools"))
                ForEach(Self.toolModules) { module in
                    sidebarButton(active: coordinator.route == .module(module)) {
                        coordinator.select(.module(module))
                    } content: { active in
                        moduleRow(module, active: active)
                    }
                }

                sidebarSectionHeader(state.text("系统", "System"))
                sidebarButton(active: coordinator.route == .shortcuts) {
                    coordinator.select(.shortcuts)
                } content: { active in
                    navRow(state.text("快捷键", "Shortcuts"), symbol: "keyboard", color: .orange, active: active)
                }
                sidebarButton(active: coordinator.route == .permissions) {
                    coordinator.select(.permissions)
                } content: { active in
                    navRow(state.text("权限中心", "Permissions"), symbol: "lock.shield.fill", color: .gray, active: active)
                }
                languageRow
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 10)
        }
    }

    private var primarySidebarText: Color {
        colorScheme == .dark ? Color.white.opacity(0.92) : Color.black.opacity(0.86)
    }
    private var secondarySidebarText: Color {
        colorScheme == .dark ? Color.white.opacity(0.56) : Color.black.opacity(0.50)
    }

    private func sidebarSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(secondarySidebarText)
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .padding(.bottom, 3)
    }

    private func sidebarButton<Content: View>(active: Bool, action: @escaping () -> Void, @ViewBuilder content: (Bool) -> Content) -> some View {
        Button(action: action) {
            content(active)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    if active {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.accentColor.gradient)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(.white.opacity(0.24), lineWidth: 0.6)
                            )
                            .shadow(color: Color.accentColor.opacity(0.28), radius: 5, y: 1.5)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func overviewRow(active: Bool) -> some View {
        let on = HubModule.allCases.filter(state.enabled).count
        let total = HubModule.allCases.count
        return HStack(spacing: 10) {
            SettingsAppIconBadge(symbol: "square.grid.2x2.fill", color: active ? .white.opacity(0.24) : .accentColor, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(state.text("概览", "Overview"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(active ? Color.white : primarySidebarText)
                    .lineLimit(1)
                Text(state.text("已启用 \(on) / \(total) 个模块", "\(on) of \(total) active"))
                    .font(SettingsStyle.navDetail)
                    .foregroundStyle(active ? Color.white.opacity(0.84) : secondarySidebarText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private func moduleRow(_ module: HubModule, active: Bool) -> some View {
        let enabled = state.enabled(module)
        return HStack(spacing: 10) {
            SettingsAppIconBadge(symbol: module.symbol, color: settingsModuleColor(module), size: 22, enabled: enabled || active)
            Text(module.title(english: state.english))
                .font(.system(size: 13, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? Color.white : (enabled ? primarySidebarText : secondarySidebarText))
                .lineLimit(1)
                .minimumScaleFactor(0.9)
            Spacer(minLength: 4)
            if !enabled {
                Circle()
                    .strokeBorder(active ? Color.white.opacity(0.7) : secondarySidebarText, lineWidth: 1.2)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
        }
        .frame(height: 24)
    }

    private func navRow(_ title: String, symbol: String, color: Color, active: Bool) -> some View {
        HStack(spacing: 10) {
            SettingsAppIconBadge(symbol: symbol, color: color, size: 22)
            Text(title)
                .font(.system(size: 13, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? Color.white : primarySidebarText)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(height: 24)
    }

    private var languageRow: some View {
        HStack(spacing: 10) {
            SettingsAppIconBadge(symbol: "globe", color: .blue, size: 22)
            Text(state.text("语言", "Language"))
                .font(SettingsStyle.navLabel)
                .foregroundStyle(primarySidebarText)
                .lineLimit(1)
            Spacer(minLength: 4)
            Menu {
                Button("简体中文") { state.update { $0.language = "zh-Hans" } }
                Button("English") { state.update { $0.language = "en" } }
            } label: {
                HStack(spacing: 4) {
                    Text(state.english ? "English" : "简体中文")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(primarySidebarText)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(secondarySidebarText)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    (colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.05)),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09), lineWidth: 0.5)
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(height: 34)
    }

    // MARK: Search Results

    @ViewBuilder private var searchResults: some View {
        let results = SettingsCatalog.allGroups.filter { $0.page.matches(coordinator.settingsQuery) }
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                if results.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(state.text("没有匹配的设置", "No matching settings"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(secondarySidebarText)
                        Text(state.text("试试「放大」「不透明度」「截图」或模块名。", "Try “magnify”, “opacity”, “screenshot” or a module name."))
                            .font(SettingsStyle.navDetail)
                            .foregroundStyle(secondarySidebarText.opacity(0.8))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                    .accessibilityElement(children: .combine)
                }
                ForEach(results, id: \.id) { entry in
                    Button {
                        coordinator.reveal(entry.id.group, in: entry.id.module)
                    } label: {
                        HStack(spacing: 10) {
                            SettingsAppIconBadge(symbol: entry.id.module.symbol, color: settingsModuleColor(entry.id.module), size: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.page.title(english: state.english))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(primarySidebarText)
                                    .lineLimit(1)
                                Text(entry.id.module.title(english: state.english))
                                    .font(SettingsStyle.navDetail)
                                    .foregroundStyle(secondarySidebarText)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.down.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(secondarySidebarText)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(state.text("\(entry.id.module.title(english: false))：\(entry.page.title(english: false))", "\(entry.id.module.title(english: true)), \(entry.page.title(english: true))"))
                    .accessibilityHint(state.text("跳到该分组", "Jump to this group"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 12)
        }
    }
}

private struct SidebarGlassPanel: ViewModifier {
    let reduceTransparency: Bool
    let dark: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.7))
        } else {
            content
                .background(
                    shape.fill(dark ? Color.white.opacity(0.05) : Color.white.opacity(0.68))
                )
                .glassEffect(.regular, in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [dark ? .white.opacity(0.16) : .white.opacity(0.90),
                                     dark ? .white.opacity(0.06) : .black.opacity(0.07)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.7
                    )
                )
                .shadow(color: .black.opacity(dark ? 0.28 : 0.06), radius: dark ? 10 : 6, y: 2)
        }
    }
}

func settingsModuleColor(_ module: HubModule) -> Color {
    switch module {
    case .dock: return .blue
    case .launcher: return .purple
    case .switcher: return .indigo
    case .layout: return .teal
    case .capture: return .red
    case .recorder: return .pink
    case .files: return .orange
    case .mouse: return .brown
    case .shelf: return .cyan
    }
}

// MARK: - Detail

private struct SettingsDetail: View {
    @ObservedObject var coordinator: HubCoordinator
    @ObservedObject var state: HubState
    /// Shared with the keyboard monitor: which heading sits under the page's top edge.
    let tracker: SettingsScrollTracker
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// The group a search or a keyboard step just aimed at, lit briefly so the eye can find it.
    @State private var flashed: String?

    /// The scroll view's own coordinate space, so a heading's offset is measured against the
    /// viewport rather than the window.
    static let pageSpace = "settingsPage"

    var body: some View {
        Group {
            switch coordinator.route {
            case .module(let module):
                moduleScroll(module)
            default:
                ScrollView {
                    simplePage
                }
                .id(pageKey)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsStyle.canvasBackground.ignoresSafeArea())
        .navigationTitle(pageTitle)
        .toolbar { detailToolbar }
    }

    // MARK: Native Liquid Glass Toolbar

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                coordinator.goBack()
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(!coordinator.canGoBack)
            .help(state.text("后退", "Back"))

            Button {
                coordinator.goForward()
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!coordinator.canGoForward)
            .help(state.text("前进", "Forward"))
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if case .module(let module) = coordinator.route {
                let groups = SettingsCatalog.pages(for: module)
                if groups.count > 1 && state.enabled(module) {
                    Menu {
                        ForEach(groups) { group in
                            Button {
                                coordinator.reveal(group.id, in: module)
                            } label: {
                                Label(group.title(english: state.english), systemImage: group.symbol)
                            }
                        }
                    } label: {
                        Label(state.text("跳转分组", "Sections"), systemImage: "list.bullet.indent")
                    }
                    .help(state.text("快速跳转到此模块的设置分组", "Jump to a section in this module"))
                }
            }
            toolbarQuickAction
        }
    }

    @ViewBuilder
    private var toolbarQuickAction: some View {
        switch coordinator.route {
        case .module(.switcher):
            Button {
                coordinator.showSwitcher()
            } label: {
                Label(state.text("打开切换器", "Open Switcher"), systemImage: "rectangle.on.rectangle")
            }
            .disabled(!state.enabled(.switcher))
        case .module(.launcher):
            Button {
                coordinator.showLauncher()
            } label: {
                Label(state.text("打开启动台", "Open Launchpad"), systemImage: "square.grid.3x3.fill")
            }
            .disabled(!state.enabled(.launcher))
        case .module(.capture):
            Button {
                coordinator.capture.capture(.area)
            } label: {
                Label(state.text("区域截图", "Capture Area"), systemImage: "camera.viewfinder")
            }
            .disabled(!state.enabled(.capture))
        case .module(.shelf):
            Button {
                coordinator.shelfPanel.toggle()
            } label: {
                Label(state.text("显示暂存架", "Toggle Shelf"), systemImage: "tray.full")
            }
            .disabled(!state.enabled(.shelf))
        default:
            EmptyView()
        }
    }

    private var pageTitle: String {
        switch coordinator.route {
        case .overview: return state.text("概览", "Overview")
        case .shortcuts: return state.text("快捷键", "Shortcuts")
        case .permissions: return state.text("权限中心", "Permissions")
        case .module(let module): return module.title(english: state.english)
        }
    }

    private var pageKey: String {
        switch coordinator.route {
        case .overview: return "overview"
        case .shortcuts: return "shortcuts"
        case .permissions: return "permissions"
        case .module(let module): return module.rawValue
        }
    }

    /// Overview, shortcuts and permissions: one short page each, no headings to aim at.
    private var simplePage: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            switch coordinator.route {
            case .permissions:
                pageHeroBanner(
                    symbol: "lock.shield.fill",
                    color: .gray,
                    title: state.text("权限中心", "Permissions"),
                    subtitle: state.text("集中管理辅助功能、屏幕录制、麦克风与访达扩展授权。", "Manage Accessibility, Screen Recording, Microphone and Finder extension access.")
                )
                PermissionPane(center: coordinator.permissions, state: state)
            case .shortcuts:
                pageHeroBanner(
                    symbol: "keyboard",
                    color: .orange,
                    title: state.text("快捷键", "Shortcuts"),
                    subtitle: state.text("自定义全局快捷键并自动检测系统或应用冲突。", "Customize global shortcuts and automatically detect system or app conflicts.")
                )
                ShortcutPane(coordinator: coordinator, state: state)
            default:
                SettingsOverview(coordinator: coordinator, state: state)
            }
        }
        .toggleStyle(.switch)
        .modifier(PageInsets())
        .padding(.vertical, SettingsStyle.pageVertical)
    }

    private func pageHeroBanner(symbol: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 14) {
            SettingsAppIconBadge(symbol: symbol, color: color, size: 42)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                Text(subtitle)
                    .font(SettingsStyle.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .modifier(SettingsCardSurface(cornerRadius: 14))
    }

    // MARK: Module page

    /// Every theme of one module on one scrolling page, each under a sticky heading.
    private func moduleScroll(_ module: HubModule) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing, pinnedViews: [.sectionHeaders]) {
                    moduleHeroCard(module)
                        .modifier(PageInsets())
                    if state.enabled(module) || DashboardView.tourShowsDisabledPages {
                        ForEach(SettingsCatalog.pages(for: module)) { group in
                            Section {
                                groupBody(module, group)
                            } header: {
                                groupHeading(module, group)
                            }
                        }
                    } else {
                        disabledModule(module)
                            .modifier(PageInsets())
                    }
                }
                .padding(.vertical, SettingsStyle.pageVertical)
                .toggleStyle(.switch)
            }
            .coordinateSpace(name: Self.pageSpace)
            .task(id: scrollGoal) { await scroll(using: proxy) }
        }
    }

    /// macOS System Settings style Hero Banner Card for each module: icon badge, title,
    /// concise summary, active status pill, and master switch in one crisp card.
    private func moduleHeroCard(_ module: HubModule) -> some View {
        let enabled = state.enabled(module)
        let color = settingsModuleColor(module)
        return HStack(alignment: .center, spacing: 14) {
            SettingsAppIconBadge(symbol: module.symbol, color: color, size: 44, enabled: enabled)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(module.title(english: state.english))
                        .font(.system(size: 16, weight: .semibold))
                    Text(enabled ? state.text("已启用", "On") : state.text("已关闭", "Off"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(enabled ? SettingsStyle.brand : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (enabled ? SettingsStyle.brand.opacity(0.14) : Color.primary.opacity(0.06)),
                            in: Capsule()
                        )
                }
                Text(moduleDescription(module, state: state))
                    .font(SettingsStyle.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle(module.title(english: state.english), isOn: state.moduleBinding(module))
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .modifier(SettingsCardSurface(cornerRadius: 14))
        .help(state.text("启用或关闭整个模块。关闭后配置和数据都会保留。", "Turn the whole module on or off. Settings and data are kept."))
    }

    @ViewBuilder private func groupBody(_ module: HubModule, _ group: SettingsPage) -> some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
            if group.id == SettingsCatalog.firstGroup(module) {
                ModulePrelude(module: module, coordinator: coordinator, state: state)
            }
            modulePage(module, group.id)
        }
        .modifier(PageInsets())
    }

    /// Sticky frosted section heading: names the active theme while scrolling and serves
    /// as the scroll target and keyboard landmark.
    private func groupHeading(_ module: HubModule, _ group: SettingsPage) -> some View {
        let lit = flashed == group.id
        let color = settingsModuleColor(module)
        return HStack(spacing: 7) {
            Image(systemName: group.symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(lit ? Color.accentColor : color)
                .frame(width: 18, height: 18)
                .background((lit ? Color.accentColor : color).opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .accessibilityHidden(true)
            Text(group.title(english: state.english))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(lit ? Color.accentColor : Color.primary)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .modifier(PageInsets())
        .background {
            if reduceTransparency {
                SettingsStyle.canvasBackground
            } else {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial)
                    SettingsStyle.canvasBackground.opacity(colorScheme == .dark ? 0.55 : 0.65)
                }
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                .frame(height: 0.5)
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(SettingsDetail.pageSpace)).minY } action: { top in
            tracker.record(SettingsGroupID(module: module, group: group.id), top: top)
        }
        .id(SettingsGroupID(module: module, group: group.id))
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: Aiming

    private struct ScrollGoal: Equatable {
        let module: HubModule
        let group: SettingsGroupID
        let token: Int
    }

    private var scrollGoal: ScrollGoal? {
        guard let reveal = coordinator.reveal else { return nil }
        return ScrollGoal(module: reveal.group.module, group: reveal.group, token: reveal.token)
    }

    private func scroll(using proxy: ScrollViewProxy) async {
        guard let reveal = coordinator.reveal,
              let module = coordinator.selectedModule,
              reveal.group.module == module else { return }
        for pass in 0..<2 {
            if pass > 0 {
                try? await Task.sleep(nanoseconds: 120_000_000)
                if Task.isCancelled { return }
            }
            proxy.scrollTo(reveal.group, anchor: .top)
        }
        guard !reduceMotion else { return }
        withAnimation(.easeOut(duration: 0.15)) { flashed = reveal.group.group }
        try? await Task.sleep(nanoseconds: 1_400_000_000)
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.6)) { flashed = nil }
    }

    private func disabledModule(_ module: HubModule) -> some View {
        SettingsSection {
            HStack(spacing: 14) {
                SettingsAppIconBadge(symbol: module.symbol, color: settingsModuleColor(module), size: 36, enabled: false)
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.text("\(module.title(english: false))已关闭", "\(module.title(english: true)) is turned off"))
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(state.text("开启模块以调整设置并使用对应工具。已保存的配置与数据会完整保留。", "Turn on the module to adjust its settings and use its tools. Saved settings and data are kept."))
                        .font(SettingsStyle.detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(state.text("启用模块", "Turn On")) { state.setEnabled(module, true) }
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, SettingsStyle.rowHorizontal)
            .padding(.vertical, 14)
        }
    }

    @ViewBuilder private func modulePage(_ module: HubModule, _ page: String) -> some View {
        switch module {
        case .dock: DockSettingsView(coordinator: coordinator, state: state, page: page)
        case .launcher: LauncherSettingsView(coordinator: coordinator, state: state, page: page)
        case .switcher: SwitcherSettingsView(coordinator: coordinator, state: state, page: page)
        case .layout: LayoutSettingsView(coordinator: coordinator, state: state, page: page)
        case .capture: CaptureSettingsView(coordinator: coordinator, state: state, page: page)
        case .recorder: RecorderSettingsView(coordinator: coordinator, state: state, page: page)
        case .files: FilesSettingsView(coordinator: coordinator, state: state, page: page)
        case .mouse: MouseSettingsView(coordinator: coordinator, state: state, page: page)
        case .shelf: ShelfSettingsView(coordinator: coordinator, state: state, page: page)
        }
    }
}

/// Centered, balanced column just like macOS System Settings: comfortable reading width on
/// large windows while adapting gracefully down to the 620 pt minimum window size.
private struct PageInsets: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: SettingsStyle.contentMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, SettingsStyle.pageHorizontal)
    }
}

extension DashboardView {
    /// Screenshot tour only: render a disabled module's page so every page can be checked.
    /// Never set during normal use.
    @MainActor static var tourShowsDisabledPages = false
}

// MARK: - Overview

private struct SettingsOverview: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    @ObservedObject private var permissions = PermissionCenter.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var recoveringPreferences = false
    @State private var recoveryError: String?

    private var corruptedPreferencesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.red)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(state.text("配置文件无法读取，已开启只读保护", "Preferences unreadable — read-only protection active"))
                        .font(.system(size: 14, weight: .semibold))
                    Text(state.text(
                        "原 preferences.json 已完整保留且不会被静默覆盖；为防止误改系统设置，当前未启用任何业务模块。",
                        "Your original preferences.json is preserved untouched and will not be overwritten. Business modules are paused until recovered."
                    ))
                    .font(SettingsStyle.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    if let reason = state.preferencesLoadFailureReason {
                        Text(reason)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if let recoveryError {
                        Text(recoveryError)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(state.text("在访达中查看原文件", "Reveal in Finder")) {
                    state.revealPreferencesInFinder()
                }
                .controlSize(.small)
                .disabled(recoveringPreferences)

                Button {
                    recoveringPreferences = true
                    recoveryError = nil
                    Task { @MainActor in
                        do {
                            _ = try await coordinator.recoverCorruptedPreferences()
                        } catch {
                            recoveryError = error.localizedDescription
                        }
                        recoveringPreferences = false
                    }
                } label: {
                    if recoveringPreferences {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(state.text("备份原文件并恢复默认", "Back Up & Restore Defaults"))
                    }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(recoveringPreferences)
            }
        }
        .padding(16)
        .background(Color.red.opacity(colorScheme == .dark ? 0.16 : 0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.red.opacity(0.35), lineWidth: 0.9)
        )
    }

    private func welcome(compact: Bool) -> some View {
        let active = HubModule.allCases.filter(state.enabled).count
        let total = HubModule.allCases.count
        let count = "\(active) / \(total)"
        let status = state.text("\(count) 模块运行中", "\(count) active")
        let check = state.text("检查权限", "Permissions")
        let missingPermissions = OnboardingPermissionPlanner.missingRequiredPermissions(
            for: state.preferences,
            granted: { permissions.isGranted($0) }
        )
        return HStack(spacing: compact ? 8 : 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Wisp")
                        .font(.system(size: 18, weight: .bold))
                    Text(compact ? count : status)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SettingsStyle.brand)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(SettingsStyle.brand.opacity(0.14), in: Capsule())
                        .accessibilityLabel(status)
                }
                Text(state.text("macOS 桌面工具", "Desktop tools for Mac"))
                    .font(SettingsStyle.detail)
                    .foregroundStyle(.secondary)
            }
            .fixedSize()
            Spacer(minLength: 0)
            if !missingPermissions.isEmpty {
                Button {
                    coordinator.showPermissions()
                } label: {
                    if compact {
                        Image(systemName: "exclamationmark.shield")
                    } else {
                        Label(check, systemImage: "exclamationmark.shield")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel(check)
                .help(check)
            }
        }
    }

    var body: some View {
        SettingsForm {
            if state.preferencesLoadFailed {
                corruptedPreferencesCard
            }
            ViewThatFits(in: .horizontal) {
                welcome(compact: false)
                welcome(compact: true)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .modifier(SettingsCardSurface(cornerRadius: 16))

            // Quick Actions Liquid Glass Deck
            VStack(alignment: .leading, spacing: 8) {
                Text(state.text("快速启动", "Quick Actions"))
                    .font(SettingsStyle.sectionTitle)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 10)], spacing: 10) {
                    quickActionTile(
                        title: state.text("打开启动台", "Launchpad"),
                        symbol: "square.grid.3x3.fill",
                        color: .purple,
                        shortcut: state.shortcut(.launcher),
                        enabled: state.enabled(.launcher)
                    ) { coordinator.showLauncher() }

                    quickActionTile(
                        title: state.text("切换窗口", "Switch Windows"),
                        symbol: "rectangle.on.rectangle",
                        color: .indigo,
                        shortcut: state.shortcut(.switcher),
                        enabled: state.enabled(.switcher)
                    ) { coordinator.showSwitcher() }

                    quickActionTile(
                        title: state.text("区域截图", "Capture Area"),
                        symbol: "camera.viewfinder",
                        color: .red,
                        shortcut: state.shortcut(.captureArea),
                        enabled: state.enabled(.capture)
                    ) { coordinator.capture.capture(.area) }

                    quickActionTile(
                        title: state.text("打开暂存架", "Toggle Shelf"),
                        symbol: "tray.full.fill",
                        color: .cyan,
                        shortcut: state.shortcut(.toggleShelf),
                        enabled: state.enabled(.shelf)
                    ) { coordinator.shelfPanel.toggle() }
                }
            }

            // All Modules
            SettingsSection(
                state.text("全部模块", "All Modules"),
                footer: state.text("关闭模块会立即释放其全局快捷键和后台监听；已有配置与数据会保留。", "Turning a module off immediately releases its shortcuts and background monitors; saved settings and data are retained.")
            ) {
                ForEach(HubModule.allCases) { module in
                    HStack(spacing: 12) {
                        Button { coordinator.showMain(module: module) } label: {
                            HStack(spacing: 12) {
                                SettingsAppIconBadge(symbol: module.symbol, color: settingsModuleColor(module), size: 30, enabled: state.enabled(module))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(module.title(english: state.english))
                                        .font(.system(size: 13.5, weight: .medium))
                                    Text(moduleDescription(module, state: state))
                                        .font(SettingsStyle.detail)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(state.text("打开此模块的设置", "Open this module's settings"))
                        Divider().frame(height: 20)
                        Toggle(module.title(english: state.english), isOn: state.moduleBinding(module))
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }
                    .settingsRowPadding()
                }
            }

            // Software Update Card (integrated into Overview to avoid sidebar bloat)
            SoftwareUpdateSettingsCard(
                service: coordinator.updater,
                state: state,
                openUpdateWindow: { coordinator.showUpdateWindow(activate: true) }
            )

            // Setup Assistant Re-run Entry
            SettingsSection(
                state.text("配置引导", "Setup Assistant")
            ) {
                HStack(spacing: 12) {
                    SettingsAppIconBadge(symbol: "wand.and.stars", color: .indigo, size: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.text("重新运行配置引导", "Run Setup Assistant"))
                            .font(.system(size: 13.5, weight: .medium))
                        Text(state.text("重新选择需要开启的功能，并按所选模块核对所需系统权限。", "Choose which modules to enable and review only the permissions they require."))
                            .font(SettingsStyle.detail)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 10)
                    Button(state.text("开始引导", "Open Setup")) {
                        coordinator.startRerunOnboarding()
                    }
                    .controlSize(.small)
                }
                .settingsRowPadding()
            }
        }
    }

    private func quickActionTile(title: String, symbol: String, color: Color, shortcut: KeyCombo, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    SettingsAppIconBadge(symbol: symbol, color: color, size: 30, enabled: enabled)
                    Spacer(minLength: 4)
                    if shortcut.isBound {
                        KeycapLabel(text: shortcut.display, bound: true)
                    }
                }
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(enabled ? Color.primary : Color.secondary)
                    .lineLimit(1)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(SettingsCardSurface(cornerRadius: 13))
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.55)
    }
}

@MainActor func moduleDescription(_ module: HubModule, state: HubState) -> String {
    switch module {
    case .dock: return state.text("常用应用与运行窗口的桌面入口。", "Pinned apps and running windows at your screen edge.")
    case .launcher: return state.text("经典全屏启动台，配合液态玻璃。", "Classic full-screen Launchpad with Liquid Glass.")
    case .switcher: return state.text("搜索并切换到具体窗口。", "Find and focus an individual window.")
    case .layout: return state.text("分屏、跨屏移动与恢复位置。", "Tile, move between displays and restore positions.")
    case .capture: return state.text("截图、标注、长截图、识字与翻译。", "Capture, annotate, scroll, recognize text and translate.")
    case .recorder: return state.text("录制区域、窗口或整屏，支持声音、暂停与裁剪。", "Record an area, window or display with audio, pause and trimming.")
    case .files: return state.text("Finder 右键解压、新建文件与文件操作。", "Finder context-menu extraction, new files and file actions.")
    case .mouse: return state.text("独立鼠标方向与平滑滚动。", "Independent mouse direction and smooth scrolling.")
    case .shelf: return state.text("临时存放文件，稍后再拖出去。", "Park files for a moment and drag them out later.")
    }
}

/// Legacy helper kept for source compatibility with any caller outside `DashboardView`.
@MainActor @ViewBuilder
func shortcutRow(_ actions: [ShortcutAction], state: HubState, coordinator: HubCoordinator) -> some View {
    HStack(spacing: 8) {
        Text(state.text("快捷键", "Shortcut")).font(.system(size: 12)).foregroundStyle(.secondary)
        ForEach(actions) { action in shortcutBadge(action, state: state) }
        Spacer(minLength: 8)
        Button(state.text("修改…", "Change…")) { coordinator.showShortcuts() }
            .buttonStyle(.link)
            .font(.system(size: 12))
    }
    .settingsRowPadding()
}

@MainActor
func shortcutBadge(_ action: ShortcutAction, state: HubState) -> some View {
    let combo = state.shortcut(action)
    return KeycapLabel(text: combo.isBound ? combo.display : state.text("未设置", "Not set"), bound: combo.isBound)
}
