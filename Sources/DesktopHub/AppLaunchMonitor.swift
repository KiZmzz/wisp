import AppKit
import SwiftUI
import OSLog

struct AppLaunchStatus: Equatable {
    enum Phase: Equatable {
        case requesting, initializing, slowRequest, slowInitialization, unconfirmed, ready, failed
        var isPending: Bool { [.requesting, .initializing, .slowRequest, .slowInitialization].contains(self) }
    }
    var phase: Phase
    var detail = ""
    var pending: Bool { phase.isPending }
    func message(english: Bool) -> String {
        switch phase {
        case .requesting: return english ? "Starting… Request sent." : "正在启动…已发送启动请求"
        case .initializing: return english ? "Process started; initializing…" : "进程已启动，正在初始化…"
        case .slowRequest: return english ? "Still waiting for the app to start…" : "启动较慢，仍在等待应用响应…"
        case .slowInitialization: return english ? "Process is running; initialization is taking longer…" : "进程已运行，初始化耗时较长…"
        case .unconfirmed: return english ? "Startup not confirmed after 30 seconds. You can retry." : "等待已超过 30 秒，尚未确认启动完成，可右键重试"
        case .ready: return english ? "App started. A visible window is not guaranteed." : "应用已启动完成，不代表已有可见窗口"
        case .failed: return (english ? "Could not start: " : "启动失败：") + detail
        }
    }
}

/// Event-driven launch feedback, separate from Accessibility and window activation.
/// No idle polling; only unfinished launches receive bounded readiness checks.
/// The icon hit target stays fixed and no percentage is invented.
@MainActor final class AppLaunchMonitor: ObservableObject {
    private static let log = Logger(subsystem: "dev.local.DesktopHub", category: "AppLaunch")
    @Published private(set) var statuses: [String: AppLaunchStatus] = [:]
    private var tickets: [String: UUID] = [:]
    /// How many times a launch was *requested* per app, and how many of those produced a
    /// ticket. A click burst must show one ticket for many requests.
    private(set) var beginCalls: [String: Int] = [:]
    private(set) var ticketCounts: [String: Int] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var readinessTasks: [String: Task<Void, Never>] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []

    private func observeWorkspace() {
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willLaunchApplicationNotification, NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                Task { @MainActor in
                    guard let self, let id = app.bundleIdentifier, let ticket = self.tickets[id],
                          self.statuses[id]?.phase != .ready, self.statuses[id]?.phase != .failed else { return }
                    self.opened(id, ticket: ticket, app: app, error: nil)
                }
            })
        }
    }

    func begin(_ id: String) -> UUID? {
        beginCalls[id, default: 0] += 1
        if let status = statuses[id], status.pending || status.phase == .unconfirmed { return nil }
        clear(id)
        let ticket = UUID(); tickets[id] = ticket
        ticketCounts[id, default: 0] += 1
        statuses[id] = .init(phase: .requesting)
        Self.log.notice("app=\(id, privacy: .public) phase=requesting")
        observeWorkspace()
        tasks[id] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(8))
                self?.elapsed(id, ticket: ticket, seconds: 8)
                try await Task.sleep(for: .seconds(22))
                self?.elapsed(id, ticket: ticket, seconds: 30)
            } catch { return }
        }
        return ticket
    }
    func elapsed(_ id: String, ticket: UUID, seconds: Int) {
        guard tickets[id] == ticket, let status = statuses[id], status.pending else { return }
        if seconds >= 30 {
            statuses[id] = .init(phase: .unconfirmed)
            readinessTasks.removeValue(forKey: id)?.cancel()
        }
        else if seconds >= 8 {
            statuses[id] = .init(phase: status.phase == .initializing || status.phase == .slowInitialization ? .slowInitialization : .slowRequest)
        }
    }
    func resolve(_ id: String, ticket: UUID, phase: AppLaunchStatus.Phase, detail: String = "") {
        guard tickets[id] == ticket else { return }
        if statuses[id]?.phase == .ready || statuses[id]?.phase == .failed { return }
        if phase == .initializing, statuses[id]?.phase == .unconfirmed { return }
        let next: AppLaunchStatus.Phase = phase == .initializing && statuses[id]?.phase == .slowRequest ? .slowInitialization : phase
        statuses[id] = .init(phase: next, detail: detail)
        Self.log.notice("app=\(id, privacy: .public) phase=\(String(describing: next), privacy: .public)")
        if phase == .ready || phase == .failed {
            tasks.removeValue(forKey: id)?.cancel(); readinessTasks.removeValue(forKey: id)?.cancel()
            if phase == .ready {
                tasks[id] = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard self?.tickets[id] == ticket else { return }; self?.clear(id)
                }
            }
        }
    }
    func opened(_ id: String, ticket: UUID, app: NSRunningApplication?, error: Error?) {
        guard tickets[id] == ticket else { return }
        if let error { resolve(id, ticket: ticket, phase: .failed, detail: error.localizedDescription); return }
        guard let app else { resolve(id, ticket: ticket, phase: .failed, detail: "No process returned / 未返回应用进程"); return }
        guard statuses[id]?.phase != .ready, statuses[id]?.phase != .failed else { return }
        if app.isTerminated {
            resolve(id, ticket: ticket, phase: .failed, detail: "App exited during startup / 应用在启动时退出")
            return
        }
        if app.isFinishedLaunching { resolve(id, ticket: ticket, phase: .ready); return }
        resolve(id, ticket: ticket, phase: .initializing)
        guard readinessTasks[id] == nil, statuses[id]?.pending == true else { return }
        let pid = app.processIdentifier
        // Do not KVO NSRunningApplication: workspace notifications and open callbacks
        // can supply different wrappers for the same PID. Replacing a retained wrapper
        // while its observations invalidate crashed in removeObserver on macOS 27.
        // Only check this one pending process, at most twice a second until timeout.
        readinessTasks[id] = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, self.tickets[id] == ticket, self.statuses[id]?.pending == true else { return }
                guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else {
                    self.resolve(id, ticket: ticket, phase: .failed, detail: "App exited during startup / 应用在启动时退出")
                    return
                }
                if running.isFinishedLaunching { self.resolve(id, ticket: ticket, phase: .ready); return }
            }
        }
    }

    func clear(_ id: String) {
        tickets.removeValue(forKey: id); tasks.removeValue(forKey: id)?.cancel()
        readinessTasks.removeValue(forKey: id)?.cancel(); statuses.removeValue(forKey: id)
        if tickets.isEmpty {
            workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
            workspaceObservers = []
        }
    }
    func stop() { for id in Array(tickets.keys) { clear(id) } }
}

