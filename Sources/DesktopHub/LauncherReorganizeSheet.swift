import SwiftUI
import HubCore

struct LauncherReorganizeSheet: View {
    @ObservedObject var state: HubState
    let currentPage: Int
    @Environment(\.dismiss) private var dismiss
    @State private var scope = "all"
    @State private var selectedPages = Set<Int>()
    @State private var acrossPages = true
    @State private var ungroup = false
    @State private var rules = LauncherOptions()
    private var count: Int { max(1, (state.launcherItems.count + state.preferences.launcher.pageSize - 1) / state.preferences.launcher.pageSize) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(state.text("整理布局", "Reorganize layout")).font(.title2)
            Form {
                Picker(state.text("应用到", "Apply to"), selection: $scope) {
                    Text(state.text("全部页面", "All pages")).tag("all")
                    Text(state.text("当前页面", "Current page")).tag("current")
                    Text(state.text("所选页面", "Selected pages")).tag("selected")
                }
                if scope == "selected" {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4)) {
                        ForEach(0..<count, id: \.self) { page in
                            Toggle(state.text("第 \(page + 1) 页", "Page \(page + 1)"), isOn: Binding(get: { selectedPages.contains(page) }, set: { on in if on { selectedPages.insert(page) } else { selectedPages.remove(page) } }))
                        }
                    }
                }
                Picker(state.text("排序方式", "Sort by"), selection: $rules.sort) {
                    ForEach(LauncherSort.allCases, id: \.self) { Text($0.title(english: state.english)).tag($0) }
                }
                Toggle(state.text("降序", "Descending"), isOn: $rules.descending).disabled(rules.sort == .custom)
                Picker(state.text("文件夹位置", "Folder placement"), selection: $rules.folders) { ForEach(LauncherPlacement.allCases, id: \.self) { Text($0.title(english: state.english)).tag($0) } }
                Picker(state.text("Apple 应用位置", "Apple app placement"), selection: $rules.appleApps) { ForEach(LauncherPlacement.allCases, id: \.self) { Text($0.title(english: state.english)).tag($0) } }
                Toggle(state.text("同时排序文件夹内应用", "Also sort apps in folders"), isOn: $rules.sortFolderContents)
                Toggle(state.text("取消所选页面的所有分组", "Ungroup folders on selected pages"), isOn: $ungroup)
                Toggle(state.text("跨页面整理", "Reorganize across pages"), isOn: $acrossPages)
            }.formStyle(.grouped)
            Text(state.text("会向前填补空位。应用前自动备份原布局，未选中的页面保留原顺序。", "Fill empty slots and automatically back up the previous layout. Unselected pages keep their order.")).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(state.text("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(state.text("应用", "Apply")) { apply() }.keyboardShortcut(.defaultAction).disabled(scope == "selected" && selectedPages.isEmpty)
            }
        }.padding(22).frame(width: 520)
            .onAppear { rules = state.preferences.launcher; selectedPages = [min(currentPage, count - 1)] }
    }
    private func apply() {
        do {
            try LauncherLibraryActions.checkpoint(state)
            let pages: Set<Int> = scope == "all" ? Set(0..<count) : scope == "current" ? [min(currentPage, count - 1)] : selectedPages
            let apps = Dictionary(state.launcherApps.map { ($0.id, LauncherAppDetails(name: $0.name, added: $0.addedAt, lastUsed: state.appUsage[$0.id], category: $0.category ?? "")) }, uniquingKeysWith: { a, _ in a })
            let items = LauncherLayout.reorganize(state.launcherItems, pageSize: state.preferences.launcher.pageSize, pages: pages, acrossPages: acrossPages, ungroup: ungroup, options: rules, apps: apps)
            state.saveLauncher(items); state.update { $0.launcher.sort = .custom }
            state.launcherDataNotice = state.text("布局已整理，原布局已自动备份。", "Layout reorganized. The previous layout was backed up."); dismiss()
        } catch { state.report(error) }
    }
}
