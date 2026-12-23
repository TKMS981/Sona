import SwiftUI
import WhisperBatchCore

/// 「リンクから追加」の画面: リンクを貼る → 解析 → 文字起こし（または動画・音声の保存）
struct LinkImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let controller = model.linkImport
        @Bindable var bindable = controller
        VStack(alignment: .leading, spacing: 14) {
            Text(L("link.title"))
                .appFont(.title3, weight: .semibold)
            Text(L("link.message"))
                .appFont(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                TextField(L("link.placeholder"), text: $bindable.link)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .disabled(controller.isBusy)
                    .onSubmit { if controller.canAnalyze { controller.analyze(using: model) } }
                    .accessibilityLabel(L("link.field.accessibility"))
                Button(L("link.analyze")) { controller.analyze(using: model) }
                    .disabled(!controller.canAnalyze)
            }

            if let media = controller.media {
                MediaSummary(media: media)
            }
            if let progress = controller.progress {
                ProgressRow(progress: progress)
            }
            if let message = controller.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .appFont(.callout)
                    .foregroundStyle(.errorText)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let message = controller.savedMessage {
                Label(message, systemImage: "checkmark.circle")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if let media = controller.media {
                    SaveMenu(media: media)
                        .disabled(controller.isBusy)
                }
                Spacer()
                if controller.isBusy {
                    Button(L("action.cancel")) { controller.cancel() }
                }
                Button(L("common.close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("link.transcribe")) { controller.transcribe(using: model) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(controller.isBusy || controller.media == nil)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { fieldFocused = true }
        .onDisappear { controller.close() }
    }
}

private struct MediaSummary: View {
    let media: LinkMedia

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(media.title)
                .appFont(.body, weight: .medium)
                .lineLimit(2)
                .textSelection(.enabled)
            Text([media.site, media.duration.map { TranscriptFormatter.clock($0) }].compactMap { $0 }.joined(separator: " · "))
                .appFont(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

private struct ProgressRow: View {
    let progress: LinkProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .appFont(.caption)
                .foregroundStyle(.secondary)
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var label: String {
        switch progress.stage {
        case .analyzing: L("link.stage.analyzing")
        case .downloading:
            if let fraction = progress.fraction {
                L("link.stage.downloadingPercent", Int((fraction * 100).rounded(.down)))
            } else {
                L("link.stage.downloading")
            }
        case .converting: L("link.stage.converting")
        }
    }
}

private struct SaveMenu: View {
    @Environment(AppModel.self) private var model
    let media: LinkMedia

    var body: some View {
        Menu(L("link.save")) {
            if !media.videoHeights.isEmpty {
                Section(L("link.save.video")) {
                    ForEach(media.videoHeights, id: \.self) { height in
                        Button(height.map { "\($0)p" } ?? L("link.save.original")) {
                            model.linkImport.save(.video(height: height), using: model)
                        }
                    }
                }
            }
            if !media.audioFormats.isEmpty {
                Section(L("link.save.audio")) {
                    ForEach(media.audioFormats, id: \.self) { format in
                        Button(format.uppercased()) {
                            model.linkImport.save(.audio(format: format), using: model)
                        }
                    }
                }
            }
        }
        .fixedSize()
    }
}