/// Which launch-feedback presentation is in force.
///
/// Reduce Motion always wins at render time, but the stored preference is left untouched so
/// the user's choice returns when the system setting is turned off again.
enum LaunchFeedbackStyle: String, CaseIterable, Identifiable {
    case bounce
    case spinner
    case stationary = "static"

    var id: String { rawValue }
    func title(english: Bool) -> String {
        switch self {
        case .bounce: return english ? "Bounce" : "轻微弹跳"
        case .spinner: return english ? "Corner spinner" : "角标转圈"
        case .stationary: return english ? "Static marker" : "静态提示"
        }
    }
    func detail(english: Bool) -> String {
        switch self {
        case .bounce: return english ? "A short bounce when the request is sent, then a quiet pulse at each stage."
                                    : "请求发出时短促弹跳，之后每个阶段只轻微提示一次。"
        case .spinner: return english ? "A progress ring in the corner; the icon itself stays still."
                                      : "图标角落显示进度圈，图标位置保持不动。"
        case .stationary: return english ? "A status marker only, with no repeating animation."
                                         : "只用状态标记表达进度，没有任何循环动画。"
        }
    }
    static func effective(_ stored: String, reduceMotion: Bool) -> LaunchFeedbackStyle {
        guard !reduceMotion else { return .stationary }
        return LaunchFeedbackStyle(rawValue: stored) ?? .bounce
    }
}

/// The corner marker. Its size is fixed and it never takes hit testing, so the icon's click
/// target and the message badge are unaffected by any of the three styles.
struct DockLaunchFeedback: View {
    let status: AppLaunchStatus
    let english: Bool
    let style: LaunchFeedbackStyle
    var body: some View {
        Group {
            if style == .spinner && status.pending {
                ProgressView().controlSize(.mini).frame(width: 13, height: 13)
            } else {
                Image(systemName: symbol).font(.system(size: 10, weight: .bold)).frame(width: 13, height: 13)
            }
        }
        .foregroundStyle(tint)
        .padding(2).background(.regularMaterial, in: Circle())
        .accessibilityLabel(status.message(english: english)).allowsHitTesting(false)
    }
    private var symbol: String {
        switch status.phase {
        case .ready: return "checkmark"
        case .failed, .unconfirmed: return "exclamationmark"
        default: return "hourglass"
        }
    }
    private var tint: Color {
        switch status.phase {
        case .ready: return .green
        case .failed, .unconfirmed: return .orange
        default: return .primary
        }
    }
}

/// The bounce style. Applied to the icon artwork only — not to the tile, its hit target,
/// its drag destination or its neighbours — so nothing about the bar's geometry moves.
/// The keyframes are finite: after the last frame there is no animation to drive.
struct DockLaunchMotion: ViewModifier {
    let phase: AppLaunchStatus.Phase?
    let style: LaunchFeedbackStyle
    @State private var trigger = 0
    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: 0.0, trigger: trigger) { view, offset in
                view.offset(y: offset)
            } keyframes: { _ in
                KeyframeTrack {
                    CubicKeyframe(-5, duration: 0.09)
                    CubicKeyframe(0, duration: 0.13)
                    CubicKeyframe(-2, duration: 0.08)
                    CubicKeyframe(0, duration: 0.10)
                }
            }
            .onChange(of: phase) { _, next in
                guard style == .bounce, let next, next.isPending else { return }
                trigger &+= 1
            }
            .onAppear {
                guard style == .bounce, let phase, phase.isPending else { return }
                trigger &+= 1
            }
    }
}
