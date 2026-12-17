import SwiftUI
import UniformTypeIdentifiers
import HubCore

/// The launcher benchmark runs once per process, however many times the view appears.
private var launcherBenchRan = false

/// Diagnostic switches for first-frame ablation, read once from `DESKTOPHUB_ABLATE`.
/// They exist so "what makes the first launch frame expensive" can be answered by
/// measurement rather than by guessing. Empty by default.
private let ablation = Set((BenchConfig.value("DESKTOPHUB_ABLATE") ?? "")
    .split(separator: ",").map(String.init))

struct LauncherView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    weak var hostWindow: NSWindow?
    var dismiss: () -> Void
    @State private var query = ""
    @State private var page = 0
    @State private var folderID: String?
    @State private var folderName = ""
    @State private var keyMonitor: Any?
    @State private var selectedIndex = 0
    @State private var keyboardNavigation = false
    @State private var selectedIDs = Set<String>()
    @State private var dragIDs = Set<String>()
    @State private var dragPreview: [LauncherItem]?
    @State private var dragEndTask: Task<Void, Never>?
    @State private var dragPageTask: Task<Void, Never>?
    @State private var edgeDirection: Int?
    @State private var hoverID: String?
    @State private var hoverSince = Date.distantPast
    @State private var groupingTarget: String?
    @State private var homePageBeforeFolder = 0
    @State private var pageBeforeSearch = 0
    @State private var marquee: CGRect?
    @State private var selectionBeforeMarquee = Set<String>()
    @State private var undoLayouts: [[LauncherItem]] = []
    @State private var snapshotCache = LauncherSnapshotCache()
    @State private var pendingTrash: InstalledApp?
    @State private var infoApp: InstalledApp?
    @State private var showingReorganize = false
    @FocusState private var searchFocused: Bool
    @FocusState private var folderTitleFocused: Bool
    private var options: LauncherOptions { state.preferences.launcher }
    private var columns: Int { max(4, min(12, options.columns)) }
    private var rows: Int { max(3, min(8, options.rows)) }
    private var isFolderBrowsing: Bool { folderID != nil && query.isEmpty }
    private var pageSize: Int { isFolderBrowsing ? options.folderPageSize : options.pageSize }
    private var appIndex: [String: InstalledApp] { state.appIndex }
    private var appDetails: [String: LauncherAppDetails] {
        Dictionary(state.launcherApps.map { ($0.id, LauncherAppDetails(name: $0.name, added: $0.addedAt, lastUsed: state.appUsage[$0.id], category: $0.category ?? "")) }, uniquingKeysWith: { a, _ in a })
    }
    private func visible(_ items: [LauncherItem]) -> [LauncherItem] {
        let hidden = Set(state.preferences.hiddenApps)
        return items.compactMap { item in
            if let app = item.appID { return hidden.contains(app) ? nil : item }
            guard let children = item.children else { return item }
            var folder = item; folder.children = children.filter { !hidden.contains($0.appID ?? "") }
            return !children.isEmpty && folder.children?.isEmpty == true ? nil : folder
        }
    }
    private var matching: [LauncherItem] {
        let key = LauncherSnapshotCache.Key(items: dragPreview ?? state.launcherItems, revision: state.appRevision, hidden: state.preferences.hiddenApps, query: query, folder: folderID, options: options, recents: state.preferences.launcherRecents, usage: state.appUsage)
        return snapshotCache.resolve(key, build: makeMatching)
    }
    private func makeMatching() -> [LauncherItem] {
        let start = PerfLog.enabled ? CFAbsoluteTimeGetCurrent() : 0
        defer { if PerfLog.enabled { PerfLog.since(start, "launcher.matching", "items=\(state.launcherItems.count) apps=\(state.launcherApps.count) query=\(query.isEmpty ? "-" : query)") } }
        if !query.isEmpty {
            let hidden = Set(state.preferences.hiddenApps)
            let aliases = Dictionary((state.launcherItems + state.launcherItems.flatMap { $0.children ?? [] }).compactMap { item in item.appID.map { ($0, item) } }, uniquingKeysWith: { a, _ in a })
            let results = state.launcherApps.filter { (options.searchHidden || !hidden.contains($0.id)) && ($0.matches(query) || aliases[$0.id]?.title?.localizedCaseInsensitiveContains(query) == true) }.map { aliases[$0.id] ?? LauncherItem(appID: $0.id) }
            return state.preferences.launcherRecents ? Recency.ordered(results, id: { $0.appID ?? "" }, lastUsed: state.appUsage) : results
        }
        if let folderID {
            let items = visible((dragPreview ?? state.launcherItems).first { $0.id == folderID }?.children ?? [])
            return options.sortFolderContents ? LauncherLayout.sorted(items, options: options, apps: appDetails) : items
        }
        return LauncherLayout.sorted(visible(dragPreview ?? state.launcherItems), options: options, apps: appDetails)
    }
    private var pageCount: Int { max(1, (matching.count + pageSize - 1) / pageSize) }
    private var visibleItems: [LauncherItem] { options.scrolling ? matching : Array(matching.dropFirst(min(page, pageCount - 1) * pageSize).prefix(pageSize)) }
    private var draggable: Bool { query.isEmpty && options.sort == .custom }

    var body: some View {
        GeometryReader { geometry in
            let gridWidth = min(geometry.size.width - 64, geometry.size.width * 0.88)
            let gridHeight = max(180, options.windowed ? geometry.size.height - 160 : geometry.size.height * 0.76)
            let iconSize = max(8, min(options.iconSize, gridWidth / Double(columns) - 24, options.scrolling ? options.iconSize : gridHeight / Double(rows) - (options.hideNames ? 16 : 36)))
            ZStack {
                if ablation.contains("backdrop") { Color.black.ignoresSafeArea() }
                else { LauncherBackdrop(mode: options.background).ignoresSafeArea() }
                Color.black.opacity(0.12).contentShape(Rectangle())
                    .onTapGesture { backgroundClick() }.gesture(backgroundDrag)
                    .onDrop(of: LauncherDrag.types, isTargeted: nil) { drop($0, onto: nil) }
                    .contextMenu { mainMenu }
                if isFolderBrowsing {
                    grid(Array(visible(state.launcherItems).dropFirst(homePageBeforeFolder * options.pageSize).prefix(options.pageSize)), width: gridWidth, height: gridHeight, iconSize: iconSize, rowCount: rows)
                        .opacity(0.14).allowsHitTesting(false).accessibilityHidden(true)
                }
                VStack(spacing: 0) {
                    searchBar.padding(.top, max(20, geometry.size.height * (options.windowed ? 0.035 : 0.043)))
                    Spacer(minLength: 12)
                    if isFolderBrowsing {
                        folderSurface(width: gridWidth, height: gridHeight, iconSize: iconSize)
                    } else {
                        browser(width: gridWidth, height: gridHeight, iconSize: iconSize, rowCount: rows)
                        if matching.filter({ !$0.isEmptySlot }).isEmpty { Text(state.text("没有结果", "No results")).foregroundStyle(.white.opacity(0.8)) }
                    }
                    Spacer(minLength: 8)
                    if !isFolderBrowsing {
                        if !options.scrolling { dots }
                        footer.frame(height: 30).padding(.bottom, options.windowed ? 12 : max(24, geometry.size.height * 0.043))
                    }
                }
                if draggable && !options.scrolling { HStack { pageEdge(-1); Spacer(); pageEdge(1) } }
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: query) { old, new in
            if old.isEmpty && !new.isEmpty { pageBeforeSearch = page; page = 0 }
            else if !old.isEmpty && new.isEmpty { page = min(pageBeforeSearch, pageCount - 1) }
            else { page = 0 }
            clearSelection(); selectedIndex = 0
        }
        .onChange(of: page) { _, _ in if !keyboardNavigation { selectedIndex = 0 } }
        .onChange(of: matching.count) { _, _ in page = min(page, pageCount - 1) }
        .onChange(of: pageCount) { _, count in page = min(page, count - 1) }
        .onAppear {
            searchFocused = true; installMonitors()
            if PerfLog.enabled { PerfLog.mark("launcher.appear", "page=\(page) pages=\(pageCount) items=\(matching.count)") }
            runBenchIfRequested()
        }
        .onReceive(NotificationCenter.default.publisher(for: .init("dev.local.DesktopHub.launcher.reveal"))) { note in
            guard note.object as? NSWindow === hostWindow else { return }
            query = ""; if folderID != nil { closeFolder() }; resetDrag(); clearSelection(); searchFocused = true
            if note.userInfo?["returnHome"] as? Bool == true { page = 0 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .init("dev.local.DesktopHub.launcher.hide"))) { note in
            guard note.object as? NSWindow === hostWindow else { return }; saveFolderName(); resetDrag(); clearSelection()
        }
        .onChange(of: folderTitleFocused) { _, focused in if !focused { saveFolderName() } }
        .onChange(of: state.launcherItems) { _, items in
            if let folderID, !items.contains(where: { $0.id == folderID }) { closeFolder() }
            let valid = Set(items.map(\.id) + items.flatMap { ($0.children ?? []).map(\.id) })
            selectedIDs.formIntersection(valid)
        }
        .onDisappear { resetDrag(); if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil } }
        .sheet(item: $infoApp) { app in LauncherAppInfo(app: app, english: state.english) }
        .sheet(isPresented: $showingReorganize) { LauncherReorganizeSheet(state: state, currentPage: isFolderBrowsing ? homePageBeforeFolder : page) }
        .confirmationDialog(state.text("将此应用移到废纸篓？", "Move this app to the Trash?"), isPresented: Binding(get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }), titleVisibility: .visible) {
            Button(state.text("移到废纸篓", "Move to Trash"), role: .destructive) { if let app = pendingTrash { trash(app) }; pendingTrash = nil }
            Button(state.text("取消", "Cancel"), role: .cancel) { pendingTrash = nil }
        } message: { Text(pendingTrash?.url.path ?? "") }
    }

    private var searchBar: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.8))
            TextField(state.text("搜索应用", "Search applications"), text: $query).textFieldStyle(.plain).font(.system(size: 14))
                .focused($searchFocused).onSubmit { launchFirst() }
            if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).accessibilityLabel(state.text("清除搜索", "Clear search")) }
            Menu { mainMenu } label: { Image(systemName: "ellipsis.circle").font(.system(size: 17)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(state.text("启动台菜单", "Launchpad menu"))
        }.padding(.horizontal, 14).frame(width: 280, height: 38)
            .modifier(SearchBarChrome(plain: ablation.contains("glass")))
            .opacity(isFolderBrowsing ? 0 : 1).allowsHitTesting(!isFolderBrowsing)
    }
    private var footer: some View {
        HStack(spacing: 14) {
            if !selectedIDs.isEmpty {
                Text(state.text("已选中 \(selectedIDs.count) 个项目", "\(selectedIDs.count) selected")).font(.caption)
                Button(state.text("合并到新文件夹", "Group in new folder")) { makeFolder() }
                Button(state.text("隐藏", "Hide")) { hide(selectedIDs) }
                Button(state.text("完成", "Done")) { clearSelection() }
            } else if let notice = state.launcherDataNotice {
                Text(notice).font(.caption).lineLimit(1)
                Button { state.launcherDataNotice = nil } label: { Image(systemName: "xmark.circle.fill") }
            }
        }.buttonStyle(.plain).foregroundStyle(.white.opacity(0.9))
    }
    private var dots: some View {
        HStack(spacing: 10) {
            ForEach(0..<pageCount, id: \.self) { index in
                Button { changePage(index) } label: { Circle().fill(index == page ? .white : .white.opacity(0.35)).frame(width: 7, height: 7).padding(4) }
                    .buttonStyle(.plain).accessibilityLabel(state.text("第 \(index + 1) 页", "Page \(index + 1)"))
                    .accessibilityValue(index == page ? state.text("当前页", "Current page") : "")
                    .onDrop(of: LauncherDrag.types, isTargeted: nil) { providers in LauncherDrag.ids(from: providers) { moveToPage(Set($0), index: index) } }
            }
        }.frame(height: 20)
    }
    private func folderSurface(width: CGFloat, height: CGFloat, iconSize: CGFloat) -> some View {
        VStack(spacing: 16) {
            HStack {
                Button { closeFolder() } label: { Image(systemName: "chevron.left").font(.title3) }.buttonStyle(.plain).accessibilityLabel(state.text("返回", "Back"))
                TextField(state.text("文件夹", "Folder"), text: $folderName).textFieldStyle(.plain).font(.system(size: 26)).multilineTextAlignment(.center).foregroundStyle(.white)
                    .focused($folderTitleFocused).onSubmit { saveFolderName(); folderTitleFocused = false }.frame(maxWidth: 360)
                Image(systemName: "chevron.left").opacity(0)
            }.frame(maxWidth: 440)
            browser(width: width * 0.92, height: min(height * 0.67, 430), iconSize: min(iconSize, max(8, min(height * 0.67, 430) / 3 - (options.hideNames ? 16 : 36))), rowCount: 3)
                .padding(24).glassEffect(.regular, in: .rect(cornerRadius: 28))
                .onDrop(of: LauncherDrag.types, isTargeted: nil) { drop($0, onto: folderID, group: true) }
            if !options.scrolling { dots }
            footer
        }
    }
    @ViewBuilder private func browser(width: CGFloat, height: CGFloat, iconSize: CGFloat, rowCount: Int) -> some View {
        if options.scrolling {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    let count = max(1, Int(ceil(Double(matching.count) / Double(columns))))
                    grid(matching, width: width, height: CGFloat(count) * max(90, iconSize + (options.hideNames ? 24 : 58)), iconSize: iconSize, rowCount: count)
                }.frame(width: width, height: height).scrollIndicators(.hidden)
                    .onChange(of: selectedIndex) { _, index in if keyboardNavigation, matching.indices.contains(index) { proxy.scrollTo(matching[index].id, anchor: .center) } }
            }
        } else {
            let structure = LauncherGridStructure(items: matching, appRevision: state.appRevision, width: width, height: height, options: options)
            let appearance = LauncherGridAppearance(focus: keyboardNavigation && visibleItems.indices.contains(selectedIndex) ? visibleItems[selectedIndex].id : nil, selected: selectedIDs, grouping: groupingTarget)
            ClassicPager(page: page, count: pageCount, revision: structure, highlight: appearance, onSelection: { page = $0; selectedIndex = 0; keyboardNavigation = false }) { index in
                grid(Array(matching.dropFirst(index * pageSize).prefix(pageSize)), width: width, height: height, iconSize: iconSize, rowCount: rowCount)
            }.frame(width: width, height: height).id(isFolderBrowsing ? folderID : nil).transaction { $0.animation = nil }
        }
    }
    private func grid(_ items: [LauncherItem], width: CGFloat, height: CGFloat, iconSize: CGFloat, rowCount: Int) -> some View {
        let cellWidth = width / Double(columns), cellHeight = height / Double(max(1, rowCount))
        let content = LazyVGrid(columns: Array(repeating: GridItem(.fixed(cellWidth), spacing: 0), count: columns), spacing: 0) {
            ForEach(items) { item in
                tile(item, iconSize: iconSize, cellWidth: cellWidth).frame(width: cellWidth, height: cellHeight)
            }
        }.frame(width: width, height: height, alignment: .top)
            .animation(.spring(response: 0.20, dampingFraction: 0.88), value: items.map(\.id))
            .background(Color.clear.contentShape(Rectangle()).gesture(selectionDrag(items: items, width: width, cellHeight: cellHeight)))
            .overlay(alignment: .topLeading) {
                if let marquee {
                    Rectangle().fill(.blue.opacity(0.14)).overlay(Rectangle().stroke(.white.opacity(0.65), lineWidth: 1))
                        .frame(width: marquee.width, height: marquee.height).offset(x: marquee.minX, y: marquee.minY).allowsHitTesting(false)
                }
            }
        return Group { if ablation.contains("tiles") { Color.clear } else { content } }
    }
    @ViewBuilder private func tile(_ item: LauncherItem, iconSize: CGFloat, cellWidth: CGFloat) -> some View {
        if ablation.contains("plain") {
            icon(item, iconSize: iconSize).frame(width: cellWidth)
        } else if item.isEmptySlot {
            Color.clear.contentShape(Rectangle()).onDrop(of: LauncherDrag.types, isTargeted: nil) { drop($0, onto: item.id, group: false) }.accessibilityHidden(true)
        } else {
            let highlighted = selectedIDs.contains(item.id) || groupingTarget == item.id || (keyboardNavigation && visibleItems.indices.contains(selectedIndex) && visibleItems[selectedIndex].id == item.id)
            VStack(spacing: 2) {
                icon(item, iconSize: iconSize)
                if !options.hideNames { Text(title(item)).font(.system(size: 14)).shadow(color: .black.opacity(0.6), radius: 2, y: 1).lineLimit(1).foregroundStyle(.white).frame(height: 18) }
            }
            .padding(8).frame(width: cellWidth)
            .background(highlighted ? Color.white.opacity(0.16) : .clear, in: .rect(cornerRadius: 16))
            .overlay(alignment: .topTrailing) { if selectedIDs.contains(item.id) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, Color.accentColor).offset(x: -12, y: 4) } }
            .contentShape(Rectangle()).onTapGesture { clicked(item) }
            .opacity(dragIDs.contains(item.id) ? 0.35 : 1)
            .onDrag {
                guard draggable else { return NSItemProvider() }
                let selected = selectedIDs.contains(item.id) ? selectedIDs : [item.id]
                dragIDs = selected; searchFocused = false
                watchDragEnd()
                let ids = matching.filter { selected.contains($0.id) }.map(\.id)
                return LauncherDrag.provider(for: ids)
            } preview: {
                icon(item, iconSize: 64)
                    .overlay(alignment: .bottomTrailing) {
                        if selectedIDs.contains(item.id), selectedIDs.count > 1 {
                            Text("\(selectedIDs.count)").font(.system(size: 13, weight: .bold)).monospacedDigit().foregroundStyle(.white)
                                .padding(6).background(.blue, in: .capsule).offset(x: 6, y: 6)
                        }
                    }.padding(8)
            }
            .onDrop(of: LauncherDrag.types, delegate: LauncherItemDrop(target: item.id, enabled: draggable, cellWidth: cellWidth, iconSize: iconSize, hoverID: $hoverID, hoverSince: $hoverSince, groupingTarget: $groupingTarget, preview: { after in
                guard !dragIDs.isEmpty else { return }
                let preview = LauncherLayout.move(dragIDs, before: item.id, after: after, items: state.launcherItems)
                if dragPreview != preview { dragPreview = preview }
            }) { drop($0, onto: item.id, group: $1, after: $2) })
            .contextMenu { itemMenu(item) }
            .accessibilityElement(children: .ignore).accessibilityLabel(title(item)).accessibilityAddTraits(.isButton)
            .accessibilityValue(selectedIDs.contains(item.id) ? state.text("已选择", "Selected") : "")
            .accessibilityAction { clicked(item) }
            .accessibilityAction(named: Text(state.text("选择或取消选择", "Toggle selection"))) { toggleSelection(item.id) }
        }
    }
    @ViewBuilder private func icon(_ item: LauncherItem, iconSize: CGFloat) -> some View {
        if let children = item.children {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3), spacing: 3) {
                ForEach(children.prefix(9)) { child in
                    if let app = child.appID.flatMap({ appIndex[$0] }) { AsyncFileImage(url: app.url).frame(height: max(8, (iconSize - 26) / 3)) }
                }
            }.padding(10).frame(width: iconSize, height: iconSize).glassEffect(.regular, in: .rect(cornerRadius: iconSize * 0.22))
        } else if let app = item.appID.flatMap({ appIndex[$0] }) { AsyncFileImage(url: app.url).frame(width: iconSize, height: iconSize) }
    }
    @ViewBuilder private var mainMenu: some View {
        Button(state.text("偏好设置…", "Preferences…")) { dismiss(); coordinator.showMain(module: .launcher) }
        Menu(state.text("排序方式", "Sort by")) {
            ForEach(LauncherSort.allCases, id: \.self) { sort in
                Button { state.update { $0.launcher.sort = sort } } label: {
                    if options.sort == sort { Label(sort.title(english: state.english), systemImage: "checkmark") }
                    else { Text(sort.title(english: state.english)) }
                }
            }
            Divider(); Toggle(state.text("降序", "Descending"), isOn: state.binding(\.launcher.descending))
        }
        Divider()
        Button(state.text("整理布局…", "Reorganize layout…")) { showingReorganize = true }
        Button(state.text("创建新文件夹", "Create new folder")) { makeFolder() }.disabled(!draggable)
        Button(state.text("全选", "Select all")) { selectedIDs = Set((options.scrolling ? matching : visibleItems).filter { !$0.isEmptySlot }.map(\.id)); searchFocused = false }
        Button(state.text("撤销整理", "Undo arrangement")) { undo() }.disabled(undoLayouts.isEmpty)
        Button(state.text("隐藏的应用…", "Hidden apps…")) { dismiss(); coordinator.showMain(module: .launcher) }
        Divider()
        Button(state.text("导入 LaunchOS 排列", "Import LaunchOS layout")) { LauncherLibraryActions.importLaunchOS(state) }
        Button(state.text("导入系统启动台数据", "Import system Launchpad data")) { LauncherLibraryActions.importSystem(state) }
        Button(state.text("导入备份…", "Import backup…")) { LauncherLibraryActions.importBackup(state, parent: hostWindow) }
        Button(state.text("导出备份…", "Export backup…")) { LauncherLibraryActions.export(state, parent: hostWindow) }
    }
    @ViewBuilder private func itemMenu(_ item: LauncherItem) -> some View {
        let ids = selectedIDs.contains(item.id) ? selectedIDs : [item.id]
        Button(state.text("打开", "Open")) { activate(item) }
        Button(state.text("重命名…", "Rename…")) { rename(item) }
        if let app = item.appID.flatMap({ appIndex[$0] }) {
            Button(state.preferences.pinnedApps.contains(app.id) ? state.text("取消固定", "Unpin") : state.text("固定到应用栏", "Pin to app bar")) { state.pin(app) }
            Button(state.text("在访达中显示", "Show in Finder")) { dismiss(); NSWorkspace.shared.activateFileViewerSelecting([app.url]) }
            Button(state.text("显示简介", "Get info")) { infoApp = app }
        }
        Divider()
        Menu(state.text("移动到", "Move to")) {
            ForEach(0..<max(1, pageCount), id: \.self) { index in Button(state.text("第 \(index + 1) 页", "Page \(index + 1)")) { moveToPage(ids, index: index) } }
            Button(state.text("新页面", "New page")) { moveToPage(ids, index: pageCount) }
            if isFolderBrowsing { Button(state.text("移出文件夹", "Move out of folder")) { persist(LauncherLayout.move(ids, before: nil, endIndex: homePageBeforeFolder * options.pageSize, items: state.launcherItems)) } }
        }.disabled(!draggable)
        Menu(state.text("合并到文件夹", "Merge into folder")) {
            Button(state.text("新文件夹", "New folder")) { selectedIDs = ids; makeFolder() }
            ForEach(state.launcherItems.filter { $0.isFolder && !ids.contains($0.id) }) { folder in
                Button(title(folder)) { persist(LauncherLayout.group(ids, into: folder.id, name: title(folder), items: state.launcherItems)); clearSelection() }
            }
        }.disabled(!draggable)
        if item.isFolder { Button(state.text("取消分组", "Ungroup")) { persist(LauncherLayout.ungroup(ids, items: state.launcherItems)) }.disabled(!draggable) }
        Button(state.text("隐藏", "Hide")) { hide(ids) }
        if let app = item.appID.flatMap({ appIndex[$0] }), !app.url.path.hasPrefix("/System/") {
            Divider(); Button(state.text("移到废纸篓…", "Move to Trash…"), role: .destructive) { pendingTrash = app }
        }
    }
    private var backgroundDrag: some Gesture {
        DragGesture(minimumDistance: 8).onChanged { value in
            guard !NSEvent.modifierFlags.contains(.command), !options.scrolling else { return }
            (hostWindow as? KeyPanel)?.dragLauncherBackground(translation: value.translation, ended: false)
        }.onEnded { value in
            guard !NSEvent.modifierFlags.contains(.command), !options.scrolling else { return }
            (hostWindow as? KeyPanel)?.dragLauncherBackground(translation: value.translation, ended: true)
        }
    }
    private func selectionDrag(items: [LauncherItem], width: CGFloat, cellHeight: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 6).onChanged { value in
            guard NSEvent.modifierFlags.contains(.command) || marquee != nil else {
                if !options.scrolling { (hostWindow as? KeyPanel)?.dragLauncherBackground(translation: value.translation, ended: false) }; return
            }
            if marquee == nil { selectionBeforeMarquee = selectedIDs; searchFocused = false }
            let rect = CGRect(x: min(value.startLocation.x, value.location.x), y: min(value.startLocation.y, value.location.y), width: abs(value.translation.width), height: abs(value.translation.height))
            marquee = rect
            let cellWidth = width / Double(columns)
            let hits = items.enumerated().filter { index, item in
                !item.isEmptySlot && rect.intersects(CGRect(x: CGFloat(index % columns) * cellWidth + 8, y: CGFloat(index / columns) * cellHeight + 8, width: cellWidth - 16, height: cellHeight - 16))
            }.map { $0.element.id }
            selectedIDs = selectionBeforeMarquee.union(hits)
        }.onEnded { value in
            if marquee != nil { marquee = nil; selectionBeforeMarquee = [] }
            else if !options.scrolling { (hostWindow as? KeyPanel)?.dragLauncherBackground(translation: value.translation, ended: true) }
        }
    }
    private func pageEdge(_ direction: Int) -> some View {
        Color.clear.frame(width: 28).contentShape(Rectangle()).onDrop(of: LauncherDrag.types, isTargeted: Binding(get: { edgeDirection == direction }, set: { hovering in
            if hovering {
                guard edgeDirection != direction else { return }
                dragPageTask?.cancel(); edgeDirection = direction
                dragPageTask = Task { @MainActor in
                    while !Task.isCancelled && edgeDirection == direction {
                        do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                        guard edgeDirection == direction else { return }; changePage(page + direction)
                    }
                }
            } else if edgeDirection == direction { edgeDirection = nil; dragPageTask?.cancel() }
        })) { drop($0, onto: nil) }
    }
    private func clicked(_ item: LauncherItem) {
        if NSEvent.modifierFlags.contains(.command) { toggleSelection(item.id) }
        else if !selectedIDs.isEmpty { selectedIDs = [item.id]; searchFocused = false }
        else { activate(item) }
    }
    private func toggleSelection(_ id: String) {
        if !selectedIDs.insert(id).inserted { selectedIDs.remove(id) }; searchFocused = false
    }
    private func activate(_ item: LauncherItem) {
        if item.isFolder { openFolder(item) }
        else if let app = item.appID.flatMap({ appIndex[$0] }) { coordinator.openApp(app) }
    }
    private func backgroundClick() {
        if !selectedIDs.isEmpty { clearSelection() }
        else if folderID != nil { closeFolder() }
        else { dismiss() }
    }
    private func openFolder(_ item: LauncherItem) {
        homePageBeforeFolder = page; folderName = item.title ?? state.text("文件夹", "Folder"); folderID = item.id; page = 0; query = ""; clearSelection(); searchFocused = false
    }
    private func closeFolder() {
        saveFolderName(); folderID = nil; page = min(homePageBeforeFolder, pageCount - 1); clearSelection(); folderTitleFocused = false; searchFocused = true
    }
    private func saveFolderName() {
        guard let folderID, let index = state.launcherItems.firstIndex(where: { $0.id == folderID }) else { return }
        var items = state.launcherItems
        let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        items[index].title = name.isEmpty ? state.text("文件夹", "Folder") : name
        if items != state.launcherItems { state.saveLauncher(items) }
    }
    private func title(_ item: LauncherItem) -> String { item.title ?? item.appID.flatMap({ appIndex[$0] })?.name ?? "" }
    private func changePage(_ target: Int) { let next = max(0, min(pageCount - 1, target)); if next != page { page = next; keyboardNavigation = false } }
    private func clearSelection() { selectedIDs = []; keyboardNavigation = false; marquee = nil }
    private func resetDrag() { dragPageTask?.cancel(); dragPageTask = nil; dragEndTask?.cancel(); dragEndTask = nil; edgeDirection = nil; hoverID = nil; groupingTarget = nil; dragIDs = []; dragPreview = nil }
    private func watchDragEnd() {
        dragEndTask?.cancel()
        dragEndTask = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                if NSEvent.pressedMouseButtons == 0 { resetDrag(); return }
            }
        }
    }
    private func persist(_ items: [LauncherItem]) {
        guard items != state.launcherItems else { return }; undoLayouts.append(state.launcherItems)
        if undoLayouts.count > 12 { undoLayouts.removeFirst() }; state.saveLauncher(items)
    }
    private func undo() { if let items = undoLayouts.popLast() { state.saveLauncher(items); clearSelection() } }
    private func makeFolder() {
        guard draggable else { return }
        if !selectedIDs.isEmpty { persist(LauncherLayout.group(selectedIDs, into: nil, name: state.text("文件夹", "Folder"), items: state.launcherItems)); clearSelection() }
        else {
            let item = LauncherItem(folder: state.text("文件夹", "Folder"), children: [])
            persist(state.launcherItems + [item]); page = max(0, (matching.count - 1) / options.pageSize); openFolder(item); folderTitleFocused = true
        }
    }
    private func hide(_ ids: Set<String>) {
        let items = state.launcherItems + state.launcherItems.flatMap { $0.children ?? [] }
        let hidden = items.filter { ids.contains($0.id) }.flatMap { item in item.appID.map { [$0] } ?? (item.children ?? []).compactMap(\.appID) }
        state.update { $0.hiddenApps = Array(Set($0.hiddenApps).union(hidden)).sorted() }; clearSelection(); resetDrag()
    }
    private func moveToPage(_ ids: Set<String>, index: Int) {
        guard draggable else { return }
        var items = state.launcherItems
        while items.count < max(0, index) * options.pageSize + ids.count { items.append(.emptySlot()) }
        persist(LauncherLayout.move(ids, before: nil, endIndex: max(0, index) * options.pageSize, items: items)); resetDrag(); clearSelection()
        if isFolderBrowsing { closeFolder() }; page = min(index, pageCount - 1)
    }
    private func drop(_ providers: [NSItemProvider], onto target: String?, group: Bool = true, after: Bool = false) -> Bool {
        guard draggable else { return false }
        return LauncherDrag.ids(from: providers) { ids in
            let sources = Set(ids); resetDrag()
            if let target, group { persist(LauncherLayout.group(sources, into: target, name: state.text("文件夹", "Folder"), items: state.launcherItems)) }
            else { persist(LauncherLayout.move(sources, before: target, after: after, endIndex: ((isFolderBrowsing ? homePageBeforeFolder : page) + 1) * options.pageSize - 1, items: state.launcherItems)) }
            clearSelection()
        }
    }
    private func launchFirst() { if let item = matching.first(where: { !$0.isEmptySlot }) { activate(item) } }
    private func rename(_ item: LauncherItem) {
        let alert = NSAlert(); alert.messageText = state.text("名称", "Name")
        alert.addButton(withTitle: state.text("保存", "Save")); alert.addButton(withTitle: state.text("取消", "Cancel"))
        let field = NSTextField(string: title(item)); field.frame = NSRect(x: 0, y: 0, width: 260, height: 24); alert.accessoryView = field
        DispatchQueue.main.async { [weak parent = hostWindow] in
            guard let parent else { return }; alert.beginSheetModal(for: parent) { response in
                guard response == .alertFirstButtonReturn else { return }
                let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { return }
                var items = state.launcherItems
                if let i = items.firstIndex(where: { $0.id == item.id }) { items[i].title = value }
                else { for i in items.indices { if let j = items[i].children?.firstIndex(where: { $0.id == item.id }) { items[i].children?[j].title = value } } }
                persist(items)
            }
        }
    }
    private func trash(_ app: InstalledApp) {
        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) { try FileManager.default.trashItem(at: app.url, resultingItemURL: nil) }.value
                state.removeRegisteredApp(app.id)
                coordinator.catalog.refresh()
            } catch { state.report(error) }
        }
    }
    /// Drives the same view state the user drives, so a measurement covers the real
    /// body evaluation, page settle and search rebuild instead of a synthetic path.
    /// Off unless `DESKTOPHUB_LAUNCHER_BENCH` lists steps.
    private func runBenchIfRequested() {
        guard let raw = BenchConfig.value("DESKTOPHUB_LAUNCHER_BENCH"), !raw.isEmpty,
              !launcherBenchRan else { return }
        launcherBenchRan = true
        let steps = raw.split(separator: ",").map(String.init)
        Task { @MainActor in
            for step in steps {
                try? await Task.sleep(for: .milliseconds(700))
                switch step {
                case "search": query = "jsq"
                case "clear": query = ""
                case "next": changePage(page + 1)
                case "prev": changePage(page - 1)
                case "folder":
                    if let folder = state.launcherItems.first(where: { $0.isFolder }) { openFolder(folder) }
                case "closeFolder": closeFolder()
                case "hide": dismiss()
                case "show": coordinator.showLauncher()
                default: break
                }
                PerfLog.mark("launcher.bench.step", step)
            }
            PerfLog.mark("launcher.bench.end")
        }
    }
    private func installMonitors() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === hostWindow else { return event }
            if event.keyCode == 53 {
                resetDrag()
                if !query.isEmpty { query = "" } else if !selectedIDs.isEmpty { clearSelection() } else { backgroundClick() }; return nil
            }
            if folderTitleFocused { return event }
            if event.modifierFlags.contains(.command) {
                if event.keyCode == 0, !searchFocused { selectedIDs = Set((options.scrolling ? matching : visibleItems).filter { !$0.isEmptySlot }.map(\.id)); return nil }
                if event.keyCode == 6, !searchFocused { undo(); return nil }
                if event.keyCode == 43 { dismiss(); coordinator.showMain(module: .launcher); return nil }
                if event.keyCode == 123 || event.keyCode == 124 { changePage(page + (event.keyCode == 124 ? 1 : -1)); return nil }
            }
            if [123, 124, 125, 126].contains(event.keyCode), !searchFocused || event.keyCode == 125 || event.keyCode == 126 {
                let step = event.keyCode == 123 ? -1 : event.keyCode == 124 ? 1 : event.keyCode == 125 ? columns : -columns
                let offset = options.scrolling ? 0 : page * pageSize
                let target = LauncherKeyboardNavigation.next(current: keyboardNavigation ? offset + selectedIndex : nil, step: step, items: matching)
                if let target {
                    keyboardNavigation = true
                    if options.scrolling { selectedIndex = target }
                    else { page = target / pageSize; selectedIndex = target % pageSize }
                }
                searchFocused = false; hostWindow?.makeFirstResponder(nil); return nil
            }
            // Return launches unless a field editor owns the key: during Chinese input the
            // editor needs Return to commit the composition. The old test was `!searchFocused`,
            // and `searchFocused` can be true while the field never became first responder —
            // then Return did nothing and the launcher looked stuck until a second press.
            if event.keyCode == 36, !(hostWindow?.firstResponder is NSTextView) {
                if let item = matching.first(where: { selectedIDs.contains($0.id) }) { activate(item) }
                else if visibleItems.indices.contains(selectedIndex) { activate(visibleItems[selectedIndex]) }; return nil
            }
            if let text = event.characters, !text.isEmpty, !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.control), text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }), !searchFocused {
                query += text; searchFocused = true; return nil
            }
            return event
        }
    }
}

