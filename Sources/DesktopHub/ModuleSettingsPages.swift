import SwiftUI
import HubCore
import AVFoundation

// MARK: - 窗口切换

struct SwitcherSettingsView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    let page: String

    var body: some View {
        SettingsForm {
            switch page {
            case "display":
                SettingsSection(state.text("切换器布局", "Switcher layout")) {
                    SettingsToggle(state.text("显示应用分组筛选", "Show application filters"), isOn: state.binding(\.switcherGroupsApps))
                    SettingsRow(state.text("窗口卡片大小", "Window card size")) {
                        Picker(state.text("窗口卡片大小", "Window card size"), selection: state.binding(\.switcherCardSize)) {
                            Text(state.text("小", "Small")).tag("small")
                            Text(state.text("中", "Medium")).tag("medium")
                            Text(state.text("大", "Large")).tag("large")
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 180)
                    }
                    SettingsRow(state.text("关闭动画", "Close animation"),
                                detail: state.text("系统“减弱动态效果”会临时降级，但不改变这里的保存值",
                                                   "Reduce Motion temporarily overrides this without changing the saved value")) {
                        Picker(state.text("关闭动画", "Close animation"), selection: state.binding(\.switcherCloseAnimation)) {
                            Text(state.text("粒子消散", "Particles")).tag("fragments")
                            Text(state.text("简洁淡出", "Fade")).tag("fade")
                            Text(state.text("无动画", "None")).tag("none")
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 210)
                    }
                    SettingsToggle(state.text("悬停时展开预览", "Expand preview on hover"), isOn: state.binding(\.switcherHoverPreview))
                        .disabled(!state.preferences.previews)
                    if state.preferences.switcherHoverPreview {
                        SettingsSlider(state.text("预览等待时间", "Preview delay"), value: state.binding(\.switcherPreviewDelay), in: 0.1...1.5) {
                            String(format: "%.1f s", $0)
                        }.disabled(!state.preferences.previews)
                    }
                }
                SettingsSection(
                    state.text("窗口过滤与缩略图", "Filtering & thumbnails"),
                    footer: state.text("关闭缩略图后仍显示应用图标与窗口标题，可正常搜索和切换。", "Without thumbnails, app icons and window titles are still shown for searching and switching.")
                ) {
                    SettingsToggle(state.text("显示最小化窗口", "Include minimized windows"), isOn: state.binding(\.showMinimized))
                    SettingsToggle(state.text("显示隐藏应用窗口", "Include hidden app windows"), isOn: state.binding(\.showHidden))
                    SettingsToggle(state.text("仅当前显示器窗口", "Only windows on pointer display"), isOn: state.binding(\.currentScreenOnly))
                    SettingsToggle(
                        state.text("显示窗口缩略图", "Show window thumbnails"),
                        detail: state.text("需要屏幕录制权限", "Requires Screen Recording access"),
                        isOn: state.binding(\.previews)
                    )
                    if state.preferences.previews {
                        PermissionNote(.screen, coordinator: coordinator, state: state)
                    }
                }
                SwitcherExclusionSection(coordinator: coordinator, state: state)
            case "workspace":
                WorkbenchSettingsSection(coordinator: coordinator, state: state)
                FocusModeSettingsSection(coordinator: coordinator, state: state)
                SettingsSection(
                    state.text("批量操作", "Batch actions"),
                    footer: state.text("最小化是可逆的：窗口仍保留在切换器中（需开启“显示最小化窗口”），可逐个恢复；不会关闭任何窗口。", "Minimizing is reversible: the windows stay in the switcher when minimized windows are shown, and nothing is closed.")
                ) {
                    SettingsRow(state.text("最小化此显示器的全部窗口", "Minimize all windows on this display"),
                                help: state.text("只影响指针所在显示器上的普通窗口，跳过已最小化、隐藏、被排除的应用和 Wisp 自己。", "Only ordinary windows on the display under the pointer; already minimized, hidden, excluded apps and Wisp itself are skipped.")) {
                        Button(state.text("最小化", "Minimize")) { coordinator.windows.minimizeAllOnPointerDisplay() }
                            .controlSize(.small)
                    }
                }
            case "behavior":
                SettingsSection(state.text("快捷切换", "Quick switching"), footer: state.text("保持现有快捷键。同应用切换与独立搜索默认未绑定，可在下方设置。", "Your current shortcut is unchanged. App-only switching and window search are unbound until you assign them.")) {
                    SettingsToggle(state.text("松开快捷键修饰键后切换", "Switch when shortcut modifiers are released"),
                        detail: state.text("打开后按住修饰键反复选择，松开切换；进入文字搜索后改用回车确认。", "Hold modifiers to cycle, release to switch. Typing a search changes confirmation to Return."),
                        isOn: state.binding(\.switcherConfirmOnRelease))
                    SettingsToggle(state.text("数字 1–9 直接打开窗口", "Number keys 1–9 open windows"),
                        detail: state.text("仅搜索框为空、没有输入法组字时生效。", "Only while the search is empty and no IME text is being composed."),
                        isOn: state.binding(\.switcherNumberKeys))
                }
                ShortcutSection(actions: [.switcher, .switcherApp, .switcherSearch], coordinator: coordinator, state: state)
                SettingsSection(state.text("键盘操作", "Keyboard navigation")) {
                    SettingsNote(.info, state.text("Tab / Shift-Tab 顺序切换；上下键按行选择；回车打开，Esc 退出；⌘F 聚焦搜索；⌘W 或 ⌘D 关闭选中窗口。中文输入与粘贴使用原生文本框。", "Tab / Shift-Tab cycles; Up/Down moves by row; Return opens; Escape dismisses; ⌘F searches; ⌘W or ⌘D closes the selected window. Search supports native text input and paste."))
                }
            default:
                SettingsSection(
                    state.text("窗口列表", "Window list"),
                    footer: state.text("按最近使用顺序排列，按一次即可回到刚离开的窗口。", "Ordered by recency so a single press returns to the window you just left.")
                ) {
                    SettingsRow(
                        state.text("居中切换浮层", "Centered switcher overlay"),
                        help: state.text("打开后可用方向键或 Tab 选择窗口，直接打字搜索，回车立即激活。", "Use arrow keys or Tab to select, type to search, and press Return to activate.")
                    ) {
                        Button(state.text("打开窗口切换器", "Open Switcher")) { coordinator.showSwitcher() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
                ShortcutSection(actions: [.switcher, .switcherApp, .switcherSearch], coordinator: coordinator, state: state)
            }
        }
    }
}

// MARK: - 窗口布局

struct LayoutSettingsView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    let page: String

    var body: some View {
        SettingsForm {
            switch page {
            case "snap":
                SettingsSection(
                    state.text("拖动到屏幕边缘吸附", "Drag to screen edges"),
                    footer: state.text("左右边缘分半屏，顶部最大化，四角四分之一屏；松手前拖回中央即可取消。", "Left/right edges tile halves, top maximizes, corners tile quarters. Drag back to the center before releasing to cancel.")
                ) {
                    SettingsToggle(state.text("启用拖动边缘吸附", "Snap windows when dragged to screen edges"), isOn: state.binding(\.snapOnDrag))
                    SettingsToggle(
                        state.text("仅在按住 Option 键时吸附", "Only snap while holding Option (⌥)"),
                        isOn: state.binding(\.snapRequiresOption)
                    )
                    .disabled(!state.preferences.snapOnDrag)
                }
            case "titlebar":
                SettingsSection(
                    state.text("标题栏双击", "Title bar double-click"),
                    footer: state.text("铺满菜单栏、系统 Dock 与应用栏之外的可用区域；再次双击恢复原尺寸。标签页、搜索框和工具栏按钮保持原行为。", "Fills the work area between the menu bar, system Dock and app bar. Double-click again to restore. Tabs, search fields and toolbar buttons keep their normal behavior.")
                ) {
                    SettingsToggle(state.text("双击标题栏铺满可用区域", "Double-click title bar to zoom"), isOn: state.binding(\.titlebarDoubleClickZoom))
                    if state.preferences.titlebarDoubleClickZoom {
                        if state.titlebarZoomRunning {
                            SettingsNote(.success, state.text("标题栏双击已就绪", "Title bar double-click is active"))
                        } else {
                            SettingsNote(.warning, state.text("尚未生效，请检查辅助功能权限。", "Not active yet. Check Accessibility access."), actionTitle: state.text("权限中心", "Permissions")) {
                                coordinator.showPermissions()
                            }
                        }
                    }
                }
            default:
                SettingsSection(
                    state.text("整理窗口", "Arrange a window"),
                    footer: state.text("点一块区域即可。设置开着时，整理的是你刚才正在用的窗口，不用先切回去。快捷键仍作用于当前最前面的窗口。", "Click a zone. While settings is open, this arranges the window you were just using. Shortcuts still act on the frontmost window.")
                ) {
                    LayoutZoneBoard(state: state) { coordinator.windows.placeOnFront($0) }
                    SettingsSlider(state.text("窗口间距", "Window gap"), value: state.binding(\.layoutGap), in: 0...24) {
                        "\(Int($0)) pt"
                    }
                    SettingsNote(.info, state.text("把窗口拖到屏幕边缘，松手后会贴到对应的区域。", "Drag a window to a screen edge and release to tile it there."), actionTitle: state.text("边缘吸附", "Edge snapping")) {
                        coordinator.selectPage("snap", in: .layout)
                    }
                }
                ShortcutSection(actions: [.tileLeft, .tileRight, .tileMaximize, .tileCenter, .tileRestore], coordinator: coordinator, state: state)
            }
        }
    }
}

/// The layout page used to be seventeen text buttons in a wrapping grid. The zone
/// itself is the control: the filled part of the little screen is where the window goes.
private struct LayoutZoneBoard: View {
    @ObservedObject var state: HubState
    let arrange: (HubCore.WindowPlacement) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            band(state.text("半屏", "Halves"), [.left, .right, .top, .bottom])
            band(state.text("四角", "Quarters"), [.topLeft, .topRight, .bottomLeft, .bottomRight])
            band(state.text("三分之一", "Thirds"), [.leftThird, .middleThird, .rightThird])
            band(state.text("整窗", "Window"), [.maximize, .center, .restore])
            band(state.text("显示器", "Displays"), [.previousScreen, .nextScreen])
        }
        .settingsRowPadding()
    }

    private func band(_ title: String, _ placements: [HubCore.WindowPlacement]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(SettingsStyle.detail)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(placements) { placement in
                    Button { arrange(placement) } label: {
                        VStack(spacing: 5) {
                            LayoutGlyph(placement: placement)
                            Text(placement.title(english: state.english))
                                .font(.system(size: 11))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help(placement.title(english: state.english))
                }
            }
        }
    }
}

