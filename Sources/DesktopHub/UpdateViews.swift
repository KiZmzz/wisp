import AppKit
import HubCore
import SwiftUI

// MARK: - Date & Byte Formatters

enum UpdateDisplayFormat {
    static func lastCheckString(_ date: Date?, english: Bool, now: Date = Date()) -> String {
        guard let date else {
            return english ? "Never checked" : "尚未检查"
        }
        let calendar = Calendar.current
        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: english ? "en_US_POSIX" : "zh_Hans_CN")
        timeFormatter.dateFormat = "HH:mm"
        let hhmm = timeFormatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) {
            return english ? "Today \(hhmm)" : "今天 \(hhmm)"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return english ? "Yesterday \(hhmm)" : "昨天 \(hhmm)"
        }
        let fullFormatter = DateFormatter()
        fullFormatter.locale = Locale(identifier: english ? "en_US_POSIX" : "zh_Hans_CN")
        fullFormatter.dateFormat = english ? "MMM d, HH:mm" : "M月d日 HH:mm"
        return fullFormatter.string(from: date)
    }

    static func byteSize(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }
}

// MARK: - Settings Overview Card (Zero Sidebar Bloat)

/// Native macOS System Settings grouped card embedded in Overview so users can check for
/// updates, inspect real bundle version & last check time, toggle daily background checks,
/// view release notes, and recover via GitHub manual download without bloating the sidebar.
struct SoftwareUpdateSettingsCard: View {
    @ObservedObject var service: UpdateService
    @ObservedObject var state: HubState
    let openUpdateWindow: () -> Void
    @State private var showingChangelogSheet = false

    private var english: Bool { state.english }