/// Diagnostic: the search capsule with and without native glass, so its share of the
/// first frame can be measured.
private struct SearchBarChrome: ViewModifier {
    let plain: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if plain { content.background(.thinMaterial, in: .capsule) }
        else { content.glassEffect(.regular, in: .capsule) }
    }
}

/// Memoize sorting/filtering across body reads and unrelated window/badge
/// publications. No file I/O or metadata queries run while a pointer moves.
@MainActor private final class LauncherSnapshotCache {
    struct Key: Equatable {
        let items: [LauncherItem]
        let revision: Int
        let hidden: [String]
        let query: String
        let folder: String?
        let options: LauncherOptions
        let recents: Bool
        let usage: [String: Date]
    }
    private var key: Key?
    private var items: [LauncherItem] = []
    func resolve(_ key: Key, build: () -> [LauncherItem]) -> [LauncherItem] {
        if self.key != key { items = build(); self.key = key }; return items
    }
}

/// What the paged grid is made of. A change here means a page has to be rebuilt.
private struct LauncherGridStructure: Equatable {
    let items: [LauncherItem]
    let appRevision: Int
    let width: CGFloat
    let height: CGFloat
    let options: LauncherOptions
}

/// What is merely highlighted. A change here repaints the visible page only, and never
/// interrupts a page animation — a marquee drag or a drop preview updates this on every
/// pointer move.
private struct LauncherGridAppearance: Hashable {
    let focus: String?
    let selected: Set<String>
    let grouping: String?
}
private struct LauncherItemDrop: DropDelegate {
    let target: String
    let enabled: Bool
    let cellWidth: CGFloat
    let iconSize: CGFloat
    @Binding var hoverID: String?
    @Binding var hoverSince: Date
    @Binding var groupingTarget: String?
    var preview: (Bool) -> Void
    var accept: ([NSItemProvider], Bool, Bool) -> Bool
    private func canGroup(_ location: CGPoint) -> Bool {
        CGRect(x: (cellWidth - iconSize) / 2 + iconSize * 0.15, y: 8, width: iconSize * 0.7, height: iconSize).contains(location)
    }
    func validateDrop(info: DropInfo) -> Bool { enabled }
    func dropEntered(info: DropInfo) { guard enabled else { return }; hoverID = target; hoverSince = Date(); groupingTarget = nil }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard enabled else { return DropProposal(operation: .cancel) }
        groupingTarget = hoverID == target && canGroup(info.location) && Date().timeIntervalSince(hoverSince) > 0.55 ? target : nil
        if !canGroup(info.location) { preview(info.location.x > cellWidth / 2) }
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { if hoverID == target { hoverID = nil; groupingTarget = nil } }
    func performDrop(info: DropInfo) -> Bool {
        guard enabled else { return false }
        let group = hoverID == target && canGroup(info.location) && Date().timeIntervalSince(hoverSince) > 0.55
        hoverID = nil; groupingTarget = nil
        return accept(info.itemProviders(for: LauncherDrag.types), group, info.location.x > cellWidth / 2)
    }
}

