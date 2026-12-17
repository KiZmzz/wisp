import SwiftUI
import AppKit
import UniformTypeIdentifiers
import HubCore

// MARK: - Excluded applications

/// Applications kept out of the window switcher. The list is a preference
/// (`excludedApps`), so it survives relaunches and is shared with batch minimize; the
/// app bar keeps showing the app, because exclusion is a statement about *window
/// switching*, not about the bar.
struct SwitcherExclusionSection: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState

    var body: some View {
        SettingsSection(
            state.text("排除的应用", "Excluded applications"),
            footer: state.text("被排除的应用不会出现在窗口切换器中，也不会被“最小化此显示器的全部窗口”影响。应用栏与启动台不受影响。",
                               "Excluded apps never appear in the switcher and are skipped by “Minimize all windows on this display”. The app bar and Launchpad are unaffected.")
        ) {
            if state.preferences.excludedApps.isEmpty {
                SettingsRow(state.text("没有排除任何应用", "No applications excluded")) {
                    Button(state.text("选择应用…", "Choose app…")) { add() }.controlSize(.small)
                }
            } else {
                ForEach(state.preferences.excludedApps.sorted(), id: \.self) { bundle in
                    SettingsRow(name(for: bundle)) {
                        Button(state.text("恢复显示", "Include again")) {
                            state.update { $0.excludedApps.removeAll { $0 == bundle } }
                        }.controlSize(.small)
                    }
                }
                SettingsRow(state.text("添加另一个应用", "Exclude another app")) {
                    Button(state.text("选择应用…", "Choose app…")) { add() }.controlSize(.small)
                }
            }
        }
    }
    private func add() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.prompt = state.text("排除", "Exclude")
        panel.message = state.text("选择不出现在窗口切换器中的应用。", "Choose applications that should not appear in the window switcher.")
        guard panel.runModal() == .OK else { return }
        let ids = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
        guard !ids.isEmpty else { return }
        state.update { preferences in
            for id in ids where !preferences.excludedApps.contains(id) { preferences.excludedApps.append(id) }
        }
    }
    private func name(for bundle: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle), let value = Bundle(url: url) else { return bundle }
        return (value.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (value.localizedInfoDictionary?["CFBundleName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
    }
}

// MARK: - Workbench

struct WorkbenchSettingsSection: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    @ObservedObject private var service: WorkbenchService
    @State private var creating = false
    @State private var draftName = ""
    @State private var draftSelection: Set<String> = []
    @State private var renaming: UUID?
    @State private var renameText = ""

    init(coordinator: HubCoordinator, state: HubState) {
        self.coordinator = coordinator
        self.state = state
        _service = ObservedObject(wrappedValue: coordinator.workbenches)
    }

    var body: some View {
        SettingsSection(
            state.text("工作台", "Workbenches"),
            footer: state.text("工作台是一组命名的窗口：进入时按网格铺开并记住原来的位置，退出时放回。标题相同或已关闭的窗口会单独报告，不会用别的窗口顶替；恢复失败的记录会保留，可在状态栏菜单重试。",
                               "A workbench is a named set of windows: entering arranges them in a grid and records where they were, leaving puts them back. Same-title or closed windows are reported individually and never replaced by another window; a failed restore keeps its record and can be retried from the status bar menu."),
            accessory: {
                Button(state.text("新建…", "New…")) { startCreating() }
                    .buttonStyle(.link).font(.system(size: 12))
            }
        ) {
            if service.workbenches.isEmpty {
                SettingsNote(.info, state.text("还没有工作台。新建时可以选择当前打开的窗口。",
                                               "No workbenches yet. Creating one lets you pick from the windows that are open."))
            }
            if let failure = service.lastError, service.state == .failed {
                SettingsNote(.warning, state.text("恢复未完成：", "Restore incomplete: ") + failure,
                             actionTitle: state.text("重试", "Retry")) { service.retryRestore() }
            }
            ForEach(service.workbenches) { workbench in
                workbenchRow(workbench)
                ForEach(workbench.members) { member in
                    memberRow(member, in: workbench)
                }
            }
        }
        .sheet(isPresented: $creating) { creator }
        .sheet(item: Binding(get: { renaming.map(IdentifiedUUID.init) }, set: { renaming = $0?.value })) { value in
            renameSheet(value.value)
        }
    }

    private func workbenchRow(_ workbench: Workbench) -> some View {
        let isActive = service.activeWorkbench == workbench.id
        let detail = state.text("\(workbench.members.count) 个窗口 · 当前可找到 \(service.coverage(workbench)) 个",
                                "\(workbench.members.count) windows · \(service.coverage(workbench)) found now")
        let busy = service.state.isBusy
        return SettingsRow(workbench.name, detail: detail) {
            HStack(spacing: 8) {
                Button(isActive ? state.text("退出", "Leave") : state.text("进入", "Enter")) {
                    if isActive { service.leave() } else { service.enter(workbench.id) }
                }
                .controlSize(.small)
                .disabled(busy)
                Menu {
                    Button(state.text("重命名…", "Rename…")) { renaming = workbench.id; renameText = workbench.name }
                    Button(state.text("删除工作台", "Delete workbench"), role: .destructive) { service.remove(workbench.id) }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
        }
    }

    /// One row per member. Two windows with the same title produce two rows: they are
    /// different members with different ids, and "put back" acts on the one clicked.
    ///
    /// An ambiguous member (two same-title windows after a restart) gets an explicit
    /// "choose the window" menu. Guessing the first candidate is exactly the behaviour
    /// this row exists to prevent.
    private func memberRow(_ member: WorkbenchMember, in workbench: Workbench) -> some View {
        let unresolved = service.unresolvedMembers.contains(member.id)
        let ambiguous = service.ambiguousMembers.contains(member.id)
        let missing = service.missingMembers.contains(member.id)
        var detail = member.appName
        if ambiguous { detail += state.text(" · 同名窗口，请指定", " · same title, choose one") }
        else if missing { detail += state.text(" · 当前未找到", " · not found now") }
        else if unresolved { detail += state.text(" · 尚未恢复", " · not restored yet") }
        return SettingsRow(member.title, detail: detail) {
            HStack(spacing: 8) {
                if ambiguous || missing {
                    let options = service.candidates(for: member)
                    Menu {
                        if options.isEmpty {
                            Text(state.text("没有同名窗口", "No windows with this title"))
                        }
                        ForEach(options, id: \.identity) { candidate in
                            Button(candidate.identity) {
                                service.rebind(member, in: workbench.id, identity: candidate.identity)
                            }
                        }
                    } label: { Image(systemName: "scope") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help(state.text("指定这个成员对应的窗口", "Choose the window this member means"))
                }
                Button(state.text("放回", "Put back")) { service.putBack(member, from: workbench.id) }
                    .controlSize(.small)
            }
        }
    }

    private var creator: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(state.text("新建工作台", "New workbench")).font(.headline)
            TextField(state.text("名称，例如“写作”", "Name, for example “Writing”"), text: $draftName)
                .textFieldStyle(.roundedBorder)
            Text(state.text("选择窗口", "Choose windows")).font(.subheadline).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(state.windows) { window in
                        Toggle(isOn: Binding(get: { draftSelection.contains(window.id) },
                                             set: { on in if on { draftSelection.insert(window.id) } else { draftSelection.remove(window.id) } })) {
                            HStack(spacing: 6) {
                                Text(window.title).lineLimit(1)
                                Text(window.appName).foregroundStyle(.secondary)
                            }
                        }.toggleStyle(.checkbox)
                    }
                }.padding(.vertical, 4)
            }.frame(height: 240)
            HStack {
                Spacer()
                Button(state.text("取消", "Cancel")) { creating = false }.keyboardShortcut(.cancelAction)
                Button(state.text("创建", "Create")) { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftSelection.isEmpty)
            }
        }.padding(20).frame(width: 460)
    }

    private func renameSheet(_ id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(state.text("重命名工作台", "Rename workbench")).font(.headline)
            TextField(state.text("名称", "Name"), text: $renameText).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(state.text("取消", "Cancel")) { renaming = nil }.keyboardShortcut(.cancelAction)
                Button(state.text("保存", "Save")) {
                    service.rename(id, to: renameText); renaming = nil
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 360)
    }

    private func startCreating() {
        draftName = state.text("工作台 \(service.workbenches.count + 1)", "Workbench \(service.workbenches.count + 1)")
        // Default to what the switcher would show: excluded apps and hidden windows stay out.
        draftSelection = Set(coordinator.windows.filtered().map(\.id))
        creating = true
    }
    private func create() {
        let selected = state.windows.filter { draftSelection.contains($0.id) }
        if let workbench = service.create(name: draftName, from: selected) {
            PerfLog.mark("workbench.create", "members=\(workbench.members.count)")
        }
        creating = false
    }
}

