import Foundation
import SkimBridge
import Synchronization
import Testing
import WhisperBatchCore
import WhisperBatchEngine
@testable import SkimHelperCore
@testable import SkimPlugin

private let link = "https://example.com/video"

private final class StubPlugin: LinkImportPlugin {
    let deactivated = Mutex(false)
    func status() async throws -> LinkEngineStatus { .init(ytDlpVersion: nil, ytDlpPath: nil, hasFFmpeg: false) }
    func analyze(_ link: String) async throws -> LinkMedia { throw LinkImportError.unsupportedSite }
    func fetch(_ link: String, target: LinkTarget, into file: URL,
               progress: @escaping @Sendable (LinkProgress) -> Void) async throws -> String { "m4a" }
    func deactivate() async { deactivated.withLock { $0 = true } }
}

@MainActor
@Suite("プラグインの読み込み")
struct PluginRegistryTests {
    private let suite = "plugin-test-\(UUID().uuidString)"

    @Test func registeredPluginIsCreatedOnlyWhenUsedAndCanBeDisabled() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let made = Mutex<[StubPlugin]>([])
        let registration = PluginRegistration(id: "stub", nameKey: "n", summaryKey: "s", kind: .linkImport {
            let plugin = StubPlugin()
            made.withLock { $0.append(plugin) }
            return plugin
        })
        let registry = PluginRegistry(registrations: [registration], defaults: defaults)

        #expect(registry.hasLinkImport)
        #expect(made.withLock { $0.isEmpty }, "使うまで作らない")
        let first = try #require(registry.linkImport())
        #expect(registry.linkImport() === first)

        registry.setEnabled("stub", false)
        #expect(!registry.hasLinkImport)
        #expect(registry.linkImport() == nil)
        let stub = try #require(made.withLock { $0.first })
        for _ in 0 ..< 100 where !stub.deactivated.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(stub.deactivated.withLock { $0 })

        // 無効の設定は残る
        #expect(!PluginRegistry(registrations: [registration], defaults: defaults).isEnabled("stub"))
        registry.setEnabled("stub", true)
        #expect(registry.linkImport() != nil)
        #expect(made.withLock { $0.count } == 2)
    }

    @Test func noRegistrationsMeansNoFeature() {
        let registry = PluginRegistry(registrations: [])
        #expect(!registry.hasLinkImport)
        #expect(registry.linkImport() == nil)
    }

    @Test func skimRegistrationProvidesALinkImporter() {
        let registry = PluginRegistry(registrations: [SkimPlugin.registration],
                                      defaults: UserDefaults(suiteName: suite)!)
        #expect(registry.linkImport() is SkimPlugin)
    }
}

@Suite("Skim の処理（偽の yt-dlp）", .serialized)
struct SkimEngineTests {
    init() { TestLocalization.setUp() }

    private func output(_ tools: FakeTools) throws -> (URL, FileHandle) {
        let url = tools.root.appendingPathComponent("out-\(UUID().uuidString)")
        try Data().write(to: url)
        return (url, try FileHandle(forWritingTo: url))
    }

    @Test func analyzeListsOnlyWhatWorksWithoutFFmpeg() async throws {
        let tools = try FakeTools()
        defer { tools.remove() }
        let media = try await tools.engine().analyze(link)
        #expect(media.title == "テスト動画 Ver. 2")
        #expect(media.duration == 2)
        #expect(media.videoHeights == [360], "結合が必要な 1080p は出さない")
        #expect(media.audioFormats.isEmpty)
    }

    @Test func analyzeWithFFmpegOffersMergingAndAudio() async throws {
        let tools = try FakeTools(ffmpeg: true)
        defer { tools.remove() }
        let media = try await tools.engine().analyze(link)
        #expect(media.videoHeights == [1080, 360])
        #expect(media.audioFormats == ["mp3", "wav", "m4a", "flac"])
    }

    @Test(arguments: [false, true])
    func fetchesReadableAudioForTranscription(ffmpeg: Bool) async throws {
        let tools = try FakeTools(ffmpeg: ffmpeg)
        defer { tools.remove() }
        let (url, handle) = try output(tools)
        let stages = Mutex<[LinkProgress]>([])
        let ext = try await tools.engine().fetch(link, target: .transcription, output: handle) { p in
            stages.withLock { $0.append(p) }
        }
        try handle.close()
        #expect(ext == "m4a")
        #expect(try await MediaInspector.inspect(url.renamed("m4a")).kind == .audio)
        #expect(stages.withLock { $0.contains { $0.stage == .downloading && $0.fraction == 0.5 } })
    }

    @Test func fetchRightAfterAnalyzeDoesNotAnalyzeAgain() async throws {
        let tools = try FakeTools()
        defer { tools.remove() }
        let engine = tools.engine()
        _ = try await engine.analyze(link)
        let (_, handle) = try output(tools)
        _ = try await engine.fetch(link, target: .transcription, output: handle) { _ in }
        #expect(tools.metadataRuns == 1)
    }

