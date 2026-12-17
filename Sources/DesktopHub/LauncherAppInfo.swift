import SwiftUI

struct LauncherAppInfo: View {
    let app: InstalledApp
    let english: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var version = "—"
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                AsyncFileImage(url: app.url).frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 4) { Text(app.name).font(.title2); Text(version).foregroundStyle(.secondary) }
            }
            LabeledContent(english ? "Bundle ID" : "标识符") { Text(app.id).textSelection(.enabled) }
            Text(app.url.path).font(.callout).textSelection(.enabled)
            HStack {
                Button(english ? "Show in Finder" : "在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([app.url]) }
                Spacer(); Button(english ? "Done" : "完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 440)
            .task {
                let value = await Task.detached(priority: .utility) {
                    let info = Bundle(url: app.url)?.infoDictionary
                    return (info?["CFBundleShortVersionString"] as? String) ?? (info?["CFBundleVersion"] as? String) ?? "—"
                }.value
                if !Task.isCancelled { version = value }
            }
    }
}