/// A screen outline with the destination filled. Coordinates are top-left, matching the control.
private struct LayoutGlyph: View {
    let placement: HubCore.WindowPlacement

    var body: some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(Color.primary.opacity(0.05))
            .overlay {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.38), lineWidth: 1)
            }
            .overlay(alignment: .topLeading) {
                GeometryReader { geo in
                    let zone = Self.zone(placement)
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Color.accentColor.opacity(0.88))
                        .frame(width: max(5, geo.size.width * zone.width),
                               height: max(5, geo.size.height * zone.height))
                        .offset(x: geo.size.width * zone.minX, y: geo.size.height * zone.minY)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .frame(width: 44, height: 28)
            .accessibilityHidden(true)
    }

    private static func zone(_ placement: HubCore.WindowPlacement) -> CGRect {
        switch placement {
        case .left: return CGRect(x: 0, y: 0, width: 0.5, height: 1)
        case .right: return CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        case .top: return CGRect(x: 0, y: 0, width: 1, height: 0.5)
        case .bottom: return CGRect(x: 0, y: 0.5, width: 1, height: 0.5)
        case .topLeft: return CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
        case .topRight: return CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        case .bottomLeft: return CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5)
        case .bottomRight: return CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        case .leftThird: return CGRect(x: 0, y: 0, width: 1.0 / 3, height: 1)
        case .middleThird: return CGRect(x: 1.0 / 3, y: 0, width: 1.0 / 3, height: 1)
        case .rightThird: return CGRect(x: 2.0 / 3, y: 0, width: 1.0 / 3, height: 1)
        case .maximize: return CGRect(x: 0.04, y: 0.06, width: 0.92, height: 0.88)
        case .center: return CGRect(x: 0.22, y: 0.22, width: 0.56, height: 0.56)
        case .restore: return CGRect(x: 0.12, y: 0.28, width: 0.48, height: 0.48)
        case .previousScreen: return CGRect(x: 0, y: 0.18, width: 0.46, height: 0.64)
        case .nextScreen: return CGRect(x: 0.54, y: 0.18, width: 0.46, height: 0.64)
        }
    }
}

