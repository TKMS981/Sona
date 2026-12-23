import AppKit
import Foundation
import Observation
import WhisperBatchCore
import WhisperBatchEngine

/// 画面全体の状態。状態の更新はすべてメインアクターで行う。
///
/// - 設定の保存は `SettingsStore`、キューと一括処理は `TranscriptionService` が受け持つ。
///   ここでは選択・案内・シート表示などの画面の状態と、設定変更に伴う画面側の処理を扱う。
@MainActor
@Observable
final class AppModel {
    // MARK: キュー

    var queue: TranscriptionQueue { transcription.queue }
    var selection: Set<UUID> = []

    // MARK: 設定（保存は SettingsStore）

    /// 文字起こしの言語
    var language: LanguageOption {
        get { settings.language }
        set {
            settings.language = newValue
            models.transcriptionLanguage = newValue
        }
    }

    var selectedModelID: String {
        get { settings.selectedModelID }
        set { settings.selectedModelID = newValue }
    }

    /// 表示言語の設定。変えると画面の文字列がすぐに切り替わる。
    var languagePreference: LanguagePreference {
        get { settings.languagePreference }
        set {
            settings.languagePreference = newValue
            applyLanguagePreference()
        }
    }

    /// ファイルを追加したらすぐに文字起こしを始める（既定はオフ）
    var autoStartOnAdd: Bool {
        get { settings.autoStartOnAdd }
        set { settings.autoStartOnAdd = newValue }
    }

    /// Whisper の探索方式（速度優先／精度優先）
    var whisperDecoding: WhisperDecoding {
        get { settings.whisperDecoding }
        set { settings.whisperDecoding = newValue }
    }

    /// バッチ文字起こし（Whisper）で長い無音を飛ばす（Silero VAD。既定はオフ）
    var skipsLongSilence: Bool {
        get { settings.skipsLongSilence }
        set { settings.skipsLongSilence = newValue }
    }

    /// 現在の表示言語（画面はこの値の変化で作り直す）
    private(set) var appLanguage: AppLanguage

    var selectedModel: SpeechModel { settings.selectedModel }

    var selectedEngine: SpeechEngine { selectedModel.engine }

    /// 実際に使う文字起こしの言語（ReazonSpeech は日本語専用）
    var effectiveLanguage: LanguageOption {
        selectedEngine.supports(language) ? language : (selectedEngine.languageOptions.first ?? language)
    }

    /// 方式を切り替える。前にその方式で選んでいたモデル、なければ取得済みのモデル、なければ既定のモデルにする。
    func selectEngine(_ engine: SpeechEngine) {
        guard engine != selectedEngine, !isRunning else { return }
        let model = settings.lastSelectedModel(for: engine)
            ?? models.installedModels(for: engine).first(where: \.isDefaultForEngine)
            ?? models.installedModels(for: engine).first
            ?? ModelCatalog.defaultModel(for: engine)
        selectedModelID = model.id
        // Apple の音声認識は言語の自動判定がないので、自動判定なら表示言語に近い言語にする
        if engine == .apple, language == .auto {
            language = appLanguage == .english ? .english : .japanese
        }
    }

    let settings: SettingsStore
    let transcription: TranscriptionService
    let models: ModelManager
    /// プラグインと、その有効・無効
    let plugins: PluginRegistry
    /// リンクからの取り込み
    let linkImport = LinkImportController()
    var showLinkSheet = false
    /// リンクから取り込んだ項目（同じリンクを 2 回取り込まないため）
    @ObservationIgnored private var importedLinks: [String: UUID] = [:]
    /// ライブ文字起こし
    let live: LiveController
    /// 書体とテーマ
    let appearance = AppearanceSettings()

    // MARK: 処理状態

    var isRunning: Bool { transcription.isRunning }
    var isLoadingModel: Bool { transcription.isLoadingModel }
    private(set) var isAddingFiles = false
    private(set) var lastOutcome: BatchOutcome?
    /// 追加時にスキップしたファイルの案内
    var addNotice: String?
    /// 直近の保存結果の案内
    var lastSaveMessage: String?
    /// ファイルがウィンドウの上にドラッグされている（サイドバーか右側の列のどちらか）
    var isDropTargeted: Bool { dropOverSidebar || dropOverDetail }
    private var dropOverSidebar = false
    private var dropOverDetail = false
    /// MP3 として保存中の項目と進捗
    private(set) var mp3Exports: [UUID: Double] = [:]

    // MARK: 画面の表示状態

