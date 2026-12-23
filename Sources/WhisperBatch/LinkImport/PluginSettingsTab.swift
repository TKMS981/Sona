import SwiftUI
import WhisperBatchCore

/// 設定の「プラグイン」: 有効・無効と、取り込みに使うツールの状態
struct PluginSettingsTab: View {
    @Environment(AppModel.self) private var model
    @ViewState private var status: LinkEngineStatus?
    @ViewState private var statusError: String?
    @ViewState private var checking = false

    var body: some View {
        Form {
            ForEach(model.plugins.registrations) { plugin in
                Section {
                    LabeledContent(L(plugin.nameKey)) {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle(L("settings.plugins.enable"), isOn: Binding(
                                get: { model.plugins.isEnabled(plugin.id) },
                                set: { model.setPluginEnabled(plugin.id, $0) }))
                                .toggleStyle(.checkbox)
                            note(L(plugin.summaryKey))
                            if model.plugins.isEnabled(plugin.id) { toolStatus }
                        }
                    }
                }
            }
        }
        .padding(20)
        .task(id: model.canImportLinks) { await refresh() }
    }

    @ViewBuilder
    private var toolStatus: some View {
        if checking {
            note(L("settings.plugins.checking"))
        } else if let status {
            if let version = status.ytDlpVersion {
                note(L("settings.plugins.ytdlp", version, status.ytDlpPath ?? ""))
            } else {
                Text(L("link.error.toolMissing"))
                    .appFont(.caption)
                    .foregroundStyle(.warningText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360, alignment: .leading)
            }
            note(status.hasFFmpeg ? L("settings.plugins.ffmpeg.found") : L("settings.plugins.ffmpeg.missing"))
        } else if let statusError {
            note(statusError)
        }
        Button(L("settings.plugins.recheck")) { Task { await refresh() } }
            .controlSize(.small)
            .disabled(checking)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .appFont(.caption)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 360, alignment: .leading)
    }

    private func refresh() async {
        guard let plugin = model.plugins.linkImport() else { return }
        checking = true
        defer { checking = false }
        statusError = nil
        do {
            status = try await plugin.status()
        } catch {
            status = nil
            statusError = userFacingMessage(for: error)
        }
    }
}
