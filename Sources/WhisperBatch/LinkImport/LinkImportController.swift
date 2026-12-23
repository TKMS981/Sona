import Foundation
import Observation
import WhisperBatchCore
import WhisperBatchEngine

/// リンクから取り込む画面の状態。解析とダウンロードは有効なプラグインが行う。
@MainActor
@Observable
final class LinkImportController {
    var link = "" {
        didSet {
            // リンクを書き換えたら、前の解析結果は使わない
            if link != oldValue, task == nil { media = nil; errorMessage = nil; savedMessage = nil }
        }
    }
    private(set) var media: LinkMedia?
    private(set) var progress: LinkProgress?
    private(set) var errorMessage: String?
    private(set) var savedMessage: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    private(set) var isBusy = false
    private(set) var isDownloading = false

    private var trimmed: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canAnalyze: Bool { !isBusy && !trimmed.isEmpty }

    func analyze(using model: AppModel) {
        let link = trimmed
        run(using: model) { plugin in
            self.progress = LinkProgress(stage: .analyzing)
            self.media = try await plugin.analyze(link)
        }
    }

    /// 音声を取り込み、キューに追加して文字起こしする
    func transcribe(using model: AppModel) {
        let link = trimmed
        guard let title = media?.title else { return }
        if model.selectImportedLink(link) {
            model.showLinkSheet = false
            return
        }
        run(using: model, downloads: true) { plugin in
            let file = try await self.fetch(link, target: .transcription, title: title, plugin: plugin)
            await model.addImportedFile(file, link: link)
            model.showLinkSheet = false
        }
    }

    /// 動画・音声をファイルに保存する（保存先は取り込んだ後に利用者が選ぶ）
    func save(_ target: LinkTarget, using model: AppModel) {
        let link = trimmed
        guard let title = media?.title else { return }
        run(using: model, downloads: true) { plugin in
            let file = try await self.fetch(link, target: target, title: title, plugin: plugin)
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            self.progress = nil
            // ここからは利用者の操作待ち。終了の確認や終了の処理を止めない
            self.isDownloading = false
            guard let destination = await ExportService.chooseDownloadDestination(fileName: file.lastPathComponent) else { return }
            try ExportService.moveIntoPlace(file, to: destination)
            self.savedMessage = L("link.saved", destination.lastPathComponent)
        }
    }

    func cancel() {
        task?.cancel()
    }

    /// 画面を閉じたとき
    func close() {
        cancel()
        errorMessage = nil
        savedMessage = nil
    }

    func waitUntilFinished() async {
        await task?.value
    }

    private func fetch(_ link: String, target: LinkTarget, title: String, plugin: any LinkImportPlugin) async throws -> URL {
        progress = LinkProgress(stage: .analyzing)
        // 進捗の表示の更新は間引く。段階が変わったときは必ず反映する
        let gate = ProgressGate()
        return try await LinkDownloads.fetch(link, target: target, name: Self.fileName(title), plugin: plugin) { value in
            if let fraction = value.fraction, !gate.pass(fraction) { return }
            Task { @MainActor in
                // 終わった後に届いた通知は捨てる
                if self.isDownloading, self.progress != nil { self.progress = value }
            }
        }
    }

    /// 題名をファイル名にする（長すぎる題名は切り詰める）
    static func fileName(_ title: String) -> String {
        var name = ""
        for character in title where name.utf8.count + String(character).utf8.count <= 180 {
            name.append(character)
        }
        return name
    }

    private func run(using model: AppModel, downloads: Bool = false,
                     _ body: @escaping @MainActor (any LinkImportPlugin) async throws -> Void) {
        guard task == nil, let plugin = model.plugins.linkImport() else { return }
        isBusy = true
        isDownloading = downloads
        errorMessage = nil
        savedMessage = nil
        task = Task {
            do {
                try await body(plugin)
            } catch is CancellationError {
                // 中止した場合は何も残さない
            } catch {
                errorMessage = userFacingMessage(for: error)
            }
            progress = nil
            isBusy = false
            isDownloading = false
            task = nil
        }
    }
}
