import Foundation
import WhisperBatchCore

extension TemporaryWorkspace {
    /// リンクから取り込んだファイル（プロセスごと。終了時と次回の起動時に消す）
    public static let linkDownloads = TemporaryWorkspace(
        base: FileManager.default.temporaryDirectory.appendingPathComponent("Sona-Links", isDirectory: true))
}

/// リンクの取り込み: プラグインに一時ファイルへ書かせて、内容に合う名前を付ける。
public enum LinkDownloads {
    /// ヘルパーが返してよい拡張子
    static let extensions: Set<String> = ["mp4", "m4v", "mov", "webm", "mkv", "m4a", "mp3", "opus", "ogg", "aac", "flac", "wav"]

    public static func removeAbandonedFiles() { TemporaryWorkspace.linkDownloads.removeAbandoned() }
    public static func removeOwnFiles() { TemporaryWorkspace.linkDownloads.removeOwnFiles() }

    /// - Parameter name: ファイル名（拡張子を除く。パスに使えない文字は取り除いたもの）
    /// - Returns: 取り込んだファイル。失敗・中止のときは何も残さない。
    public static func fetch(_ link: String, target: LinkTarget, name: String, plugin: any LinkImportPlugin,
                             workspace: TemporaryWorkspace = .linkDownloads,
                             progress: @escaping @Sendable (LinkProgress) -> Void) async throws -> URL {
        // 同じ題名でもぶつからないよう、取り込みごとに別のフォルダに置く
        let folder = try workspace.directory().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let partial = folder.appendingPathComponent("download.part")
            try Data().write(to: partial, options: [.withoutOverwriting])
            let ext = try await plugin.fetch(link, target: target, into: partial, progress: progress)
            try Task.checkCancellation()
            guard extensions.contains(ext) else { throw LinkImportError.downloadFailed(detail: "." + ext) }
            let file = folder.appendingPathComponent("\(DragExportWorkspace.sanitizedFileName(name)).\(ext)")
            try FileManager.default.moveItem(at: partial, to: file)
            return file
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}
