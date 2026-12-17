import SwiftUI
import ServiceManagement

struct LauncherLoginToggle: View {
    @ObservedObject var state: HubState
    @State private var status = SMAppService.mainApp.status

    var body: some View {
        Group {
            SettingsToggle(
                state.text("登录时自动启动 Wisp", "Start Wisp at login"),
                isOn: Binding(
                    get: { status == .enabled || status == .requiresApproval },
                    set: { enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                        } catch { state.report(error) }
                        status = SMAppService.mainApp.status
                    }
                )
            )
            if status == .requiresApproval {
                SettingsNote(
                    .warning,
                    state.text("需要在系统设置的「登录项」中批准启动。", "Requires approval under Login Items in System Settings."),
                    actionTitle: state.text("打开系统设置", "System Settings")
                ) {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
    }
}