    var body: some View {
        SettingsSection(
            state.text("软件更新", "Software Update")
        ) {
            VStack(alignment: .leading, spacing: 0) {
                headerRow
                    .settingsRowPadding()

                if let blockerNotice = service.activeBlockersNotice {
                    Divider().padding(.leading, SettingsStyle.rowHorizontal)
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "clock.badge.exclamationmark")
                            .font(.system(size: 13))
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                        Text(blockerNotice)
                            .font(SettingsStyle.detail)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .settingsRowPadding()
                }

                Divider().padding(.leading, SettingsStyle.rowHorizontal)

                autoCheckRow
                    .settingsRowPadding()
            }
        }
        .sheet(isPresented: $showingChangelogSheet) {
            ReleaseNotesSheet(
                version: service.phase.activeRelease?.shortVersion ?? service.currentVersion.formatted(),
                notes: service.phase.activeRelease?.releaseNotes ?? service.lastKnownReleaseNotes ?? "",
                english: english
            )
        }
    }

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 36, height: 36)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("Wisp")
                            .font(.system(size: 14, weight: .semibold))
                        Text(state.text(
                            "当前版本 \(service.currentVersion.formatted(includeBuild: true))",
                            "Version \(service.currentVersion.formatted(includeBuild: true))"
                        ))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                    }

                    statusView

                    if service.isChannelOpen {
                        Text(state.text(
                            "上次检查时间  \(UpdateDisplayFormat.lastCheckString(service.lastCheckedAt, english: false))",
                            "Last checked  \(UpdateDisplayFormat.lastCheckString(service.lastCheckedAt, english: true))"
                        ))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                    }
                }

                Spacer(minLength: 8)

                trailingActions
            }

            if case .downloading(let release, let received, let expected) = service.phase {
                downloadInlineProgress(release: release, received: received, expected: expected)
            } else if case .extracting(_, let progress) = service.phase {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progress > 0 ? progress : nil)
                        .progressViewStyle(.linear)
                    Text(state.text("正在校验签名与完整性并准备安装包…", "Verifying signature and preparing update…"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var statusView: some View {
        switch service.phase {
        case .developmentPreview:
            Text(state.text(
                "当前为开发预览版本，暂未开放在线更新；正式版本发布后即可通过 Wisp 获取更新。",
                "Development preview build. Online updates will activate once official releases are published."
            ))
            .font(SettingsStyle.detail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        case .idle:
            Text(state.text(
                "可随时检查 Wisp 最新正式版本。",
                "Check for the latest official Wisp release at any time."
            ))
            .font(SettingsStyle.detail)
            .foregroundStyle(.secondary)

        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(state.text("正在检查更新…", "Checking for updates…"))
                    .font(SettingsStyle.detail)
                    .foregroundStyle(.secondary)
            }

        case .upToDate:
            Label(
                state.text("你的 Wisp 已是最新版本", "Your Wisp is up to date"),
                systemImage: "checkmark.circle.fill"
            )
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.green)

        case .available(let release):
            Label(
                state.text("发现新版本 Wisp \(release.shortVersion)", "Wisp \(release.shortVersion) is available"),
                systemImage: "arrow.down.circle.fill"
            )
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Color.accentColor)

        case .downloading(let release, _, _):
            Text(state.text("正在下载 Wisp \(release.shortVersion)…", "Downloading Wisp \(release.shortVersion)…"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.accentColor)

        case .extracting(let release, _):
            Text(state.text("正在校验并解压 Wisp \(release.shortVersion)…", "Verifying and preparing Wisp \(release.shortVersion)…"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.accentColor)

        case .readyToInstall(let release):
            Label(
                state.text("Wisp \(release.shortVersion) 已准备就绪，由你决定安装时机", "Wisp \(release.shortVersion) is ready to install"),
                systemImage: "sparkles"
            )
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.green)

        case .scheduledOnQuit(let release):
            Label(
                state.text("将在下次退出 Wisp 时自动安装 \(release.shortVersion)", "Wisp \(release.shortVersion) will install when you quit"),
                systemImage: "clock.arrow.circlepath"
            )
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Color.accentColor)

        case .installing(let release):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(state.text("正在准备重启并安装 Wisp \(release.shortVersion)…", "Preparing to restart and install Wisp \(release.shortVersion)…"))
                    .font(SettingsStyle.detail)
                    .foregroundStyle(.secondary)
            }

        case .failed(let category, _):
            Label(
                category.inlineSummary(english: english),
                systemImage: category.isSecurityWarning ? "exclamationmark.shield.fill" : "exclamationmark.triangle.fill"
            )
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(category.isSecurityWarning ? .red : .orange)
        }
    }

    @ViewBuilder
    private var trailingActions: some View {
        HStack(spacing: 8) {
            if let notes = service.phase.activeRelease?.releaseNotes ?? service.lastKnownReleaseNotes, !notes.isEmpty {
                Button(state.text("查看更新日志", "Release Notes")) {
                    showingChangelogSheet = true
                }
                .controlSize(.small)
            }

            switch service.phase {
            case .developmentPreview:
                Button(state.text("检查更新", "Check for Updates")) {
                    service.checkForUpdatesManually(presentWindow: true)
                }
                .controlSize(.small)

            case .checking, .downloading:
                Button(state.text("取消", "Cancel")) {
                    service.cancelActiveOperation()
                }
                .controlSize(.small)

            case .extracting, .installing:
                Button(state.text("查看进度", "Details")) {
                    openUpdateWindow()
                }
                .controlSize(.small)

            case .available:
                Button(state.text("查看详情", "View Update")) {
                    openUpdateWindow()
                }
                .controlSize(.small)
                Button(state.text("立即更新", "Update Now")) {
                    service.startDownloadAndInstall()
                    openUpdateWindow()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)

            case .readyToInstall:
                Button(state.text("退出时安装", "Install on Quit")) {
                    service.scheduleInstallOnQuit()
                }
                .controlSize(.small)
                Button(state.text("立即重启并安装", "Restart & Install")) {
                    _ = service.installAndRelaunchNow()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)

            case .scheduledOnQuit:
                Button(state.text("立即重启并安装", "Restart & Install")) {
                    _ = service.installAndRelaunchNow()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)

            case .failed(let category, _):
                if category.canOfferManualDownload && service.isChannelOpen {
                    Button(state.text("前往 GitHub 下载 ↗", "GitHub Releases ↗")) {
                        _ = service.openManualDownloadPage()
                    }
                    .controlSize(.small)
                }
                if category.canRetry {
                    Button(state.text("重新尝试", "Try Again")) {
                        service.checkForUpdatesManually(presentWindow: true)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }

            case .idle, .upToDate:
                Button(state.text("检查更新", "Check for Updates")) {
                    service.checkForUpdatesManually(presentWindow: true)
                }
                .controlSize(.small)
            }
        }
    }

    private func downloadInlineProgress(release: UpdateReleaseInfo, received: UInt64, expected: UInt64) -> some View {
        let fraction: Double? = expected > 0 ? min(1.0, Double(received) / Double(expected)) : nil
        return VStack(alignment: .leading, spacing: 4) {
            if let fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                HStack {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    Spacer()
                    Text("\(UpdateDisplayFormat.byteSize(received)) / \(UpdateDisplayFormat.byteSize(expected))")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                Text(state.text("已下载 \(UpdateDisplayFormat.byteSize(received))", "Downloaded \(UpdateDisplayFormat.byteSize(received))"))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var autoCheckRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(state.text("自动检查更新", "Automatically check for updates"))
                    .font(.system(size: 13.5, weight: .medium))
                Text(state.text(
                    "每天在后台静默检查一次新版本，不会打断当前操作。",
                    "Checks silently in the background once per day without interrupting your work."
                ))
                .font(SettingsStyle.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle(
                state.text("自动检查更新", "Automatically check for updates"),
                isOn: Binding(
                    get: { service.autoCheckEnabled },
                    set: { service.autoCheckEnabled = $0 }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
        }
    }
}

// MARK: - Standalone Native Update Window

/// Non-blocking native macOS update window displaying discovery, release notes, download
/// progress, ready-to-install choices, up-to-date status, preview status, and failure recovery.
struct UpdateWindowView: View {
    @ObservedObject var service: UpdateService
    @ObservedObject var state: HubState
    let closeWindow: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var english: Bool { state.english }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch service.phase {
            case .developmentPreview:
                developmentPreviewBody
            case .idle, .upToDate:
                upToDateBody
            case .checking:
                checkingBody
            case .available(let release):
                availableBody(release)
            case .downloading(let release, let received, let expected):
                downloadingBody(release: release, received: received, expected: expected)
            case .extracting(let release, let progress):
                extractingBody(release: release, progress: progress)
            case .readyToInstall(let release):
                readyToInstallBody(release, scheduledOnQuit: false)
            case .scheduledOnQuit(let release):
                readyToInstallBody(release, scheduledOnQuit: true)
            case .installing(let release):
                installingBody(release)
            case .failed(let category, _):
                failedBody(category: category)
            }
        }
        .padding(22)
        .frame(minWidth: 460, idealWidth: 500, maxWidth: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func appHeader(title: String, subtitle: String, badge: (String, Color)? = nil) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 52, height: 52)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                    if let badge {
                        Text(badge.0)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(badge.1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(badge.1.opacity(0.14), in: Capsule())
                    }
                }
                Text(subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private var developmentPreviewBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            appHeader(
                title: state.text("当前为开发预览版本", "Development Preview Build"),
                subtitle: state.text(
                    "Wisp \(service.currentVersion.formatted(includeBuild: true))",
                    "Wisp \(service.currentVersion.formatted(includeBuild: true))"
                ),
                badge: (state.text("开发预览", "Preview"), .secondary)
            )
            Text(state.text(
                "暂未开放在线更新，正式版本发布后即可通过 Wisp 获取更新。",
                "Online updates are not enabled yet. Once official releases are published, you can update directly from Wisp."
            ))
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button(state.text("好", "OK")) { closeWindow() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var upToDateBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            appHeader(
                title: state.text("你的 Wisp 已是最新版本", "Your Wisp Is Up to Date"),
                subtitle: state.text(
                    "当前版本 \(service.currentVersion.formatted(includeBuild: true)) · 上次检查：\(UpdateDisplayFormat.lastCheckString(service.lastCheckedAt, english: false))",
                    "Version \(service.currentVersion.formatted(includeBuild: true)) · Last checked: \(UpdateDisplayFormat.lastCheckString(service.lastCheckedAt, english: true))"
                ),
                badge: (state.text("最新", "Latest"), .green)
            )
            HStack {
                Spacer()
                Button(state.text("好", "OK")) { closeWindow() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var checkingBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            appHeader(
                title: state.text("正在检查更新…", "Checking for Updates…"),
                subtitle: state.text(
                    "当前版本 \(service.currentVersion.formatted(includeBuild: true))",
                    "Current version \(service.currentVersion.formatted(includeBuild: true))"
                )
            )
            ProgressView()
                .progressViewStyle(.linear)
            HStack {
                Spacer()
                Button(state.text("取消", "Cancel")) {
                    service.cancelActiveOperation()
                    closeWindow()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func availableBody(_ release: UpdateReleaseInfo) -> some View {
        let sizeText = release.formattedSize.map {
            state.text("更新大小 \($0)", "Download size \($0)")
        } ?? ""
        let subtitleParts = [
            state.text("当前版本 \(service.currentVersion.formatted())", "Current version \(service.currentVersion.formatted())"),
            sizeText
        ].filter { !$0.isEmpty }

        return VStack(alignment: .leading, spacing: 14) {
            appHeader(
                title: state.text("发现新版本 Wisp \(release.shortVersion)", "New Version Available: Wisp \(release.shortVersion)"),
                subtitle: subtitleParts.joined(separator: " · "),
                badge: release.isCritical ? (state.text("重要更新", "Important"), .orange) : (state.text("新版本", "New"), .accentColor)
            )

            VStack(alignment: .leading, spacing: 6) {
                Text(state.text("本次更新", "What’s New"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)

                ScrollView {
                    Text(release.releaseNotes.isEmpty
                         ? state.text("包含性能改进与稳定性修复。", "Includes performance improvements and stability fixes.")
                         : release.releaseNotes)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
                }
                .frame(minHeight: 150, maxHeight: 240)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(colorScheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.035))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 0.7)
                )
            }

            if service.availableReleaseAlreadyDownloaded {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(.green)
                    Text(state.text(
                        "安装包已下载完成，点击「立即更新」即可校验并准备安装。",
                        "Package already downloaded. Click Update Now to verify and prepare installation."
                    ))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .background(Color.green.opacity(colorScheme == .dark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            HStack(spacing: 10) {
                if !release.isCritical {
                    Button(state.text("跳过此版本", "Skip This Version")) {
                        service.skipAvailableVersion()
                        closeWindow()
                    }
                }
                Spacer()
                Button(state.text("稍后提醒", "Remind Me Later")) {
                    service.remindLater()
                    closeWindow()
                }
                .keyboardShortcut(.cancelAction)

                Button(release.isInformationalOnly
                       ? state.text("前往 GitHub 查看 ↗", "View on GitHub ↗")
                       : state.text("立即更新", "Update Now")) {
                    service.startDownloadAndInstall()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func downloadingBody(release: UpdateReleaseInfo, received: UInt64, expected: UInt64) -> some View {
        let fraction: Double? = expected > 0 ? min(1.0, Double(received) / Double(expected)) : nil
        return VStack(alignment: .leading, spacing: 16) {
            appHeader(
                title: state.text("正在下载 Wisp \(release.shortVersion)", "Downloading Wisp \(release.shortVersion)"),
                subtitle: state.text(
                    "下载在后台进行，你可以继续正常使用 Wisp 的全部功能。",
                    "Downloading in the background. You can keep using all Wisp features normally."
                )
            )

            VStack(alignment: .leading, spacing: 6) {
                if let fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                    HStack {
                        Text("\(Int((fraction * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        Spacer()
                        Text("\(UpdateDisplayFormat.byteSize(received)) / \(UpdateDisplayFormat.byteSize(expected))")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                    Text(state.text("已下载 \(UpdateDisplayFormat.byteSize(received))", "Downloaded \(UpdateDisplayFormat.byteSize(received))"))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Spacer()
                Button(state.text("取消", "Cancel")) {
                    service.cancelActiveOperation()
                    closeWindow()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func extractingBody(release: UpdateReleaseInfo, progress: Double) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            appHeader(
                title: state.text("正在校验 Wisp \(release.shortVersion)", "Verifying Wisp \(release.shortVersion)"),
                subtitle: state.text(
                    "正在校验安装包完整性、EdDSA 签名与应用身份…",
                    "Verifying package integrity, EdDSA signature, and code signing identity…"
                )
            )
            ProgressView(value: progress > 0 ? progress : nil)
                .progressViewStyle(.linear)
        }
    }

    private func readyToInstallBody(_ release: UpdateReleaseInfo, scheduledOnQuit: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            appHeader(
                title: state.text("Wisp 新版本已准备就绪", "Wisp \(release.shortVersion) Is Ready to Install"),
                subtitle: scheduledOnQuit
                    ? state.text(
                        "已设为退出 Wisp 时自动安装。你也可以现在重新启动并安装更新。",
                        "Scheduled to install when you quit Wisp. You can also restart and install now."
                    )
                    : state.text(
                        "更新已下载完成，你可以继续使用当前版本，也可以现在重新启动并安装更新。",
                        "The update has been downloaded and verified. You can keep using your current version or restart now to install."
                    ),
                badge: (state.text("已就绪", "Ready"), .green)
            )

            if let blockerNotice = service.activeBlockersNotice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(blockerNotice)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .background(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            HStack(spacing: 10) {
                Button(state.text("稍后安装", "Install Later")) {
                    service.deferInstallForLater()
                    closeWindow()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if !scheduledOnQuit {
                    Button(state.text("退出时安装", "Install on Quit")) {
                        service.scheduleInstallOnQuit()
                        closeWindow()
                    }
                }

                Button(state.text("立即重启并安装", "Restart & Install")) {
                    _ = service.installAndRelaunchNow()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func installingBody(_ release: UpdateReleaseInfo) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            appHeader(
                title: state.text("正在安装 Wisp \(release.shortVersion)…", "Installing Wisp \(release.shortVersion)…"),
                subtitle: state.text(
                    "正在安全保存配置并准备重新启动，不会丢失现有数据。",
                    "Safely saving your preferences and preparing to relaunch. Your data is preserved."
                )
            )
            ProgressView().progressViewStyle(.linear)
        }
    }

    private func failedBody(category: UpdateErrorCategory) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            appHeader(
                title: category.alertTitle(english: english),
                subtitle: category.inlineSummary(english: english),
                badge: category.isSecurityWarning
                    ? (state.text("安全阻止", "Blocked"), .red)
                    : (state.text("更新异常", "Error"), .orange)
            )
            Text(category.alertMessage(english: english))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let fallbackURL = service.browserOpenFallbackURL {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "link.badge.plus")
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                        Text(state.text(
                            "无法打开默认浏览器，请复制下方官方链接手动访问：",
                            "Could not open your default browser. Copy the official download link below:"
                        ))
                        .font(.system(size: 12, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        Text(fallbackURL.absoluteString)
                            .font(.system(size: 11.5).monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        Button(service.browserFallbackLinkCopied
                               ? state.text("已复制", "Copied")
                               : state.text("复制下载链接", "Copy Link")) {
                            service.copyManualDownloadURLToPasteboard()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            HStack(spacing: 10) {
                Button(state.text("取消", "Cancel")) {
                    closeWindow()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                if category.canRetry {
                    Button(state.text("重新尝试", "Try Again")) {
                        service.checkForUpdatesManually(presentWindow: true)
                    }
                }
                if category.canOfferManualDownload && service.isChannelOpen {
                    Button(state.text("前往 GitHub 下载 ↗", "Download from GitHub ↗")) {
                        _ = service.openManualDownloadPage()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

private struct ReleaseNotesSheet: View {
    let version: String
    let notes: String
    let english: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(english ? "Release Notes — Wisp \(version)" : "更新日志 — Wisp \(version)")
                .font(.system(size: 16, weight: .semibold))
            ScrollView {
                Text(notes)
                    .font(.system(size: 13))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(minWidth: 420, minHeight: 220, maxHeight: 340)
            HStack {
                Spacer()
                Button(english ? "Close" : "关闭") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

// MARK: - Non-Blocking Window Controller

@MainActor
final class UpdateWindowController {
    private var window: NSWindow?

    func show(service: UpdateService, state: HubState, activate: Bool) {
        if let existing = window {
            existing.title = state.text("软件更新", "Software Update")
            if activate {
                NSApp.activate(ignoringOtherApps: true)
                existing.makeKeyAndOrderFront(nil)
            } else {
                existing.orderFrontRegardless()
            }
            return
        }
        let view = UpdateWindowView(service: service, state: state) { [weak self] in
            self?.close()
        }
        let host = NSHostingView(rootView: view)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 340),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = state.text("软件更新", "Software Update")
        win.isReleasedWhenClosed = false
        win.contentView = host
        win.center()
        window = win
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
        } else {
            // Non-intrusive background update notice: NEVER steals keyboard focus.
            win.orderFrontRegardless()
        }
    }

    func close() {
        window?.orderOut(nil)
        window = nil
    }
}
