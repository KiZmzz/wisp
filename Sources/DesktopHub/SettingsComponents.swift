import SwiftUI
import AppKit
import HubCore

// The settings window's small design system. Every page is built from these few pieces so
// spacing, type, corner radii and states read the same everywhere:
//
// - `SettingsSection`  a titled group: rows share one container and are split by hairlines.
// - `SettingsRow`      label (+ optional detail/help) on the left, control on the right. When
//                      the column is too narrow the control drops under the label instead of
//                      truncating or forcing a horizontal scroll.
// - `SettingsToggle`, `SettingsSlider`, `SettingsNote`, `SettingsActions` build on the row.
//
// Cards are reserved for the few things that need emphasis (a live preview, a recording
// status); ordinary options are compact rows.

enum SettingsStyle {
    /// Content column. Balanced like macOS System Settings so labels and controls stay visually linked.
    static let contentMaxWidth: CGFloat = 680
    /// Native macOS System Settings sidebar width.
    static let sidebarWidth: CGFloat = 228
    /// Row & toolbar metrics aligned with macOS 26/27 System Settings.
    static let rowHeight: CGFloat = 34
    static let toolbarHeight: CGFloat = 52
    static let pageHorizontal: CGFloat = 28
    static let pageVertical: CGFloat = 20
    static let sectionSpacing: CGFloat = 22
    static let rowHorizontal: CGFloat = 15
    static let rowVertical: CGFloat = 10
    static let rowMinHeight: CGFloat = 40
    static let corner: CGFloat = 12
    static let sliderWidth: CGFloat = 180

    static let label = Font.system(size: 13)
    static let detail = Font.system(size: 11.5)
    static let sectionTitle = Font.system(size: 12, weight: .semibold)
    static let navLabel = Font.system(size: 13, weight: .regular)
    static let navDetail = Font.system(size: 11)
    static let navChild = Font.system(size: 12.5)

    /// DesktopHub green. A brand cue only: status pills and enabled markers. Controls keep
    /// the system accent colour.
    static let brand = Color(nsColor: NSColor(name: "DesktopHubBrand") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.27, green: 0.80, blue: 0.45, alpha: 1)
            : NSColor(srgbRed: 0.14, green: 0.64, blue: 0.34, alpha: 1)
    })

    /// Grouped detail canvas that lets elevated System Settings cards read with crisp depth.
    static let canvasBackground = Color(nsColor: NSColor(name: "DesktopHubSettingsCanvas") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.115, green: 0.118, blue: 0.128, alpha: 1)
            : NSColor(srgbRed: 0.945, green: 0.948, blue: 0.960, alpha: 1)
    })

    /// Elevated macOS System Settings card fill: bright clean plate in Light mode, translucent
    /// smoked glass plate in Dark mode.
    static let groupFill = Color(nsColor: NSColor(name: "DesktopHubGroupFill") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.058)
            : NSColor(white: 1, alpha: 0.86)
    })

    /// Subtle specular hairline around grouped cards.
    static let groupStroke = Color(nsColor: NSColor(name: "DesktopHubGroupStroke") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.10)
            : NSColor(white: 0, alpha: 0.075)
    })

    /// Top inner highlight for Liquid Glass depth on cards.
    static let specularTop = Color(nsColor: NSColor(name: "DesktopHubSpecularTop") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.14)
            : NSColor(white: 1, alpha: 0.92)
    })
}

/// Shared card chrome used across System Settings sections, hero banners, and option cards.
struct SettingsCardSurface: ViewModifier {
    var cornerRadius: CGFloat = SettingsStyle.corner
    var highlighted: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                shape
                    .fill(highlighted ? Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.09) : SettingsStyle.groupFill)
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.22 : 0.045), radius: colorScheme == .dark ? 6 : 3, y: 1)
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: highlighted
                            ? [Color.accentColor.opacity(0.65), Color.accentColor.opacity(0.35)]
                            : [SettingsStyle.specularTop.opacity(colorScheme == .dark ? 0.75 : 0.9), SettingsStyle.groupStroke],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: highlighted ? 1 : 0.6
                )
            }
    }
}

