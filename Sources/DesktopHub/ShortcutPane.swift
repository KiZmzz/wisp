import SwiftUI
import AppKit
import HubCore

/// Global shortcut editor. Recording listens for one key press at a time with a
/// local event monitor, so the combination never has to be registered before it
/// is stored, and an unusable one can be refused with an explanation.
struct ShortcutPane: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    @State private var recording: ShortcutAction?
    @State private var monitor: Any?
    @State private var hint: String?

    private struct Group: Identifiable {
        let id: String
        let title: String
        let actions: [ShortcutAction]
    }

    var body: some View {
        SettingsForm {
            SettingsNote(
                .info,
                state.text("点击右侧按键框后按下新组合键；Esc 取消录制，Delete 清除绑定。已关闭模块的快捷键会自动释放。", "Click a shortcut field and press a new key combination. Esc cancels, Delete clears. Disabled modules release their shortcuts automatically."),
                actionTitle: state.text("全部恢复默认", "Restore Defaults")
            ) {
                stopRecording()
                state.resetAllShortcuts()
            }
            .background(SettingsStyle.groupFill, in: .rect(cornerRadius: SettingsStyle.corner))
            .overlay(RoundedRectangle(cornerRadius: SettingsStyle.corner).strokeBorder(SettingsStyle.groupStroke, lineWidth: 0.5))

            if let hint {
                SettingsBanner(.warning, hint)
            }
            problems
            groups
        }
        .onDisappear { stopRecording() }
    }

    // MARK: - Sections

    @ViewBuilder private var problems: some View {
        let conflicts = state.shortcutProblems()
        if !conflicts.isEmpty {
            SettingsSection(
                state.text("需要处理的快捷键冲突", "Shortcuts needing attention"),
                footer: state.text("被其他应用占用的组合键会在注册时检测，修改绑定后会自动重新检查。", "Shortcuts claimed by another app are detected on registration and rechecked whenever you edit a binding.")
            ) {
                ForEach(conflicts) { conflict in
                    SettingsNote(.warning, conflict.message(english: state.english))
                }
            }
        }
    }

    @ViewBuilder private var groups: some View {
        ForEach(groupedActions()) { group in
            SettingsSection(group.title) {
                ForEach(group.actions) { action in
                    row(action)
                }
            }
        }
    }

    private func row(_ action: ShortcutAction) -> some View {
        let moduleOff = action.module.map { !state.enabled($0) } ?? false
        return HStack(spacing: 10) {
            Image(systemName: action.symbol)
                .font(.system(size: 12))
                .frame(width: 18)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(action.title(english: state.english))
                    .font(SettingsStyle.label)
                if moduleOff {
                    Text(state.text("所属模块已关闭，快捷键已释放", "Module off — shortcut released"))
                        .font(SettingsStyle.detail)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 10)
            if state.isCustomized(action) {
                Button { state.resetShortcut(action) } label: {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(state.text("恢复默认", "Restore default"))
            }
            recorderButton(action)
        }
        .settingsRowPadding(compact: true)
    }

    private func recorderButton(_ action: ShortcutAction) -> some View {
        let combo = state.shortcut(action)
        let active = recording == action
        return Button {
            if active { stopRecording() } else { startRecording(action) }
        } label: {
            Text(active ? state.text("按下组合键…", "Press keys…") : (combo.isBound ? combo.display : state.text("未设置", "Not set")))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .frame(minWidth: 118)
                .padding(.vertical, 4)
                .padding(.horizontal, 8)
                .background(
                    active ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor),
                    in: .rect(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(active ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: active ? 1.2 : 0.6)
                )
                .foregroundStyle(combo.isBound || active ? Color.primary : Color.secondary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Recording

    private func startRecording(_ action: ShortcutAction) {
        stopRecording()
        hint = nil
        recording = action
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            handle(event, for: action)
            return nil
        }
    }

    private func handle(_ event: NSEvent, for action: ShortcutAction) {
        let code = UInt32(event.keyCode)
        if code == KeyCode.escape { stopRecording(); return }
        if code == KeyCode.delete || code == KeyCode.forwardDelete { state.setShortcut(action, to: .none); stopRecording(); return }
        guard !KeyCode.isModifierKey(code) else { return }
        let combo = KeyCombo(keyCode: code, modifiers: modifiers(from: event.modifierFlags))
        if combo.isReservedBySystem {
            hint = state.text("\(combo.display) 由 macOS 保留，请换一个组合。", "macOS keeps \(combo.display) for itself. Choose another combination.")
            return
        }
        guard combo.isUsable else {
            hint = state.text("请同时按下一个修饰键（⌃⌥⇧⌘）；功能键可以单独使用。", "Hold a modifier key as well (⌃⌥⇧⌘); function keys work on their own.")
            return
        }
        state.setShortcut(action, to: combo)
        stopRecording()
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
    }

    private func modifiers(from flags: NSEvent.ModifierFlags) -> ShortcutModifiers {
        var result: ShortcutModifiers = []
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.command) { result.insert(.command) }
        return result
    }

    private func groupedActions() -> [Group] {
        var order: [String] = []
        var buckets: [String: [ShortcutAction]] = [:]
        for action in ShortcutAction.allCases {
            let key = action.module?.title(english: state.english) ?? state.text("通用", "General")
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(action)
        }
        return order.map { Group(id: $0, title: $0, actions: buckets[$0] ?? []) }
    }
}
