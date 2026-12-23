import Foundation
import WhisperBatchCore

/// アプリと SonaSkimHelper（サンドボックス外の XPC サービス）の間の取り決め。
///
/// ヘルパーはサンドボックスの外で動くので、受け取るのは「リンクの文字列」と「何を取り込むか」だけにする。
/// ファイルのパスや外部ツールの引数は受け取らない。結果は、アプリが開いたファイルハンドルに書く。
@objc public protocol SkimHelperXPC {
    func status(reply: @escaping @Sendable (Data) -> Void)
    func analyze(job: String, link: String, reply: @escaping @Sendable (Data) -> Void)
    func fetch(job: String, link: String, target: Data, output: FileHandle, reply: @escaping @Sendable (Data) -> Void)
    func cancel(job: String)
}

/// ヘルパーからアプリへの進捗の通知
@objc public protocol SkimHelperProgressXPC {
    func progress(job: String, value: Data)
}

/// 返答（成功の値か、失敗の理由）
public enum SkimReply<Value: Codable & Sendable>: Codable, Sendable {
    case success(Value)
    case failure(LinkImportError)
    case cancelled

    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    public static func decode(_ data: Data) throws -> Value {
        guard let reply = try? JSONDecoder().decode(Self.self, from: data) else {
            throw LinkImportError.helperUnavailable
        }
        switch reply {
        case .success(let value): return value
        case .failure(let error): throw error
        case .cancelled: throw CancellationError()
        }
    }
}

public enum SkimHelperName {
    /// ヘルパーの Bundle ID は、アプリの Bundle ID に付ける（build-app.sh と同じ規則）
    public static func service(appBundleID: String) -> String { appBundleID + ".SkimHelper" }
}