/// Authentic macOS System Settings squircle icon tile with luminous gradient and specular rim.
struct SettingsAppIconBadge: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 22
    var enabled: Bool = true

    var body: some View {
        let corner = size * 0.25
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        ZStack {
            shape
                .fill(
                    enabled
                        ? AnyShapeStyle(LinearGradient(
                            colors: [color.opacity(0.92), color],
                            startPoint: .top,
                            endPoint: .bottom
                        ))
                        : AnyShapeStyle(Color.secondary.opacity(0.28))
                )
                .shadow(color: enabled ? color.opacity(0.28) : .clear, radius: size * 0.14, y: 1)
            shape
                .fill(
                    LinearGradient(
                        colors: [.white.opacity(enabled ? 0.28 : 0.10), .clear],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
            shape
                .strokeBorder(.white.opacity(enabled ? 0.30 : 0.12), lineWidth: 0.5)
            Image(systemName: symbol)
                .font(.system(size: size * 0.52, weight: .semibold))
                .foregroundStyle(enabled ? Color.white : Color.secondary)
                .shadow(color: enabled ? .black.opacity(0.18) : .clear, radius: 1, y: 0.5)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Section

struct SettingsSection<Content: View, Accessory: View>: View {
    var title: String?
    var footer: String?
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    init(_ title: String? = nil, footer: String? = nil,
         @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title; self.footer = footer
        self.accessory = accessory(); self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if title != nil || Accessory.self != EmptyView.self {
                HStack(alignment: .center, spacing: 6) {
                    if let title { Text(title).font(SettingsStyle.sectionTitle).foregroundStyle(.secondary) }
                    Spacer(minLength: 8)
                    accessory.controlSize(.small)
                }
                .padding(.horizontal, 4)
                .frame(minHeight: 18)
            }
            VStack(alignment: .leading, spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id {
                            Divider()
                                .opacity(0.65)
                                .padding(.leading, SettingsStyle.rowHorizontal)
                        }
                        row
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(SettingsCardSurface())
            if let footer {
                Text(footer).font(SettingsStyle.detail).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
                    .padding(.top, 1)
            }
        }
    }
}

extension SettingsSection where Accessory == EmptyView {
    init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title, footer: footer, accessory: { EmptyView() }, content: content)
    }
}

/// The vertical rhythm of a page.
struct SettingsForm<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Legacy compatibility wrapper so any caller still using `settingsGroup` renders as a
/// clean `SettingsSection`.
func settingsGroup<Content: View>(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) -> some View {
    SettingsSection(title, footer: footer, content: content)
}

extension View {
    /// Padding for any custom view placed directly in a section.
    func settingsRowPadding(compact: Bool = false) -> some View {
        self.padding(.horizontal, SettingsStyle.rowHorizontal)
            .padding(.vertical, compact ? 5 : SettingsStyle.rowVertical)
            .frame(minHeight: compact ? 28 : SettingsStyle.rowMinHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Rows

struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String?
    var help: String?
    @ViewBuilder var control: () -> Control
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, detail: String? = nil, help: String? = nil, @ViewBuilder control: @escaping () -> Control) {
        self.title = title; self.detail = detail; self.help = help; self.control = control
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    label.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 12)
                    control().fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    label
                    control().fixedSize()
                }
            }
            if let detail {
                Text(detail).font(SettingsStyle.detail).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .settingsRowPadding()
    }

    private var label: some View {
        HStack(spacing: 5) {
            Text(title).font(SettingsStyle.label)
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let help { SettingsHelpButton(text: help) }
        }
    }
}

/// An ordinary option switch, sized like the ones in the system's settings windows: regular,
/// not the shrunken `small` variant, which reads as a different control.
struct SettingsToggle: View {
    let title: String
    var detail: String?
    var help: String?
    @Binding var isOn: Bool

    init(_ title: String, detail: String? = nil, help: String? = nil, isOn: Binding<Bool>) {
        self.title = title; self.detail = detail; self.help = help; self._isOn = isOn
    }

    var body: some View {
        SettingsRow(title, detail: detail, help: help) {
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch)
        }
    }
}

/// Keep tracking local so a drag does not reconfigure all services on every tick.
struct SettingsSliderEdit<Content: View>: View {
    @Binding var value: Double
    @ViewBuilder let content: (Binding<Double>, @escaping (Bool) -> Void) -> Content
    @State private var dragValue: Double?

