import AppKit

@main
enum DesktopHubMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = HubAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class HubAppDelegate: NSObject, NSApplicationDelegate {
    enum QuitAlertKind: Equatable {
        case recording
        case onboardingCommitting
        case saveFailed(String)
        case saveTimedOut
    }

    let coordinator: HubCoordinator
    private(set) var aboutMenuItem: NSMenuItem?
    private(set) var checkForUpdatesMenuItem: NSMenuItem?
    private(set) var quitMenuItem: NSMenuItem?
    /// Test-only seam defaulting to real `NSAlert.runModal()`.
    var runQuitAlert: ((QuitAlertKind) -> NSApplication.ModalResponse)?

    init(coordinator: HubCoordinator? = nil) {
        self.coordinator = coordinator ?? HubCoordinator()
        super.init()
    }

    func buildAppMenu() -> NSMenu {
        let menu = NSMenu()
        let appItem = NSMenuItem(); let appMenu = NSMenu(title: "Wisp")
        let about = NSMenuItem(title: coordinator.state.text("关于 Wisp", "About Wisp"), action: #selector(showAboutPanel), keyEquivalent: "")
        about.target = self
        aboutMenuItem = about
        appMenu.addItem(about)

        let checkUpdates = NSMenuItem(title: coordinator.state.text("检查更新…", "Check for Updates…"), action: #selector(checkForUpdatesFromMenu), keyEquivalent: "")
        checkUpdates.target = self
        checkForUpdatesMenuItem = checkUpdates
        appMenu.addItem(checkUpdates)

        appMenu.addItem(.separator())

        let settings = NSMenuItem(title: coordinator.state.text("设置…", "Settings…"), action: #selector(dockSettings), keyEquivalent: ",")
        settings.target = self; appMenu.addItem(settings)
        let permissions = NSMenuItem(title: coordinator.state.text("权限中心…", "Permissions…"), action: #selector(dockPermissions), keyEquivalent: "")
        permissions.target = self; appMenu.addItem(permissions)
        let onboarding = NSMenuItem(title: coordinator.state.text("重新运行配置引导…", "Run Setup Assistant…"), action: #selector(dockOnboarding), keyEquivalent: "")
        onboarding.target = self; appMenu.addItem(onboarding)
        appMenu.addItem(.separator())
        let quit = NSMenuItem(title: coordinator.state.text("退出 Wisp", "Quit Wisp"), action: #selector(quitFromMenu), keyEquivalent: "q")
        quit.target = self
        quitMenuItem = quit
        appMenu.addItem(quit); appItem.submenu = appMenu; menu.addItem(appItem)
        let editItem = NSMenuItem(); let editMenu = NSMenu(title: "编辑 / Edit")
        for (title, selector, key) in [("剪切 / Cut", "cut:", "x"), ("复制 / Copy", "copy:", "c"), ("粘贴 / Paste", "paste:", "v"), ("全选 / Select all", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        editItem.submenu = editMenu; menu.addItem(editItem)
        return menu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildAppMenu()
        coordinator.start()
    }
    func application(_ application: NSApplication, open urls: [URL]) { urls.forEach { coordinator.handleURL($0) } }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        coordinator.showMain()
        return false
    }
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        if coordinator.isFirstRunOnboardingActive {
            let item = NSMenuItem(title: coordinator.state.text("继续配置 Wisp…", "Continue Wisp Setup…"), action: #selector(dockSettings), keyEquivalent: "")
            item.target = self; menu.addItem(item)
            return menu
        }
        for (title, action) in [(coordinator.state.text("打开启动台", "Open Launchpad"), #selector(dockLauncher)), (coordinator.state.text("设置…", "Settings…"), #selector(dockSettings)), (coordinator.state.text("权限中心…", "Permissions…"), #selector(dockPermissions)), (coordinator.state.text("重新运行配置引导…", "Run Setup Assistant…"), #selector(dockOnboarding))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; menu.addItem(item)
        }
        return menu
    }
    @objc private func showAboutPanel() { NSApp.orderFrontStandardAboutPanel(nil) }
    @objc func checkForUpdatesFromMenu() { coordinator.checkForUpdatesFromMenu() }
    @objc private func dockLauncher() { coordinator.showLauncher() }
    @objc private func dockSettings() { coordinator.showMain() }
    @objc private func dockPermissions() { coordinator.showPermissions() }
    @objc private func dockOnboarding() { coordinator.startRerunOnboarding() }
    @objc func quitFromMenu() { coordinator.quit() }
    private func presentAlert(_ kind: QuitAlertKind, build: () -> NSAlert) -> NSApplication.ModalResponse {
        if let runQuitAlert { return runQuitAlert(kind) }
        return build().runModal()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let state = coordinator.state
        if state.recording || state.recordingBusy {
            let response = presentAlert(.recording) {
                let alert = NSAlert(); alert.messageText = state.text("停止录制后退出？", "Stop recording before quitting?")
                alert.informativeText = state.text("已录制内容会先完成保存。", "The recording will finish saving first.")
                alert.addButton(withTitle: state.text("停止并退出", "Stop & quit")); alert.addButton(withTitle: state.text("取消", "Cancel"))
                return alert
            }
            guard response == .alertFirstButtonReturn else {
                coordinator.cancelPreparedQuit()
                return .terminateCancel
            }
            coordinator.recorder.didFinish = { NSApp.reply(toApplicationShouldTerminate: true) }
            Task { @MainActor in coordinator.recorder.stop() }
            return .terminateLater
        }
        if coordinator.onboardingSession?.committing == true || state.isCommittingOnboarding {
            let response = presentAlert(.onboardingCommitting) {
                let alert = NSAlert()
                alert.messageText = state.text("正在保存配置，确定现在退出？", "Configuration is still saving. Quit now?")
                alert.informativeText = state.text("建议等待保存完成后再退出，以免丢失当前选择。", "Wait a moment for saving to finish so your choices are preserved.")
                alert.addButton(withTitle: state.text("继续等待", "Keep Waiting"))
                alert.addButton(withTitle: state.text("仍然退出", "Quit Anyway"))
                return alert
            }
            if response == .alertFirstButtonReturn {
                coordinator.cancelPreparedQuit()
                return .terminateCancel
            }
            return .terminateNow
        }
        if state.hasUnsavedCriticalChanges {
            while true {
                let outcome = state.flushPreferences()
                switch outcome {
                case .saved, .notNeeded, .superseded:
                    return .terminateNow
                case .failed(let detail):
                    let response = presentAlert(.saveFailed(detail)) {
                        let alert = NSAlert()
                        alert.messageText = state.text("配置未能保存", "Changes could not be saved")
                        alert.informativeText = state.text("退出前写入磁盘失败：\(detail)。是否重试保存？", "Writing to disk before quitting failed: \(detail). Would you like to retry?")
                        alert.addButton(withTitle: state.text("重试保存", "Retry Save"))
                        alert.addButton(withTitle: state.text("取消退出", "Cancel"))
                        alert.addButton(withTitle: state.text("仍然退出", "Quit Anyway"))
                        return alert
                    }
                    if response == .alertFirstButtonReturn { continue }
                    if response == .alertSecondButtonReturn {
                        coordinator.cancelPreparedQuit()
                        return .terminateCancel
                    }
                    return .terminateNow
                case .timedOut:
                    let response = presentAlert(.saveTimedOut) {
                        let alert = NSAlert()
                        alert.messageText = state.text("保存配置超时", "Saving changes timed out")
                        alert.informativeText = state.text("磁盘写入尚未完成。建议重试或取消退出，避免配置丢失。", "Disk write has not finished yet. Retry or cancel quitting to keep your changes safe.")
                        alert.addButton(withTitle: state.text("重试保存", "Retry Save"))
                        alert.addButton(withTitle: state.text("取消退出", "Cancel"))
                        alert.addButton(withTitle: state.text("仍然退出", "Quit Anyway"))
                        return alert
                    }
                    if response == .alertFirstButtonReturn { continue }
                    if response == .alertSecondButtonReturn {
                        coordinator.cancelPreparedQuit()
                        return .terminateCancel
                    }
                    return .terminateNow
                }
            }
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        if coordinator.state.hasUnsavedCriticalChanges {
            _ = coordinator.state.flushPreferences()
        }
        coordinator.stop()
    }
}
