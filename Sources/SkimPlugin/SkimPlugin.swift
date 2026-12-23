import Foundation
import SkimBridge
import Synchronization
import WhisperBatchCore

/// Skim の機能を使うリンク取り込みプラグイン（アプリ側）。処理は SonaSkimHelper に頼む。
public final class SkimPlugin: LinkImportPlugin, @unchecked Sendable {
    public static let registration = PluginRegistration(
        id: "skim", nameKey: "plugin.skim.name", summaryKey: "plugin.skim.summary",
        kind: .linkImport { SkimPlugin() })

    private let connect: @Sendable () -> NSXPCConnection
    /// `lock` で守る
    private var connection: NSXPCConnection?
    private let lock = NSLock()
    private let receiver = ProgressReceiver()

    public convenience init() {
        self.init {
            NSXPCConnection(serviceName: SkimHelperName.service(
                appBundleID: Bundle.main.bundleIdentifier ?? "com.example.WhisperBatch"))
        }
    }

    /// テストでは匿名のリスナーへの接続を渡す
    init(connect: @escaping @Sendable () -> NSXPCConnection) {
        self.connect = connect
    }

    public func status() async throws -> LinkEngineStatus {
        try await call { helper, _, reply in helper.status(reply: reply) }
    }

    public func analyze(_ link: String) async throws -> LinkMedia {
        try await call { helper, job, reply in helper.analyze(job: job, link: link, reply: reply) }
    }

    public func fetch(_ link: String, target: LinkTarget, into file: URL,
                      progress: @escaping @Sendable (LinkProgress) -> Void) async throws -> String {
        let data = try JSONEncoder().encode(target)
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        return try await call(progress: progress) { helper, job, reply in
            helper.fetch(job: job, link: link, target: data, output: output, reply: reply)
        }
    }

    public func deactivate() async {
        let old = lock.withLock {
            defer { connection = nil }
            return connection
        }
        old?.invalidate()
    }

    // MARK: - XPC

    private func current() -> NSXPCConnection {
        lock.withLock {
            if let connection { return connection }
            let new = connect()
            new.remoteObjectInterface = NSXPCInterface(with: SkimHelperXPC.self)
            new.exportedInterface = NSXPCInterface(with: SkimHelperProgressXPC.self)
            new.exportedObject = receiver
            new.invalidationHandler = { [weak self, weak new] in
                guard let self else { return }
                lock.withLock { if connection === new { connection = nil } }
            }
            new.resume()
            connection = new
            return new
        }
    }

    /// ヘルパーを呼んで返答を待つ。呼び出し元のタスクがキャンセルされたら、ヘルパーにも中止を伝える。
    private func call<Value: Codable & Sendable>(
        progress: (@Sendable (LinkProgress) -> Void)? = nil,
        _ body: (any SkimHelperXPC, String, @escaping @Sendable (Data) -> Void) -> Void
    ) async throws -> Value {
        try Task.checkCancellation()
        let job = UUID().uuidString
        if let progress { receiver.handlers.withLock { $0[job] = progress } }
        defer { receiver.handlers.withLock { $0[job] = nil } }

        let connection = current()
        nonisolated(unsafe) let peer = connection
        let data: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // 返答と通信エラーのどちらか一方だけが呼ばれる
                let helper = connection.remoteObjectProxyWithErrorHandler { _ in
                    continuation.resume(throwing: LinkImportError.helperUnavailable)
                } as? any SkimHelperXPC
                guard let helper else {
                    continuation.resume(throwing: LinkImportError.helperUnavailable)
                    return
                }
                body(helper, job) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            (peer.remoteObjectProxy as? any SkimHelperXPC)?.cancel(job: job)
        }
        try Task.checkCancellation()
        return try SkimReply<Value>.decode(data)
    }
}

private final class ProgressReceiver: NSObject, SkimHelperProgressXPC, Sendable {
    let handlers = Mutex<[String: @Sendable (LinkProgress) -> Void]>([:])

    func progress(job: String, value: Data) {
        guard let progress = try? JSONDecoder().decode(LinkProgress.self, from: value) else { return }
        handlers.withLock { $0[job] }?(progress)
    }
}