    private var sliderValue: Binding<Double> {
        return Binding(get: { dragValue ?? value }, set: { next in
            // Keyboard and accessibility adjustments may arrive without a drag.
            if dragValue != nil { dragValue = next } else { value = next }
        })
    }

    private func editingChanged(_ editing: Bool) {
        if editing {
            if dragValue == nil { dragValue = value }
        } else if let final = dragValue {
            dragValue = nil
            if final != value { value = final }
        }
    }

    var body: some View {
        content(sliderValue, editingChanged)
            .onDisappear { editingChanged(false) }
    }
}

struct SettingsSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double?
    var detail: String?
    let format: (Double) -> String

    init(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double? = nil,
         detail: String? = nil, format: @escaping (Double) -> String) {
        self.title = title; self._value = value; self.range = range; self.step = step
        self.detail = detail; self.format = format
    }

    var body: some View {
        SettingsRow(title, detail: detail) {
            SettingsSliderEdit(value: $value) { sliderValue, editingChanged in
                HStack(spacing: 10) {
                    Group {
                        if let step { Slider(value: sliderValue, in: range, step: step, onEditingChanged: editingChanged) } else { Slider(value: sliderValue, in: range, onEditingChanged: editingChanged) }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: SettingsStyle.sliderWidth)
                    .accessibilityLabel(title)
                    Text(format(sliderValue.wrappedValue))
                        .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                        .frame(minWidth: 48, alignment: .trailing)
                }
            }
        }
    }
}

/// One choice inside a `SettingsChoiceGroup`.
struct SettingsChoiceOption<Value: Hashable & Sendable>: Identifiable {
    let id: Value
    let title: String
    var detail: String?
}

/// Mutually exclusive options as full-width rows that carry their own explanation. Used where
/// the difference between the choices is not obvious from the name alone and hiding it in a
/// segmented control would make people guess.
struct SettingsChoiceGroup<Value: Hashable & Sendable>: View {
    let options: [SettingsChoiceOption<Value>]
    @Binding var selection: Value

    var body: some View {
        VStack(spacing: 7) {
            ForEach(options) { option in
                row(option)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ option: SettingsChoiceOption<Value>) -> some View {
        let selected = option.id == selection
        return Button { selection = option.id } label: {
            HStack(spacing: 11) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.45))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.title)
                        .font(.system(size: 13, weight: selected ? .medium : .regular))
                    if let detail = option.detail {
                        Text(detail).font(SettingsStyle.detail).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
            }
            .padding(.horizontal, SettingsStyle.rowHorizontal)
            .padding(.vertical, 10)
            .frame(minHeight: 48, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(SettingsCardSurface(highlighted: selected))
            .contentShape(RoundedRectangle(cornerRadius: SettingsStyle.corner, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A one-line status inside a section: permission missing, applies next time, locked
/// while recording, ready. Optional action on the trailing edge.
struct SettingsNote: View {
    enum Kind { case info, warning, success, locked }
    let kind: Kind
    let text: String
    var actionTitle: String?
    var action: (() -> Void)?

    init(_ kind: Kind, _ text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.kind = kind; self.text = text; self.actionTitle = actionTitle; self.action = action
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text).font(.system(size: 12))
                .foregroundStyle(kind == .info || kind == .locked ? Color.secondary : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let actionTitle, let action {
                Button(actionTitle, action: action).controlSize(.small)
            }
        }
        .settingsRowPadding()
    }

    private var symbol: String {
        switch kind {
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .locked: return "lock.fill"
        }
    }
    private var color: Color {
        switch kind {
        case .info, .locked: return .secondary
        case .warning: return .orange
        case .success: return .green
        }
    }
}

/// A standalone banner for page-level states (recording in progress, conflicts).
struct SettingsBanner: View {
    let kind: SettingsNote.Kind
    let text: String
    var actionTitle: String?
    var action: (() -> Void)?

    init(_ kind: SettingsNote.Kind, _ text: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.kind = kind; self.text = text; self.actionTitle = actionTitle; self.action = action
    }

    var body: some View {
        SettingsNote(kind, text, actionTitle: actionTitle, action: action)
            .background(tint.opacity(0.10), in: .rect(cornerRadius: SettingsStyle.corner))
            .overlay(RoundedRectangle(cornerRadius: SettingsStyle.corner).strokeBorder(tint.opacity(0.22), lineWidth: 0.5))
    }
    private var tint: Color {
        switch kind {
        case .warning: return .orange
        case .success: return .green
        case .info, .locked: return .secondary
        }
    }
}

/// A row of buttons that wraps onto further lines when the column is narrow.
struct SettingsActions<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        FlowLayout(spacing: 8, lineSpacing: 8) { content }
            .settingsRowPadding()
    }
}

/// Small "?" that opens a popover. Long explanations live here instead of on the page.
struct SettingsHelpButton: View {
    let text: String
    @State private var shown = false
    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "questionmark.circle").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "?"))
        .accessibilityHint(Text(text))
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            Text(text).font(.system(size: 12)).foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 300, alignment: .leading)
                .padding(14)
        }
    }
}