struct WindowCard: View {
    let window: HubWindow
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    var quickActions = false
    /// Highlighted by the window switcher, which is driven from the keyboard.
    var selected = false
    var action: () -> Void
    @State private var preview: NSImage?
    @State private var previewFinished = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: action) {
                VStack(alignment: .leading, spacing: 8) {
                    if state.preferences.previews {
                        ZStack {
                            RoundedRectangle(cornerRadius: 9).fill(.primary.opacity(0.04))
                            if let preview { Image(nsImage: preview).resizable().scaledToFit() }
                            else {
                                VStack(spacing: 6) {
                                    if !previewFinished && Permissions.screen { ProgressView().controlSize(.small) }
                                    else { Image(systemName: "macwindow").font(.title3) }
                                    Text(!Permissions.screen ? state.text("屏幕录制未授权", "Screen access needed") : state.text("暂时无法截取此窗口", "Window image unavailable")).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }.frame(height: 112)
                    }
                    Text(window.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    HStack {
                        Text(window.appName).lineLimit(1); Spacer()
                        if window.minimized { Image(systemName: "minus.square") }
                        if window.hidden { Image(systemName: "eye.slash") }
                    }.font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if quickActions {
                HStack {
                    Button { if window.minimized { action() } else { coordinator.windows.minimize(window) } } label: {
                        Label(window.minimized ? state.text("恢复", "Restore") : state.text("最小化", "Minimize"), systemImage: window.minimized ? "arrow.up.forward.square" : "minus")
                    }
                    Spacer()
                    Button { coordinator.closeFromMenu(window) } label: { Label(state.text("关闭", "Close"), systemImage: "xmark") }
                }.font(.caption2).buttonStyle(.borderless)
            }
        }.padding(10).background(.primary.opacity(0.045), in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? Color.accentColor : .clear, lineWidth: 3))
            .task(id: window.id + ":" + window.title + ":" + String(state.preferences.previews)) {
                previewFinished = false
                let perfStart = PerfLog.enabled ? CFAbsoluteTimeGetCurrent() : 0
                let result = await coordinator.windows.thumbnail(window)
                if PerfLog.enabled { PerfLog.since(perfStart, "preview.thumbnail", "window=\(window.id) ok=\(result != nil)") }
                guard !Task.isCancelled else { return }; preview = result; previewFinished = true
            }
            .contextMenu {
                Button(state.text("激活", "Activate"), action: action)
                Button(state.text("最小化", "Minimize")) { coordinator.windows.minimize(window) }
                Button(state.text("关闭窗口", "Close window")) { coordinator.closeFromMenu(window) }
            }
    }
}
