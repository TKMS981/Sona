import AVFoundation
import Foundation
import SkimCore
import WhisperBatchCore
@testable import SkimHelperCore

/// テストでは、リポジトリの Localization フォルダから文字列を読み込み、日本語表示にそろえる
enum TestLocalization {
    private static let loaded: Void = {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Localization")
        Localizer.shared.loadTables(fromDirectory: directory)
        Localizer.shared.setLanguage(.japanese)
    }()

    static func setUp() { _ = loaded }
}

/// 偽の yt-dlp（シェルスクリプト）を Homebrew と同じ配置に置いた環境。ネットワークには接続しない。
///
/// リンクのパスで振る舞いを変える（/video, /drm, /login, /unsupported, /gone, /broken, /playlist, /live, /webm, /slow）。
struct FakeTools {
    let root: URL
    let locations: EngineLocations

    init(ffmpeg: Bool = false, ytdlp: Bool = true) throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("skim-test-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let prefix = root.appendingPathComponent("brew")
        try fm.createDirectory(at: prefix.appendingPathComponent("bin"), withIntermediateDirectories: true)
        locations = EngineLocations(managedDirectory: root.appendingPathComponent("managed"),
                                    stateDirectory: root.appendingPathComponent("state"),
                                    homebrewPrefixes: [prefix.path],
                                    yoinksDirectory: root.appendingPathComponent("yoinks"))
        let audio = root.appendingPathComponent("fixture.m4a")
        try Self.writeTone(to: audio, seconds: 2)
        if ytdlp { try install("yt-dlp", Self.ytDlpScript(fixture: audio.path), in: prefix) }
        if ffmpeg { try install("ffmpeg", "#!/bin/sh\nexit 0\n", in: prefix) }
    }

    /// 解析（--dump-single-json）のために yt-dlp を起動した回数
    var metadataRuns: Int {
        let log = root.appendingPathComponent("brew/Cellar/yt-dlp/1/bin/metadata-runs")
        return (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").count ?? 0
    }

    func engine() -> SkimEngine { SkimEngine(locations: locations, workRoot: root) }

    func remove() { try? FileManager.default.removeItem(at: root) }

    private func install(_ name: String, _ script: String, in prefix: URL) throws {
        let fm = FileManager.default
        let cellar = prefix.appendingPathComponent("Cellar/\(name)/1/bin")
        try fm.createDirectory(at: cellar, withIntermediateDirectories: true)
        let file = cellar.appendingPathComponent(name)
        try Data(script.utf8).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        try fm.createSymbolicLink(at: prefix.appendingPathComponent("bin/\(name)"), withDestinationURL: file)
    }

    static func writeTone(to url: URL, seconds: Double) throws {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
                                       AVNumberOfChannelsKey: 1]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let frames = AVAudioFrameCount(seconds * 44_100)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0 ..< Int(frames) { buffer.floatChannelData![0][i] = sin(Float(i) * 0.06) * 0.2 }
        try file.write(from: buffer)
    }

    private static func ytDlpScript(fixture: String) -> String {
        #"""
        #!/bin/sh
        for a; do url="$a"; done
        case "$*" in
          *--version*) echo 2026.11.23; exit 0 ;;
        esac
        fail() { echo "ERROR: $1" >&2; exit 1; }
        case "$url" in
          */drm) fail "[x] abc: This video is DRM protected" ;;
          */login) fail "[x] abc: Private video. Sign in if you've been granted access" ;;
          */unsupported) fail "Unsupported URL: $url" ;;
          */gone) fail "[x] abc: Unable to download webpage: HTTP Error 404: Not Found" ;;
        esac
        case "$*" in
          *--dump-single-json*)
            echo x >> "$(dirname "$0")/metadata-runs"
            case "$url" in
              */playlist) echo '{"_type":"playlist","title":"list","entries":[{},{}]}' ;;
              */live) echo '{"id":"l","title":"Live","is_live":true,"formats":[]}' ;;
              */webm) echo '{"id":"w","title":"WebM only","duration":2,"formats":[{"format_id":"251","ext":"webm","vcodec":"none","acodec":"opus","abr":128}]}' ;;
              *) echo '{"id":"v","title":"テスト動画 Ver. 2","duration":2,"extractor_key":"Fake","formats":[
        {"format_id":"139","ext":"m4a","vcodec":"none","acodec":"mp4a.40.5","abr":48,"tbr":48},
        {"format_id":"140","ext":"m4a","vcodec":"none","acodec":"mp4a.40.2","abr":128,"tbr":128},
        {"format_id":"18","ext":"mp4","vcodec":"avc1.42001E","acodec":"mp4a.40.2","height":360,"tbr":500},
        {"format_id":"137","ext":"mp4","vcodec":"avc1.640028","acodec":"none","height":1080,"tbr":2500}]}' | tr -d '\n' ;;
            esac
            exit 0 ;;
        esac
        case "$url" in */broken) fail "unable to download video data: Connection reset by peer" ;; esac
        case "$url" in */slow) sleep 30 ;; esac
        dir=""; ext=m4a; prev=""
        for a; do
          case "$prev" in
            --paths) case "$a" in home:*) dir="${a#home:}" ;; esac ;;
            --audio-format) ext="$a" ;;
            -f) case "$a" in 18|137*) ext=mp4 ;; esac; echo "selector=$a" >&2 ;;
          esac
          prev="$a"
        done
        cp '\#(fixture)' "$dir/media.$ext"
        echo 'SKIM1:PROG:downloading|50|100|NA|1000|1|139|NA|NA'
        echo "SKIM1:FILE:\"$dir/media.$ext\""
        """#
    }
}
