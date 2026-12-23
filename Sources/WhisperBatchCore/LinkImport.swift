import Foundation

/// 取り込みに使う外部ツールの状態
public struct LinkEngineStatus: Codable, Equatable, Sendable {
    /// yt-dlp のバージョン（見つからない・使えないなら nil）
    public var ytDlpVersion: String?
    public var ytDlpPath: String?
    public var hasFFmpeg: Bool

    public init(ytDlpVersion: String?, ytDlpPath: String?, hasFFmpeg: Bool) {
        self.ytDlpVersion = ytDlpVersion
        self.ytDlpPath = ytDlpPath
        self.hasFFmpeg = hasFFmpeg
    }
}

/// 調べたリンクの内容
public struct LinkMedia: Codable, Equatable, Sendable {
    public var title: String
    public var duration: Double?
    public var site: String?
    /// 保存できる動画の高さ（大きい順）。nil は解像度が分からない「元の画質」
    public var videoHeights: [Int?]
    /// 保存できる音声の形式（拡張子）。ffmpeg がなければ空
    public var audioFormats: [String]

    public init(title: String, duration: Double?, site: String?, videoHeights: [Int?], audioFormats: [String]) {
        self.title = title
        self.duration = duration
        self.site = site
        self.videoHeights = videoHeights
        self.audioFormats = audioFormats
    }
}

/// 何を取り込むか
public enum LinkTarget: Codable, Hashable, Sendable {
    /// 文字起こし用の音声（このアプリで読める形式）
    case transcription
    /// 動画を保存する（高さ。nil は元の画質）
    case video(height: Int?)
    /// 音声を保存する（mp3 / wav / m4a / flac）
    case audio(format: String)
}

public struct LinkProgress: Codable, Equatable, Sendable {
    public enum Stage: String, Codable, Sendable { case analyzing, downloading, converting }

    public var stage: Stage
    /// 0...1。分からなければ nil
    public var fraction: Double?

    public init(stage: Stage, fraction: Double? = nil) {
        self.stage = stage
        self.fraction = fraction
    }
}

/// リンクの取り込みの失敗。表示文は表示言語に合わせて作る。
public enum LinkImportError: Error, Codable, Equatable, Sendable {
    case invalidURL
    case privateNetwork
    case unsupportedSite
    case playlist
    case liveStream
    /// ログイン・会員登録・年齢確認・購入が必要（回避はしない）
    case signInRequired
    case drmProtected
    case unavailable
    case toolMissing
    case toolUntrusted
    case ffmpegRequired
    case downloadFailed(detail: String)
    /// ヘルパーと通信できない
    case helperUnavailable
}

extension LinkImportError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidURL: L("link.error.invalidURL")
        case .privateNetwork: L("link.error.privateNetwork")
        case .unsupportedSite: L("link.error.unsupportedSite")
        case .playlist: L("link.error.playlist")
        case .liveStream: L("link.error.liveStream")
        case .signInRequired: L("link.error.signInRequired")
        case .drmProtected: L("link.error.drm")
        case .unavailable: L("link.error.unavailable")
        case .toolMissing: L("link.error.toolMissing")
        case .toolUntrusted: L("link.error.toolUntrusted")
        case .ffmpegRequired: L("link.error.ffmpegRequired")
        case .downloadFailed(let detail): L("link.error.downloadFailed", detail)
        case .helperUnavailable: L("link.error.helperUnavailable")
        }
    }
}