    var showFileImporter = false
    var showCombineSheet = false
    var showModelManager = false
    var downloadConfirmation: SpeechModel?
    var alert: AlertMessage?
    /// 話者識別の画面を開いている項目
    var speakerSheet: SheetTarget?
    /// フィラー除去の画面を開いている項目
    var fillerSheet: SheetTarget?
    /// 要約・AI の画面の対象
    var analysisSheet: AnalysisTarget?

    struct SheetTarget: Identifiable, Equatable {
        let id: UUID
    }

    /// 要約・重要な発言を作る対象（キューの項目か、ライブ文字起こしの結果）
    enum AnalysisTarget: Identifiable, Equatable {
        case item(UUID)
        case live
        var id: String {
            switch self {
            case .item(let id): id.uuidString
            case .live: "live"
            }
        }
    }

    /// 話者識別の進み具合（項目ごと）
    struct SpeakerJob: Equatable {
        var phase: SpeakerIdentificationPhase
        var progress: Double
    }
    var speakerJobs: [UUID: SpeakerJob] = [:]
    @ObservationIgnored var speakerTasks: [UUID: Task<Void, Never>] = [:]
    /// 設定の書き出し・読み込みの結果（設定画面に表示する）
    var settingsTransferMessage: String?
    /// 読み込んでいるローカルの言語モデル（表示用）
    var loadedAIModelID: String?
    /// AI の書き換え（誤認識の修正・文章の整形）の画面
    var rewriteSheet: RewriteSheetTarget?

    struct RewriteSheetTarget: Identifiable, Equatable {
        let itemID: UUID
        let task: AITask
        var id: String { "\(itemID.uuidString)-\(task.rawValue)" }
    }

    struct AlertMessage: Identifiable {
        let id = UUID()
        var title: String
        var message: String
    }

    @ObservationIgnored private var mp3ExportTasks: [UUID: Task<Void, Never>] = [:]

    /// 起動したエディションと AI の実装（Air では `DisabledAIRuntime`）。起動時に受け取り、以降は変わらない。
    let runtime: AppRuntime

    init(runtime: AppRuntime, settings: SettingsStore = SettingsStore()) {
        let models = ModelManager()
        self.runtime = runtime
        plugins = PluginRegistry(registrations: runtime.plugins)
        self.settings = settings
        self.models = models
        // Qwen3-ASR・Granite は Vantage の AI の実装（llama.cpp）で動かす
        transcription = TranscriptionService(storage: models.storage, ai: runtime.ai)
        // AI の実装がないのに、それが必要な方式が保存されていたら（Vantage の設定を Air で開いたなど）、既定の方式に戻す
        if settings.selectedModel.engine.requiresAIRuntime, !runtime.providesAI {
            settings.selectedModelID = ModelCatalog.defaultModelID
        }
        live = LiveController(settings: settings, models: models)
        appLanguage = settings.languagePreference.resolved
        Localizer.shared.setLanguage(appLanguage)
        models.transcriptionLanguage = settings.language
        // 前回の異常終了などで残った変換用・ライブ文字起こし用の一時ファイルを消す
        // （終了したプロセスのものだけ。同時に動いている別のコピーのファイルは消さない）
        ConversionWorkspace.removeAbandonedFiles()
        LiveRecordingWorkspace.removeAbandonedFiles()
        DragExportWorkspace.removeAbandonedFiles()
        LinkDownloads.removeAbandonedFiles()
        // 異常終了などで残ったモデルのダウンロード途中のファイル（検証前）も消す
        models.storage?.removeAbandonedDownloads()
        live.isBatchRunning = { [weak self] in self?.isRunning ?? false }
        // 通知（設定でオンにしたものだけ）
        live.session.onInputInterrupted = { [settings] message in
            guard settings.notifyLiveInterrupted else { return }
            NotificationService.shared.post(title: L("notify.live.title"), body: message, settings: settings)
        }
        models.onDownloadFinished = { [weak self, settings] model, failure in
            if failure == nil { self?.modelDownloadFinished(model) }
            guard settings.notifyDownloads else { return }
            if let failure {
                NotificationService.shared.post(title: L("notify.download.failed", model.displayName), body: failure, settings: settings)
            } else {
                NotificationService.shared.post(title: L("notify.download.done", model.displayName),
                                                body: L("notify.download.doneBody"), settings: settings)
            }
        }
        connectAIRuntime()
    }

    /// 表示言語を切り替える（保存は SettingsStore が行う）
    private func applyLanguagePreference() {
        let resolved = languagePreference.resolved
        Localizer.shared.setLanguage(resolved)
        // 文字列として保持している案内は前の言語のままなので消す
        addNotice = nil
        lastSaveMessage = nil
        appLanguage = resolved
    }