    @Test func webmOnlyNeedsFFmpeg() async throws {
        let tools = try FakeTools()
        defer { tools.remove() }
        let (_, handle) = try output(tools)
        await #expect(throws: LinkImportError.ffmpegRequired) {
            _ = try await tools.engine().fetch("https://example.com/webm", target: .transcription, output: handle) { _ in }
        }
    }

    @Test(arguments: [
        ("not a url", LinkImportError.invalidURL),
        ("file:///etc/passwd", .invalidURL),
        ("https://user:pass@example.com/a", .invalidURL),
        ("http://192.168.0.1/a", .privateNetwork),
        ("https://www.youtube.com/playlist?list=abc", .playlist),
        ("https://example.com/playlist", .playlist),
        ("https://example.com/live", .liveStream),
        ("https://example.com/drm", .drmProtected),
        ("https://example.com/login", .signInRequired),
        ("https://example.com/unsupported", .unsupportedSite),
        ("https://example.com/gone", .unavailable),
    ])
    func analyzeFailuresAreClassified(link: String, expected: LinkImportError) async throws {
        let tools = try FakeTools()
        defer { tools.remove() }
        await #expect(throws: expected) { _ = try await tools.engine().analyze(link) }
        #expect(!(expected.errorDescription ?? "").hasPrefix("link.error"), "日本語の文がある")
    }

    @Test func downloadFailureKeepsTheReason() async throws {
        let tools = try FakeTools()
        defer { tools.remove() }
        let (_, handle) = try output(tools)
        do {
            _ = try await tools.engine().fetch("https://example.com/broken", target: .transcription, output: handle) { _ in }
            Issue.record("失敗するはず")
        } catch let LinkImportError.downloadFailed(detail) {
            #expect(detail.contains("Connection reset"))
        }
    }

    @Test func missingYtDlp() async throws {
        let tools = try FakeTools(ytdlp: false)
        defer { tools.remove() }
        let engine = tools.engine()
        await #expect(throws: LinkImportError.toolMissing) { _ = try await engine.analyze(link) }
        #expect(await engine.status().ytDlpVersion == nil)
    }
}

/// 匿名の XPC リスナーで、アプリ側のプラグインとヘルパー側のサービスを実際の XPC でつなぐ
private final class Loopback: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    let listener = NSXPCListener.anonymous()
    private let engine: SkimEngine

    init(engine: SkimEngine) {
        self.engine = engine
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: SkimHelperXPC.self)
        connection.remoteObjectInterface = NSXPCInterface(with: SkimHelperProgressXPC.self)
        nonisolated(unsafe) let peer = connection
        connection.exportedObject = SkimHelperService(engine: engine) { job, data in
            (peer.remoteObjectProxy as? any SkimHelperProgressXPC)?.progress(job: job, value: data)
        }
        connection.resume()
        return true
    }

    func plugin() -> SkimPlugin {
        let endpoint = listener.endpoint
        return SkimPlugin { NSXPCConnection(listenerEndpoint: endpoint) }
    }
}

/// ファイルの中身だけを確かめる文字起こし（モデルを使わない）
private final class LengthTranscriber: Transcriber {
    func transcribe(fileURL: URL, options: TranscriptionOptions,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> Transcript {
        let reader = try await AudioSampleReader(url: fileURL)
        var total = 0
        while true {
            let chunk = try await reader.read(maxFrames: 16_000)
            total += chunk.count
            if chunk.count < 16_000 { break }
        }
        return Transcript(segments: [.init(start: 0, end: Double(total) / 16_000, text: "取り込んだ音声")], language: "ja")
    }
}

@Suite("URL → 音声 → 文字起こし", .serialized)
struct LinkToTranscriptTests {
    init() { TestLocalization.setUp() }

    @MainActor
    @Test func throughXPCIntoTheExistingQueue() async throws {
        let tools = try FakeTools()
        defer { tools.remove() }
        let loopback = Loopback(engine: tools.engine())
        let plugin = loopback.plugin()
        let workspace = TemporaryWorkspace(base: tools.root.appendingPathComponent("links"))

        let media = try await plugin.analyze(link)
        let file = try await LinkDownloads.fetch(link, target: .transcription, name: media.title, plugin: plugin,
                                                 workspace: workspace) { _ in }
        #expect(file.lastPathComponent == "テスト動画 Ver. 2.m4a")

        let service = TranscriptionService(loadTranscriber: { _, _ in LengthTranscriber() })
        let report = service.add(await SecurityScopedAccess.prepareCandidates([file]))
        let id = try #require(report.added.first)
        service.start(model: ModelCatalog.all[0], language: .japanese)
        await service.waitUntilFinished()

        let item = try #require(service.queue.item(id))
        #expect(item.status == .completed, "\(item.status)")
        let segment = try #require(item.transcript?.segments.first)
        #expect(segment.text == "取り込んだ音声")
        #expect(abs(segment.end - 2) < 0.3)
        #expect(item.exportContext.title == "テスト動画 Ver. 2")
        await plugin.deactivate()
    }

    @Test func errorsAndCancellationCrossXPCAndLeaveNothing() async throws {
        let tools = try FakeTools()
        defer { tools.remove() }
        let loopback = Loopback(engine: tools.engine())
        let plugin = loopback.plugin()
        let workspace = TemporaryWorkspace(base: tools.root.appendingPathComponent("links"))

        await #expect(throws: LinkImportError.unsupportedSite) {
            _ = try await plugin.analyze("https://example.com/unsupported")
        }

        let clock = ContinuousClock()
        let start = clock.now
        let task = Task {
            try await LinkDownloads.fetch("https://example.com/slow", target: .transcription, name: "x",
                                          plugin: plugin, workspace: workspace) { _ in }
        }
        try await Task.sleep(for: .seconds(2))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(clock.now - start < .seconds(15), "yt-dlp を止めて戻る")
        #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.directory().path).isEmpty)
        await plugin.deactivate()
    }

    @Test func unreachableHelperIsReported() async {
        let plugin = SkimPlugin { NSXPCConnection(serviceName: "local.sona.no-such-service") }
        await #expect(throws: LinkImportError.helperUnavailable) { _ = try await plugin.analyze(link) }
    }
}

private extension URL {
    /// MediaInspector は拡張子で種類を判断するので、名前を付け直す
    func renamed(_ ext: String) throws -> URL {
        let target = appendingPathExtension(ext)
        try FileManager.default.copyItem(at: self, to: target)
        return target
    }
}