private struct IdentifiedUUID: Identifiable {
    let value: UUID
    var id: UUID { value }
}

// MARK: - Focus mode

struct FocusModeSettingsSection: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    @ObservedObject private var engine: FocusModeEngine
    @State private var keepBundle = ""

    init(coordinator: HubCoordinator, state: HubState) {
        self.coordinator = coordinator
        self.state = state
        _engine = ObservedObject(wrappedValue: coordinator.focusMode)
    }

    var body: some View {
        SettingsSection(
            state.text("专注模式", "Focus mode"),
            footer: state.text("进入时只保留所选应用，Finder 和其他应用都会被隐藏。退出时只恢复本次确实隐藏的应用，原本就隐藏的、用户后来手动隐藏的、隐藏失败的应用都不动。恢复记录先写盘再改变桌面，失败会明确提示；崩溃后下次启动自动恢复，且不会抢走焦点。",
                               "Entering keeps only the chosen application; Finder and every other application are hidden. Leaving restores only the applications this mode actually hid — apps you had already hidden, hid yourself, or whose hide failed are left alone. The record is written before the desktop changes, failures are reported, and a crash is repaired at next launch without stealing focus.")
        ) {
            if engine.isEngaged {
                SettingsRow(state.text("专注模式已开启", "Focus mode is on"),
                            detail: state.text("保留 \(name(engine.keptApp))，已隐藏 \(engine.hiddenCount) 个应用",
                                               "Keeping \(name(engine.keptApp)); \(engine.hiddenCount) apps hidden")) {
                    Button(state.text("退出", "Leave")) { engine.leave(reason: "settings") }
                        .controlSize(.small)
                }
            } else {
                SettingsRow(state.text("保留的应用", "Application to keep"),
                            detail: state.text("只保留这一个应用；Finder 也会被隐藏", "Only this application stays visible; Finder is hidden too")) {
                    Picker(state.text("保留的应用", "Application to keep"), selection: $keepBundle) {
                        ForEach(engine.keepCandidates()) { candidate in
                            Text(candidate.name).tag(candidate.bundleID)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 200)
                    .onAppear { if keepBundle.isEmpty { keepBundle = engine.defaultKeepBundleID ?? "" } }
                }
                SettingsRow(state.text("进入专注模式", "Enter focus mode")) {
                    Button(state.text("进入", "Enter")) { engine.enter(keeping: keepBundle.isEmpty ? nil : keepBundle) }
                        .controlSize(.small)
                        .disabled(keepBundle.isEmpty)
                }
                if keepBundle.isEmpty {
                    SettingsNote(.warning, state.text("没有可保留的应用：先打开一个应用，再回到这里。",
                                                      "Nothing to keep: open an application, then come back here."))
                }
            }
            if engine.state == .failed {
                SettingsRow(state.text("\(engine.unresolvedCount) 个应用未恢复", "\(engine.unresolvedCount) apps not restored")) {
                    Button(state.text("重试", "Retry")) { engine.leave(reason: "retry") }
                        .controlSize(.small)
                }
            }
            ShortcutSection(actions: [.focusMode], coordinator: coordinator, state: state)
        }
    }

    private func name(_ bundleID: String?) -> String {
        guard let bundleID else { return "" }
        return engine.keepCandidates().first { $0.bundleID == bundleID }?.name ?? bundleID
    }
}
