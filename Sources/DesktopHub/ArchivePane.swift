import SwiftUI
import HubCore

struct ArchivePane: View {
    @ObservedObject var service: ArchiveService
    @ObservedObject var state: HubState

    var body: some View {
        SettingsForm {
            SettingsSection(
                state.text("右键解压与归档规则", "Context-menu extraction & archive rules"),
                footer: state.text("同名文件自动保留两者。「压缩为 ZIP」始终可用；选中压缩包时额外显示解压菜单项。", "Name conflicts keep both files. Compress to ZIP is always available; archive selections add extraction options."),
                accessory: {
                    if service.busy {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Button(state.text("取消", "Cancel")) { service.cancel() }
                        }
                    }
                }
            ) {
                if let source = service.source {
                    SettingsRow(state.text("当前压缩包", "Selected archive"), detail: source.path) {
                        Button(state.text("重新读取目录", "Inspect")) { service.inspect() }
                            .controlSize(.small)
                            .disabled(service.busy)
                    }
                    SettingsRow(state.text("访问密码（可选）", "Password (if encrypted)")) {
                        SecureField(state.text("仅在内存中使用", "Kept in memory only"), text: $service.password)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 200)
                            .disabled(service.busy)
                    }
                    SettingsRow(state.text("解压目标位置", "Destination"), detail: service.destination?.path) {
                        Button(state.text("更改目标…", "Change…")) { service.chooseDestination() }
                            .controlSize(.small)
                            .disabled(service.busy)
                    }
                    SettingsRow(
                        state.text("开始解压", "Extract"),
                        detail: service.progress.isEmpty ? nil : service.progress
                    ) {
                        Button(state.text(service.singleFileStream ? "解压为同名文件" : "解压到独立文件夹", service.singleFileStream ? "Extract as file" : "Extract to folder")) {
                            service.extract()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(service.busy)
                    }
                } else {
                    SettingsRow(
                        state.text("在访达中右键点按压缩包开始解压", "Right-click an archive in Finder to extract"),
                        detail: state.text("支持 ZIP、7z、RAR、TAR、ISO、CPIO 归档，以及 gzip、bzip2、xz、lzma、zstd 单文件压缩流。", "Supports ZIP, 7z, RAR, TAR, ISO, CPIO containers and gzip, bzip2, xz, lzma, zstd single-file streams."),
                        help: state.text("归档包解压到独立文件夹，单文件流还原为同名文件。密码仅保存在内存中；当前跳过符号链接、硬链接及特殊设备文件，单次上限 20 GiB / 100,000 项。", "Containers extract into a new folder; single-file streams restore a file with the original name. Passwords remain in memory only; links and special files are skipped (up to 20 GiB / 100,000 entries).")
                    ) {
                        Image(systemName: "archivebox").foregroundStyle(.secondary)
                    }
                }

                if let error = service.error {
                    SettingsNote(.warning, error)
                }
                if let result = service.result {
                    SettingsNote(
                        .success,
                        state.text("解压完成", "Extraction complete"),
                        actionTitle: state.text("在访达中显示", "Show in Finder")
                    ) {
                        NSWorkspace.shared.activateFileViewerSelecting([result])
                    }
                }
            }

            if !service.entries.isEmpty {
                SettingsSection(
                    state.text("包内目录（\(service.entries.count) 项）", "Archive contents (\(service.entries.count) entries)"),
                    footer: service.entries.count > 200
                        ? state.text("此处仅预览前 200 项，解压会包含全部内容。", "Showing the first 200 entries; extraction includes all entries.")
                        : nil
                ) {
                    ForEach(service.entries.prefix(200)) { entry in
                        HStack(spacing: 8) {
                            Image(systemName: entry.directory ? "folder" : "doc")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Text(entry.path)
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            if !entry.directory {
                                Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .settingsRowPadding(compact: true)
                    }
                }
            }
        }
    }
}