/// The rounded squircle tile used for modules in headers and banners.
struct ModuleTile: View {
    let symbol: String
    var size: CGFloat = 28
    var enabled = true
    var color: Color = SettingsStyle.brand
    var body: some View {
        SettingsAppIconBadge(symbol: symbol, color: color, size: size, enabled: enabled)
    }
}

/// A tactile macOS key combination drawn as a Liquid Glass keycap.
struct KeycapLabel: View {
    let text: String
    var bound = true
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        if bound {
            Text(text)
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    colorScheme == .dark ? Color.white.opacity(0.10) : Color.white.opacity(0.92),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.12),
                            lineWidth: 0.6
                        )
                )
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 1, y: 0.8)
        } else {
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }
}

/// Wraps its children onto new lines. Used for button groups and grids of choices so they
/// never force the page wider than the window.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if !current.indices.isEmpty, needed > width {
                rows.append(current); current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}

// MARK: - Shortcuts and permissions inside module pages

/// The live bindings for a module's actions, one row each, with a single "Edit" entry in
/// the section header.
struct ShortcutSection: View {
    let actions: [ShortcutAction]
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState

    var body: some View {
        SettingsSection(state.text("快捷键", "Shortcuts"), accessory: {
            Button(state.text("编辑…", "Edit…")) { coordinator.showShortcuts() }.buttonStyle(.link).font(.system(size: 12))
        }) {
            ForEach(actions) { action in
                let combo = state.shortcut(action)
                SettingsRow(action.title(english: state.english)) {
                    KeycapLabel(text: combo.isBound ? combo.display : state.text("未设置", "Not set"), bound: combo.isBound)
                }
            }
        }
    }
}

/// Shows a warning row only while the named permission is missing. Reads the shared
/// permission centre's published state; it never probes by itself.
struct PermissionNote: View {
    enum Need { case accessibility, screen, microphone, fullDisk, finder }
    let need: Need
    let coordinator: HubCoordinator
    let state: HubState
    @ObservedObject private var center = PermissionCenter.shared

    init(_ need: Need, coordinator: HubCoordinator, state: HubState) {
        self.need = need; self.coordinator = coordinator; self.state = state
    }

    var body: some View {
        if !granted {
            SettingsNote(.warning, message, actionTitle: need == .finder ? state.text("管理扩展", "Manage") : state.text("权限中心", "Permissions")) {
                if need == .finder { center.manageFinder() } else { coordinator.showPermissions() }
            }
        }
    }

    private var granted: Bool {
        switch need {
        case .accessibility: return center.accessibility
        case .screen: return center.screen
        case .microphone: return center.microphone == .authorized
        case .fullDisk: return center.fullDisk
        case .finder: return center.finderEnabled
        }
    }
    private var message: String {
        switch need {
        case .accessibility: return state.text("需要辅助功能权限才能读取和移动窗口。", "Needs Accessibility access to read and move windows.")
        case .screen: return state.text("需要屏幕录制权限。", "Needs Screen Recording access.")
        case .microphone: return state.text("需要麦克风权限才能录制麦克风。", "Needs Microphone access to record the microphone.")
        case .fullDisk: return state.text("未授予完全磁盘访问时，废纸篓图标显示问号。", "Without Full Disk Access the Trash tile shows a question mark.")
        case .finder: return state.text("Finder 扩展尚未启用，右键菜单不会出现。", "The Finder extension is off, so the context menu will not appear.")
        }
    }
}
