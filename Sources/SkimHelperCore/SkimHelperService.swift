import Foundation
import SkimBridge
import Synchronization
import WhisperBatchCore

/// XPC の 1 本の接続を受け持つ。接続が切れたら実行中の処理を止める。
public final class SkimHelperService: NSObject, SkimHelperXPC, Sendable {
    private let engine: SkimEngine
    private let jobs = Mutex<[String: Task<Void, Never>]>([:])
    private let report: @Sendable (String, Data) -> Void

    public init(engine: SkimEngine, report: @escaping @Sendable (String, Data) -> Void) {
        self.engine = engine
        self.report = report
    }

    public func status(reply: @escaping @Sendable (Data) -> Void) {
        Task { reply(SkimReply.success(await engine.status()).encoded()) }
    }

    public func analyze(job: String, link: String, reply: @escaping @Sendable (Data) -> Void) {
        run(job, reply: reply) { try await self.engine.analyze(link) }
    }

    public func fetch(job: String, link: String, target: Data, output: FileHandle,
                      reply: @escaping @Sendable (Data) -> Void) {
        run(job, reply: reply) {
            defer { try? output.close() }
            let target = try JSONDecoder().decode(LinkTarget.self, from: target)
            return try await self.engine.fetch(link, target: target, output: output) { [report = self.report] progress in
                if let data = try? JSONEncoder().encode(progress) { report(job, data) }
            }
        }
    }

    public func cancel(job: String) {
        jobs.withLock { $0[job] }?.cancel()
    }

    public func cancelAll() {
        jobs.withLock { $0.values.forEach { $0.cancel() } }
    }

    private func run<Value: Codable & Sendable>(_ job: String, reply: @escaping @Sendable (Data) -> Void,
                                                _ body: @escaping @Sendable () async throws -> Value) {
        jobs.withLock { jobs in
            jobs[job] = Task {
                let result: SkimReply<Value>
                do {
                    result = .success(try await body())
                } catch is CancellationError {
                    result = .cancelled
                } catch {
                    result = Task.isCancelled ? .cancelled : .failure(error as? LinkImportError ?? .downloadFailed(detail: error.localizedDescription))
                }
                self.jobs.withLock { $0[job] = nil }
                reply(result.encoded())
            }
        }
    }
}
