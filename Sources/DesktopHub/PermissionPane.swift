import SwiftUI
import AVFoundation
import HubCore

struct PermissionPane: View {
    @ObservedObject var center: PermissionCenter
    @ObservedObject var state: HubState

    var body: some View {
        SettingsForm {
            SettingsSection(
                state.text("授权状态", "Authorization status"),
                accessory: {
                    HStack(spacing: 8) {
                        if center.checking { ProgressView().controlSize(.small) }
                        if let checked = center.checkedAt {
                            Text(checked, style: .time)
                                .font(SettingsStyle.detail)
                                .foregroundStyle(.secondary)
                        }
                        Button(state.text("重新检测", "Check again")) {
                            center.refresh(kinds: Set(OnboardingPermissionKind.allCases))
                        }
                        .disabled(center.checking)
                        Button(state.text("一键引导授权", "Authorize Next")) { center.authorizeNext() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            ) {
                permissionRow(
                    kind: .accessibility,
                    title: state.text("辅助功能（设备控制与窗口访问）", "Accessibility (Window & Input Control)"),
                    detail: state.text("窗口切换、窗口布局、标题栏双击与鼠标滚动共用。", "Used by window switching, window layout, title-bar zoom and mouse scrolling.")
                )

                permissionRow(
                    kind: .screenRecording,
                    title: state.text("屏幕与系统音频录制", "Screen & System Audio Recording"),
                    detail: state.text("区域/窗口截图、窗口缩略图预览与屏幕录制共用。", "Used by screen capture, window thumbnails and screen recording.")
                )

                permissionRow(
                    kind: .microphone,
                    title: state.text("麦克风（可选）", "Microphone (Optional)"),
                    detail: state.text("仅在录屏开启麦克风音轨时需要。", "Only needed when recording microphone audio.")
                )

                permissionRow(
                    kind: .fullDiskAccess,
                    title: state.text("完全磁盘访问（可选）", "Full Disk Access (Optional)"),
                    detail: state.text("仅用于读取废纸篓是否为空；未授权时废纸篓图标显示问号。", "Only used to check whether the Trash is empty; without it the Trash tile shows a question mark.")
                )

                permissionRow(
                    kind: .finderExtension,
                    title: state.text("访达扩展（可选）", "Finder Extension (Optional)"),
                    detail: state.text("启用访达与桌面右键的「Wisp」菜单。", "Enables the Wisp context menu in Finder and on the desktop.")
                )
            }

            if !center.accessibility || !center.screen || center.needsRestart || center.canOfferRestartHint(for: .accessibility) || center.canOfferRestartHint(for: .screenRecording) {
                SettingsSection(
                    state.text("权限排障", "Troubleshooting"),
                    footer: center.repairMessage
                ) {
                    SettingsRow(
                        state.text("系统开关已开启但仍显示未授权？", "System toggle on but still not active?"),
                        detail: state.recording || state.recordingBusy
                            ? state.text("请先停止当前录制，再重启或修复权限。", "Stop the active recording before restarting or repairing grants.")
                            : state.text("可先重启应用以重新读取进程权限，或清理旧签名的残留授权记录后重新授权。", "Restart the app to re-read process grants, or clear stale TCC entries and authorize again.")
                    ) {
                        HStack(spacing: 6) {
                            Button(state.text("重启并检测", "Restart & recheck")) { center.restart() }
                            Button(state.text("修复旧授权…", "Repair grants…")) { center.repairLegacyGrants(english: state.english) }
                        }
                        .controlSize(.small)
                        .disabled(state.recording || state.recordingBusy)
                    }
                }
            }

            SettingsSection(state.text("当前应用包位置", "Application bundle")) {
                SettingsRow(state.text("应用路径", "Bundle path"), detail: Bundle.main.bundleURL.path) {
                    Button(state.text("在访达中显示", "Show in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }
                    .controlSize(.small)
                }
            }

            if !state.shortcutProblems().isEmpty {
                SettingsSection(state.text("快捷键冲突", "Shortcut conflicts")) {
                    ForEach(state.shortcutProblems()) { conflict in
                        SettingsNote(.warning, conflict.message(english: state.english))
                    }
                }
            }
        }
        .onAppear {
            center.refresh(kinds: Set(OnboardingPermissionKind.allCases))
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            center.refresh(kinds: Set(OnboardingPermissionKind.allCases))
        }
    }

    private func permissionRow(kind: OnboardingPermissionKind, title: String, detail: String) -> some View {
        let status = center.status(for: kind)
        let combinedDetail: String
        if let guidance = status.guidance(for: kind, english: state.english) {
            combinedDetail = detail + " " + guidance
        } else {
            combinedDetail = detail
        }
        return SettingsRow(title, detail: combinedDetail) {
            HStack(spacing: 8) {
                statusLabel(status)
                actionButton(for: kind, status: status)
            }
        }
    }

    private func statusLabel(_ status: OnboardingPermissionStatus) -> some View {
        let (symbol, color): (String, Color) = {
            switch status {
            case .checking: return ("ellipsis.circle", .secondary)
            case .granted: return ("checkmark.circle.fill", SettingsStyle.brand)
            case .notGranted: return ("circle.dashed", .secondary)
            case .denied: return ("xmark.circle.fill", .orange)
            case .restricted: return ("lock.circle.fill", .orange)
            case .needsRestart: return ("arrow.clockwise.circle.fill", .orange)
            case .probeError: return ("exclamationmark.triangle.fill", .red)
            }
        }()
        return Label(status.label(english: state.english), systemImage: symbol)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(color)
    }

    @ViewBuilder
    private func actionButton(for kind: OnboardingPermissionKind, status: OnboardingPermissionStatus) -> some View {
        switch status {
        case .granted:
            EmptyView()
        case .checking:
            ProgressView().controlSize(.small)
        case .denied:
            Button(state.text("前往系统设置", "System Settings")) {
                center.openSystemSettings(for: kind)
            }
            .controlSize(.small)
        case .restricted:
            Button(state.text("查看设置", "Open Settings")) {
                center.openSystemSettings(for: kind)
            }
            .controlSize(.small)
        case .needsRestart:
            Button(state.text("重启并检测", "Restart & Recheck")) {
                center.restart()
            }
            .controlSize(.small)
        case .probeError:
            Button(state.text("重新检测", "Check again")) {
                center.refresh(kinds: [kind])
            }
            .controlSize(.small)
        case .notGranted:
            let label = kind == .finderExtension
                ? state.text("管理扩展", "Manage")
                : state.text("前往授权", "Authorize")
            Button(label) {
                center.request(kind)
            }
            .controlSize(.small)
        }
    }
}