// MARK: - 截图

struct CaptureSettingsView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    let page: String
    @ObservedObject private var service: CaptureService

    init(coordinator: HubCoordinator, state: HubState, page: String) {
        self.coordinator = coordinator; self.state = state; self.page = page
        self._service = ObservedObject(wrappedValue: coordinator.capture)
    }

    var body: some View {
        SettingsForm {
            switch page {
            case "recognition": recognitionSettings
            case "history": historySettings
            default: captureSettings
            }
        }
    }

    private var captureSettings: some View {
        Group {
            SettingsSection(
                state.text("开始截图", "Take a screenshot"),
                footer: state.text("选区后可直接标注、识字、翻译、贴图或发起滚动长截图；回车完成并复制，Esc 取消。", "Select a region to annotate, recognize text, translate, pin, or capture scrolling content. Press Return to copy and finish, Esc to cancel.")
            ) {
                SettingsRow(
                    state.text("截图模式", "Capture mode"),
                    help: state.text("单击可直接选中光标下的窗口；拖动边角或使用方向键（配合 ⇧ / ⌥）微调选区。", "Click to select a window under the pointer; drag handles or use arrow keys (with ⇧ / ⌥) to fine-tune the selection.")
                ) {
                    HStack(spacing: 6) {
                        if service.busy { ProgressView().controlSize(.small) }
                        Button(state.text("区域截图", "Area")) { service.capture(.area) }
                            .buttonStyle(.borderedProminent)
                        Button(state.text("窗口截图", "Window")) { service.capture(.window) }
                        Button(state.text("整屏截图", "Display")) { service.capture(.screen) }
                    }
                    .controlSize(.small)
                    .disabled(service.busy)
                }
            }

            SettingsSection(
                state.text("图片输出与历史", "Output & history"),
                footer: state.text("历史图片在后台异步编码写入；关闭本地历史后仍可复制到剪贴板或手动另存为。", "History images are encoded in the background. When off, you can still copy to the clipboard or save manually.")
            ) {
                SettingsRow(state.text("保存格式", "Image format")) {
                    Picker(state.text("保存格式", "Save format"), selection: state.binding(\.captureFormat)) {
                        ForEach(CaptureImageFormat.allCases) { format in
                            Text(format.title(english: state.english)).tag(format)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                if state.preferences.captureFormat == .jpeg {
                    SettingsSlider(state.text("JPEG 质量", "JPEG quality"), value: state.binding(\.captureJPEGQuality), in: 0.3...1.0) {
                        "\(Int($0 * 100))%"
                    }
                }
                SettingsToggle(
                    state.text("完成截图后保存到本地历史", "Save completed captures to local history"),
                    isOn: state.binding(\.captureSaveHistory)
                )
            }

            ShortcutSection(actions: [.captureArea, .captureWindow, .captureScreen], coordinator: coordinator, state: state)
        }
    }

    private var recognitionSettings: some View {
        Group {
            SettingsSection(
                state.text("文字识别与翻译", "Text recognition & translation"),
                footer: state.text("自动模式会将中文译为英语，其他语言译为简体中文。修改将在新打开的识字与翻译窗口生效。", "Automatic mode translates Chinese into English and other languages into Simplified Chinese. Applies to newly opened result windows.")
            ) {
                SettingsRow(
                    state.text("默认翻译目标", "Default translation target"),
                    help: state.text("每个识字结果窗口顶部仍可单独切换当前窗口的目标语言，不会覆盖此处的默认设置。", "Each recognition window can still switch its target language independently without overwriting this default.")
                ) {
                    Picker(state.text("默认翻译目标", "Default translation target"), selection: state.binding(\.captureTranslationTarget)) {
                        Text(state.text("自动（中英互译）", "Automatic (Chinese ↔ English)")).tag("auto")
                        ForEach(OCRTranslationTarget.allCases) { target in
                            Text(target.title(english: state.english)).tag(target.rawValue)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                SettingsNote(
                    .info,
                    state.text("OCR 在本机离线完成；翻译使用 macOS 系统语言包，首次使用新语种时可能提示下载。", "OCR runs offline on-device. Translation uses macOS system language packs and may prompt to download a new language pair on first use.")
                )
            }

            SettingsSection(state.text("使用方式", "How to use")) {
                SettingsRow(
                    state.text("截图工具条识字 / 翻译", "Recognize or translate from capture toolbar"),
                    detail: state.text("框选后点击工具条上的「识字」或「翻译」，左侧对照原图，右侧编辑、复制或继续翻译。", "Click Recognize text or Translate in the capture toolbar to view the image alongside editable, copyable text.")
                ) {
                    Image(systemName: "text.viewfinder").foregroundStyle(.secondary)
                }
            }
        }
    }

    private var historySettings: some View {
        Group {
            SettingsSection(state.text("附加工具", "Tools")) {
                SettingsRow(state.text("图片与取色工具", "Image & color tools")) {
                    HStack(spacing: 6) {
                        Button(state.text("打开图片编辑…", "Edit image…")) { service.importImage() }
                        Button(state.text("屏幕取色", "Pick color")) { service.pickColor() }
                        Button(state.text("打开截图文件夹", "Open folder")) {
                            let folder = state.directory.appendingPathComponent("Captures")
                            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(folder)
                        }
                    }
                    .controlSize(.small)
                }
            }

            ShortcutSection(actions: [.pickColor], coordinator: coordinator, state: state)

            SettingsSection(
                state.text("最近截图", "Recent captures"),
                accessory: {
                    if !state.captures.isEmpty {
                        Text(state.text("最近 \(min(state.captures.count, 12)) 张", "Latest \(min(state.captures.count, 12))"))
                            .font(SettingsStyle.detail)
                            .foregroundStyle(.secondary)
                    }
                }
            ) {
                if state.captures.isEmpty {
                    SettingsNote(.info, state.text("暂无本地截图。开启「完成截图后保存到本地历史」后，新截图会显示在这里。", "No local captures yet. Turn on local history saving to see new captures here."))
                } else {
                    ForEach(Array(state.captures.prefix(12)), id: \.self) { url in
                        HStack(spacing: 10) {
                            AsyncFileImage(url: url, thumbnail: true)
                                .frame(width: 48, height: 32)
                                .clipShape(.rect(cornerRadius: 4))
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                            Text(url.lastPathComponent)
                                .font(.system(size: 12))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            HStack(spacing: 4) {
                                Button(state.text("编辑", "Edit")) { service.edit(url) }
                                Button(state.text("识字", "OCR")) { recognize(url) }
                                Button(state.text("翻译", "Translate")) { recognize(url, mode: .translate) }
                                Button(state.text("二维码", "QR")) { recognize(url, qr: true) }
                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                } label: {
                                    Image(systemName: "folder")
                                }
                                .buttonStyle(.borderless)
                                .help(state.text("在访达中显示", "Show in Finder"))
                            }
                            .controlSize(.small)
                        }
                        .settingsRowPadding(compact: true)
                    }
                }
            }
        }
    }

    private func recognize(_ url: URL, qr: Bool = false, mode: OCRResultMode = .recognize) {
        if let image = NSImage(contentsOf: url) { service.recognize(image, qr: qr, mode: mode) }
    }
}

// MARK: - 录屏

struct RecorderSettingsView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    let page: String
    @ObservedObject private var recorder: ScreenRecorder
    @ObservedObject private var permissions: PermissionCenter
    @State private var microphones: [ScreenRecorder.Microphone] = []

    init(coordinator: HubCoordinator, state: HubState, page: String) {
        self.coordinator = coordinator; self.state = state; self.page = page
        self._recorder = ObservedObject(wrappedValue: coordinator.recorder)
        self._permissions = ObservedObject(wrappedValue: PermissionCenter.shared)
    }

    private var active: Bool { recorder.phase != .idle }

    var body: some View {
        SettingsForm {
            switch page {
            case "video": videoSettings
            case "audio": audioSettings
            default: recordingSettings
            }
        }
    }

    private var recordingSettings: some View {
        Group {
            SettingsSection(
                state.text("录制控制", "Recording controls"),
                footer: state.text("录制时显示绿色范围框（暂停变为橙色虚线）与悬浮控制条；二者均不会写入成片。", "A green border (orange dashed while paused) and floating control strip appear during recording; neither is included in the output.")
            ) {
                SettingsRow(
                    statusTitle,
                    detail: recorderStatusDetail,
                    help: state.text("点击「选择录制范围」进入自有覆盖层，可框选区域、点选窗口或整屏。录制结束后自动打开预览与裁剪窗口。", "Choose an area, window or display in the overlay. When stopped, a preview window opens for playback, trimming and export.")
                ) {
                    HStack(spacing: 6) {
                        Button(startTitle) {
                            if recorder.phase == .selecting || recorder.phase == .countdown || recorder.phase == .preparing {
                                recorder.discard()
                            } else if active {
                                recorder.stop()
                            } else {
                                recorder.start()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(recorder.phase == .finishing)

                        if recorder.phase == .selecting || recorder.phase == .countdown {
                            Button(state.text("取消", "Cancel")) { recorder.discard() }
                        }
                        if recorder.phase == .recording || recorder.phase == .paused {
                            Button(recorder.phase == .paused ? state.text("继续", "Resume") : state.text("暂停", "Pause")) {
                                recorder.togglePause()
                            }
                            Button(state.text("放弃", "Discard"), role: .destructive) { recorder.discard() }
                        }
                    }
                    .controlSize(.small)
                }

                SettingsRow(state.text("录制文件夹", "Recordings folder")) {
                    Button(state.text("打开录制文件夹", "Open recordings")) {
                        let folder = state.directory.appendingPathComponent("Recordings")
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(folder)
                    }
                    .controlSize(.small)
                }
            }

            SettingsSection(state.text("开始与时长限制", "Start & limits")) {
                SettingsRow(state.text("开始倒计时", "Countdown")) {
                    Picker(state.text("倒计时", "Countdown"), selection: state.binding(\.recordCountdown)) {
                        Text(state.text("无", "Off")).tag(0)
                        Text("3 s").tag(3)
                        Text("5 s").tag(5)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                SettingsRow(state.text("最长录制时间", "Maximum duration")) {
                    Stepper(value: state.binding(\.recordMaxMinutes), in: 1...240) {
                        Text("\(state.preferences.recordMaxMinutes) \(state.text("分钟", "min"))")
                            .font(.system(size: 12).monospacedDigit())
                    }
                }
            }
            .disabled(active)

            ShortcutSection(actions: [.recordToggle], coordinator: coordinator, state: state)
        }
    }

    private var videoSettings: some View {
        SettingsSection(
            state.text("画面与输出格式", "Video & format"),
            footer: state.text("MP4 使用 H.264 编码；GIF 不含音轨，并按质量档限制宽度与帧率以控制体积。更改将在下一次录制生效。", "MP4 uses H.264 encoding. GIF has no audio and caps width and frame rate to keep file size reasonable. Changes apply to the next recording.")
        ) {
            SettingsRow(state.text("输出格式", "Container format")) {
                Picker(state.text("格式", "Format"), selection: state.binding(\.recordFormat)) {
                    ForEach(RecordingContainer.allCases) { format in Text(format.title).tag(format) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            SettingsRow(state.text("分辨率", "Resolution")) {
                Picker(state.text("分辨率", "Resolution"), selection: state.binding(\.recordResolution)) {
                    ForEach(RecordingResolution.allCases) { resolution in
                        Text(resolution.title(english: state.english)).tag(resolution)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            SettingsRow(state.text("帧率", "Frame rate")) {
                Picker(state.text("帧率", "Frame rate"), selection: state.binding(\.recordFPS)) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            SettingsRow(state.text("画质", "Quality")) {
                Picker(state.text("质量", "Quality"), selection: state.binding(\.recordQuality)) {
                    ForEach(RecordingQuality.allCases) { quality in
                        Text(quality.title(english: state.english)).tag(quality)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        .disabled(active)
    }

    private var audioSettings: some View {
        Group {
            SettingsSection(
                state.text("音频轨道", "Audio tracks"),
                footer: state.preferences.recordFormat == .gif
                    ? state.text("当前输出格式为 GIF（不含声音）。以上声音配置已保留，切换回 MP4 时自动生效。", "Current format is GIF (no audio). Audio settings are preserved and take effect when recording MP4.")
                    : state.text("系统声音与麦克风分别写入音轨，更改将在下一次录制生效。", "System audio and microphone are recorded on separate tracks. Changes apply to the next recording.")
            ) {
                SettingsToggle(state.text("录制系统音频", "Record system audio"), isOn: state.binding(\.recordSystemAudio))
                SettingsToggle(state.text("录制麦克风", "Record microphone"), isOn: state.binding(\.recordMicrophone))
                if state.preferences.recordMicrophone {
                    SettingsRow(state.text("麦克风设备", "Microphone device")) {
                        Picker(state.text("麦克风设备", "Microphone"), selection: state.binding(\.recordMicrophoneDeviceID)) {
                            Text(state.text("系统默认", "System default")).tag("")
                            if !state.preferences.recordMicrophoneDeviceID.isEmpty,
                               !microphones.contains(where: { $0.id == state.preferences.recordMicrophoneDeviceID }) {
                                Text(state.text("设备不可用（使用系统默认）", "Unavailable (using system default)"))
                                    .tag(state.preferences.recordMicrophoneDeviceID)
                            }
                            ForEach(microphones) { mic in Text(mic.name).tag(mic.id) }
                        }
                        .labelsHidden()
                        .frame(width: 210)
                    }
                    PermissionNote(.microphone, coordinator: coordinator, state: state)
                }
            }
            .disabled(active)

            SettingsSection(state.text("鼠标指针", "Pointer & clicks")) {
                SettingsToggle(state.text("显示鼠标指针", "Show mouse pointer"), isOn: state.binding(\.recordCursor))
                SettingsToggle(state.text("显示鼠标点击效果", "Highlight mouse clicks"), isOn: state.binding(\.recordMouseClicks))
            }
            .disabled(active)
        }
        .onAppear { reloadMicrophones() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in reloadMicrophones() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in reloadMicrophones() }
    }

    private func reloadMicrophones() {
        microphones = ScreenRecorder.microphones()
    }

    private var recorderStatusDetail: String? {
        if recorder.phase == .recording {
            let frames = "\(recorder.writtenFrames) \(state.text("帧已写入", "frames")) · \(Int(recorder.outputFrameSize.width))×\(Int(recorder.outputFrameSize.height))"
            if let message = recorder.statusMessage, !message.isEmpty { return message + " · " + frames }
            return frames
        }
        return recorder.statusMessage
    }

    private var startTitle: String {
        switch recorder.phase {
        case .idle: return state.text("选择录制范围", "Choose recording range")
        case .selecting: return state.text("取消选择", "Cancel selection")
        case .countdown: return state.text("取消倒计时", "Cancel countdown")
        case .preparing: return state.text("取消开始", "Cancel start")
        case .recording, .paused: return state.text("停止并保存", "Stop & save")
        case .finishing: return state.text("正在保存…", "Saving…")
        }
    }

    private var statusTitle: String {
        switch recorder.phase {
        case .idle: return state.text("准备就绪，选择区域、窗口或整屏开始", "Ready — choose an area, window or display")
        case .selecting: return state.text("正在选择录制范围", "Choosing recording range")
        case .countdown: return state.text("倒计时中", "Counting down")
        case .preparing: return state.text("正在启动录制", "Starting recording")
        case .recording: return state.text("正在录制", "Recording")
        case .paused: return state.text("已暂停", "Paused")
        case .finishing: return state.text("正在保存", "Saving")
        }
    }
}

// MARK: - 右键与文件

struct FilesSettingsView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    let page: String

    var body: some View {
        SettingsForm {
            switch page {
            case "templates":
                SettingsSection(
                    state.text("「新建文件」菜单项", "New file menu templates"),
                    footer: state.text("勾选的文件类型会按目录顺序出现在 Finder 右键「新建文件」子菜单中，并自动写入模板初始内容。", "Checked types appear in the Finder New file submenu in catalog order with starter content.")
                ) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 8)], alignment: .leading, spacing: 8) {
                        ForEach(FileTemplateCatalog.all) { template in
                            Toggle(isOn: Binding(
                                get: { state.preferences.usesFileTemplate(template.id) },
                                set: { on in state.update { $0.setFileTemplate(template.id, enabled: on) } }
                            )) {
                                Label(template.title(english: state.english) + " (.\(template.id))", systemImage: template.symbol)
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                    .settingsRowPadding()
                }
            case "archive":
                ArchivePane(service: coordinator.archives, state: state)
            default:
                FilePane(
                    service: coordinator.files,
                    state: state,
                    extract: { url in coordinator.archives.fromContextMenu(url, chooseDestination: false) }
                )
            }
        }
    }
}

// MARK: - 鼠标与滚动

struct MouseSettingsView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    let page: String

    var body: some View {
        SettingsForm {
            PermissionNote(.accessibility, coordinator: coordinator, state: state)
            SettingsSection(
                state.text("滚轮方向与平滑", "Wheel direction & smoothing"),
                footer: state.text("仅作用于物理鼠标滚轮，触控板连续滚动保持原样。Shift 横向滚动，Option 临时绕过平滑，Command 透传原事件。", "Applies only to physical mouse wheels; continuous trackpad scrolling is untouched. Shift scrolls horizontally, Option bypasses smoothing, Command passes events through.")
            ) {
                SettingsToggle(state.text("平滑滚动", "Smooth scrolling"), isOn: state.binding(\.smoothScroll))
                SettingsToggle(state.text("反转鼠标滚轮方向", "Reverse mouse wheel direction"), isOn: state.binding(\.reverseScroll))
                SettingsSlider(state.text("滚动速度", "Scroll speed"), value: state.binding(\.scrollSpeed), in: 0.25...3.0) {
                    String(format: "%.2f×", $0)
                }
                SettingsSlider(state.text("缓动时长", "Smoothing duration"), value: state.binding(\.scrollDuration), in: 0.05...0.40) {
                    String(format: "%.0f ms", $0 * 1000)
                }
            }

            SettingsSection(
                state.text("排除的应用", "Excluded applications"),
                footer: state.text("每行填写一个 Bundle ID。若同时使用 Mos 等滚动工具，建议关闭重叠的滚动增强。", "Enter one bundle identifier per line. Disable overlapping scroll tools such as Mos when using this module.")
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(state.text("暂停增强的 Bundle ID（每行一个）", "Bundle IDs to bypass (one per line)"))
                        .font(SettingsStyle.detail)
                        .foregroundStyle(.secondary)
                    TextEditor(text: Binding(
                        get: { state.preferences.excludedApps.joined(separator: "\n") },
                        set: { value in
                            state.update {
                                $0.excludedApps = value.split(whereSeparator: \.isNewline)
                                    .map { $0.trimmingCharacters(in: .whitespaces) }
                                    .filter { !$0.isEmpty }
                            }
                        }
                    ))
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(height: 84)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                }
                .settingsRowPadding()
            }
        }
    }
}

// MARK: - 暂存架

struct ShelfSettingsView: View {
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    let page: String

    var body: some View {
        SettingsForm {
            SettingsSection(
                state.text("暂存架浮层", "Shelf panel"),
                footer: state.text("默认仅记录文件引用，不占用额外空间；打开「复制而非引用」后，拖入的文件会拷贝到暂存架目录中长期保留。", "By default the shelf stores file references without taking extra disk space. Turn on Copy instead of referencing to copy dropped files into the shelf folder.")
            ) {
                SettingsRow(state.text("屏幕右侧暂存架", "Right-edge file shelf")) {
                    Button(state.text("显示 / 隐藏暂存架", "Toggle Shelf")) { coordinator.shelfPanel.toggle() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                SettingsToggle(
                    state.text("复制而非引用", "Copy instead of referencing"),
                    detail: state.text("原文件移动或删除后仍可使用", "Files remain available if the original is moved"),
                    isOn: state.binding(\.shelfCopiesFiles)
                )
                SettingsRow(state.text("当前暂存条目", "Parked items")) {
                    HStack(spacing: 8) {
                        Text(state.text("\(coordinator.shelf.items.count) 项", "\(coordinator.shelf.items.count) items"))
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button(state.text("清理失效条目", "Remove missing")) { coordinator.shelf.prune() }
                            .controlSize(.small)
                            .disabled(coordinator.shelf.items.isEmpty)
                    }
                }
                SettingsRow(state.text("存储目录", "Storage folder")) {
                    HStack(spacing: 8) {
                        Text(coordinator.shelf.shelfFolder.path)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 260, alignment: .trailing)
                            .textSelection(.enabled)
                        Button {
                            try? FileManager.default.createDirectory(at: coordinator.shelf.shelfFolder, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(coordinator.shelf.shelfFolder)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .controlSize(.small)
                    }
                }
            }

            ShortcutSection(actions: [.toggleShelf], coordinator: coordinator, state: state)
        }
    }
}

/// The files page's picker and actions.
struct FilePane: View {
    @ObservedObject var service: FileService
    @ObservedObject var state: HubState
    var extract: (URL) -> Void

    var body: some View {
        SettingsForm {
            SettingsSection(
                state.text("桌面与访达文件操作", "Finder & desktop file actions"),
                footer: state.text("在访达或桌面右键「Wisp」菜单中可直接执行新建文件、打开终端、复制路径及复制/移动操作。", "Use the Wisp submenu in Finder or on the desktop to create files, open Terminal, copy paths, and copy or move items.")
            ) {
                SettingsRow(
                    state.text("当前工作目录", "Working directory"),
                    detail: service.folder?.path ?? state.text("尚未选择文件或目录", "No file or folder selected")
                ) {
                    HStack(spacing: 6) {
                        Button(state.text("选择文件或目录…", "Choose…")) { service.choose() }
                        Button(state.text("打开终端", "Open Terminal")) { service.openTerminal() }
                            .disabled(service.folder == nil)
                    }
                    .controlSize(.small)
                }

                if !service.selection.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(service.selection.prefix(6)), id: \.self) { url in
                            Label(url.lastPathComponent, systemImage: url.hasDirectoryPath ? "folder" : "doc")
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                        }
                    }
                    .settingsRowPadding(compact: true)
                }

                SettingsActions {
                    Button(state.text("复制路径", "Copy paths")) { service.copyPaths() }
                    Button(state.text("复制文件名", "Copy names")) { service.copyPaths(namesOnly: true) }
                    Button(state.text("复制到…", "Copy to…")) { service.transfer(move: false) }
                    Button(state.text("移动到…", "Move to…")) { service.transfer(move: true) }
                    Button(state.text("解压所选压缩包", "Extract archive")) {
                        if let url = service.selection.first { extract(url) }
                    }
                    .disabled(service.selection.count != 1 || service.busy)
                    if service.busy { ProgressView().controlSize(.small) }
                }
                .disabled(service.selection.isEmpty || service.busy)
                .controlSize(.small)
            }

            SettingsSection(state.text("在所选目录快速新建", "Quick create in selected folder")) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 6)], spacing: 6) {
                    ForEach(state.preferences.enabledFileTemplates) { template in
                        Button { service.createFile(templateID: template.id) } label: {
                            Label(template.title(english: state.english), systemImage: template.symbol)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(service.folder == nil)
                    }
                }
                .settingsRowPadding()
            }
        }
    }
}

// MARK: - 页面级提示

/// The note a module shows above all of its groups: a permission it cannot work without, or a
/// recording in progress.
///
/// It lives here rather than inside each group's view because a module is one page now —
/// several groups render the same view, so a note kept inside it would repeat up to six times
/// on the page.
struct ModulePrelude: View {
    let module: HubModule
    let coordinator: HubCoordinator
    @ObservedObject var state: HubState
    @ObservedObject private var recorder: ScreenRecorder
    @ObservedObject private var permissions = PermissionCenter.shared

    init(module: HubModule, coordinator: HubCoordinator, state: HubState) {
        self.module = module
        self.coordinator = coordinator
        self.state = state
        _recorder = ObservedObject(wrappedValue: coordinator.recorder)
    }

    var body: some View {
        switch module {
        case .switcher, .layout:
            PermissionNote(.accessibility, coordinator: coordinator, state: state)
        case .capture:
            PermissionNote(.screen, coordinator: coordinator, state: state)
        case .files:
            PermissionNote(.finder, coordinator: coordinator, state: state)
        case .recorder:
            // Two independent statements, not a VStack: when neither applies the group must
            // contribute no view at all, or the page would gain an empty 26 pt gap.
            if !permissions.screen {
                SettingsBanner(
                    .warning,
                    state.text("屏幕录制权限未开启，请先授权后再开始录制。", "Screen Recording access is off. Authorize it before recording."),
                    actionTitle: state.text("权限中心", "Permissions")
                ) {
                    coordinator.showPermissions()
                }
            }
            if recorder.phase != .idle {
                SettingsBanner(
                    .locked,
                    state.text("录制进行中，画面、声音与开始选项将在本次录制结束后恢复编辑。", "Recording in progress. Video, audio and start options unlock when this recording ends.")
                )
            }
        default:
            EmptyView()
        }
    }
}