    func setDropTargeted(_ targeted: Bool, inSidebar: Bool) {
        if inSidebar { dropOverSidebar = targeted } else { dropOverDetail = targeted }
    }

    // MARK: 参照

    var selectedItems: [QueueItem] {
        queue.items.filter { selection.contains($0.id) }
    }

    var singleSelectedItem: QueueItem? {
        selection.count == 1 ? queue.item(selection.first!) : nil
    }

    var canStart: Bool { startBlockReason == nil }

    /// 開始できない理由（開始できるなら nil）
    var startBlockReason: String? {
        if isRunning { return L("start.block.running") }
        if live.isActive { return L("start.block.liveRunning") }
        if queue.items.isEmpty { return L("start.block.empty") }
        if !queue.hasPending { return L("start.block.noPending") }
        if selectedEngine == .apple, language == .auto { return L("start.block.appleNeedsLanguage") }
        switch models.state(for: selectedModel) {
        case .installed: return nil
        case .unsupported: return L("start.block.languageUnsupported", effectiveLanguage.displayName)
        default: return selectedModel.isDownloadable ? L("start.block.noModel") : L("start.block.noAssets")
        }
    }

    var hasCompletedItems: Bool { !queue.completedItems.isEmpty }

    // MARK: リンクからの取り込み

    var canImportLinks: Bool { plugins.hasLinkImport }

    func setPluginEnabled(_ id: String, _ enabled: Bool) {
        plugins.setEnabled(id, enabled)
        if !plugins.hasLinkImport {
            linkImport.cancel()
            showLinkSheet = false
        }
    }

    /// 同じリンクから取り込んだ項目がキューにあれば選択して true
    func selectImportedLink(_ link: String) -> Bool {
        guard let id = importedLinks[link], queue.item(id) != nil else { return false }
        selection = [id]
        addNotice = L("link.duplicate")
        return true
    }

    /// リンクから取り込んだ音声をキューに追加して、すぐに文字起こしを始める（始められなければ理由を示す）
    func addImportedFile(_ file: URL, link: String) async {
        let candidates = await SecurityScopedAccess.prepareCandidates([file])
        let report = transcription.add(candidates)
        addNotice = report.skippedSummary
        guard let id = report.added.first else { return }
        importedLinks[link] = id
        lastOutcome = nil
        selection = [id]
        startAutomatically()
    }

    // MARK: 追加・削除

    func addFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        isAddingFiles = true
        Task {
            let candidates = await SecurityScopedAccess.prepareCandidates(urls)
            isAddingFiles = false
            let report = transcription.add(candidates)
            addNotice = report.skippedSummary
            if candidates.isEmpty {
                addNotice = L("add.noneFound")
            }
            if !report.added.isEmpty {
                lastOutcome = nil
                if selection.isEmpty { selection = [report.added[0]] }
            } else if !report.existingIDsForDuplicates.isEmpty {
                // 重複だけだった場合は、既にある項目を選択して場所を示す
                selection = Set(report.existingIDsForDuplicates)
            }
            if autoStartOnAdd, !report.added.isEmpty { startAutomatically() }
        }
    }

    /// 追加と同時に開始する設定のとき。処理中なら追加分も今の処理の続きで扱われる。
    private func startAutomatically() {
        guard !isRunning else { return }
        if canStart {
            start()
        } else if let reason = startBlockReason {
            let notice = L("autoStart.blocked", reason)
            addNotice = addNotice.map { $0 + "\n" + notice } ?? notice
        }
    }

    func removeSelected() {
        let removed = transcription.remove(selection)
        if removed < selection.count, selection.contains(where: { queue.item($0)?.status.isProcessing == true }) {
            addNotice = L("remove.processingBlocked")
        }
        selection = selection.filter { queue.item($0) != nil }
    }

    func removeAllPending() {
        transcription.removeAllPending()
        selection = selection.filter { queue.item($0) != nil }
    }

    func removeAll() {
        transcription.removeAllRemovable()
        selection = selection.filter { queue.item($0) != nil }
        if queue.items.isEmpty { lastOutcome = nil; addNotice = nil }
    }

    /// 完了した項目をまとめて削除する（保存し終えた結果を片付ける）
    func removeCompleted() {
        transcription.removeAllCompleted()
        selection = selection.filter { queue.item($0) != nil }
        if queue.items.isEmpty { lastOutcome = nil; addNotice = nil }
    }

    /// やり直す。編集・話者名・要約がある結果は消えるので、先に確認する。
    func retry(_ ids: Set<UUID>) {
        let annotated = queue.items.filter { ids.contains($0.id) && $0.status == .completed && !$0.annotations.isEmpty }
        if !annotated.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("retry.edited.title", annotated.count)
            alert.informativeText = L("retry.edited.message")
            alert.addButton(withTitle: L("action.retry"))
            alert.addButton(withTitle: L("common.cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        if transcription.retry(ids) > 0 { lastOutcome = nil }
    }

    func revealInFinder(_ ids: Set<UUID>) {
        let urls = queue.items.filter { ids.contains($0.id) }.map(\.url)
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    // MARK: 書き出し結果

    func present(_ outcome: ExportService.Outcome) {
        switch outcome {
        case .saved(let message): lastSaveMessage = message
        case .cancelled: break
        case .failed(let message): alert = AlertMessage(title: L("export.failed.title"), message: message)
        }
    }

    // MARK: 一括処理（処理そのものは TranscriptionService）

    func start() {
        guard canStart else { return }
        lastOutcome = nil
        lastSaveMessage = nil
        transcription.start(model: selectedModel, language: effectiveLanguage, decoding: whisperDecoding,
                            skipsSilence: skipsLongSilence,
                            onFinish: { [weak self] outcome in
                                guard let self, let outcome else { return }
                                lastOutcome = outcome
                                if settings.notifyBatchFinished {
                                    NotificationService.shared.post(title: L("notify.batch.title"), body: outcome.message, settings: settings)
                                }
                            },
                            onNotice: { [weak self] notice in
                                guard let self else { return }
                                addNotice = addNotice.map { $0 + "\n" + notice } ?? notice
                            })
    }

    func cancel() {
        transcription.cancel()
    }

    /// 処理中なら中止して、モデルの解放と一時ファイルの削除が終わるまで待つ（アプリ終了時に使う）
    func shutdown() async {
        models.cancelAllDownloads()
        let wasDownloading = linkImport.isDownloading
        linkImport.cancel()
        if wasDownloading { await linkImport.waitUntilFinished() }
        await plugins.deactivateAll()
        transcription.cancel()
        speakerTasks.values.forEach { $0.cancel() }
        for task in speakerTasks.values { await task.value }
        await runtime.ai.shutdownTextModel()
        await live.shutdown()
        mp3ExportTasks.values.forEach { $0.cancel() }
        await transcription.waitUntilFinished()
        for task in mp3ExportTasks.values { await task.value }
        ConversionWorkspace.removeOwnFiles()
        models.storage?.removeOwnDownloadFiles()
    }

    var hasActiveWork: Bool { isRunning || linkImport.isDownloading || !mp3ExportTasks.isEmpty || live.isActive || !speakerTasks.isEmpty }

    // MARK: 動画の音声を MP3 で保存（利用者が明示的に選んだときだけ）

    func saveMP3(for id: UUID) {
        guard let item = queue.item(id), mp3ExportTasks[id] == nil else { return }
        Task {
            guard let destination = await ExportService.chooseMP3Destination(for: item) else { return }
            // 保存先を選んでいる間に、ブックマークが更新されていることがある
            let item = queue.item(id) ?? item
            mp3Exports[id] = 0
            mp3ExportTasks[id] = Task {
                defer {
                    mp3Exports[id] = nil
                    mp3ExportTasks[id] = nil
                }
                var temp: URL?
                do {
                    let tempURL = try ConversionWorkspace.makeTemporaryMP3URL()
                    temp = tempURL
                    try await SecurityScopedAccess.withAccess(
                        url: item.url, bookmark: item.bookmark,
                        onRefresh: { transcription.applyRefreshedBookmark($0, to: id) }
                    ) { url in
                        // 一時フォルダと保存先の両方に空きがあるかを、変換を始める前に確かめる
                        // （進捗の表示の更新は間引く。変換の処理そのものは変えない）
                        let gate = ProgressGate()
                        try await MP3Converter.convert(source: url, destination: tempURL,
                                                       finalFolders: [destination.deletingLastPathComponent()]) { p in
                            guard gate.pass(p) else { return }
                            Task { @MainActor in
                                if let current = self.mp3Exports[id], p > current { self.mp3Exports[id] = p }
                            }
                        }
                    }
                    try ExportService.moveIntoPlace(tempURL, to: destination)
                    temp = nil
                    lastSaveMessage = L("mp3.saved", destination.lastPathComponent)
                } catch is CancellationError {
                    // 中止した場合は何も残さない
                } catch {
                    alert = AlertMessage(title: L("mp3.failed.title"),
                                         message: userFacingMessage(for: error, during: .writing(fileName: destination.lastPathComponent)))
                }
                if let temp { ConversionWorkspace.remove(temp) }
            }
        }
    }

    func cancelMP3Export(for id: UUID) {
        mp3ExportTasks[id]?.cancel()
    }
}
