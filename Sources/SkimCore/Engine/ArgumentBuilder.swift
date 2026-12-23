import Foundation

/// Version-gated yt-dlp features.
public struct YtDlpCapabilities: Sendable, Hashable {
    /// `--no-plugin-dirs` (added in 2025.02.19).
    public var supportsNoPluginDirs: Bool

    public init(supportsNoPluginDirs: Bool) {
        self.supportsNoPluginDirs = supportsNoPluginDirs
    }

    /// Parses `yt-dlp --version` output (`2025.10.22`, `2025.10.22.123456` for nightly).
    public init(versionString: String) {
        let parts = versionString.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".").prefix(3).compactMap { Int($0) }
        if parts.count == 3 {
            supportsNoPluginDirs = (parts[0], parts[1], parts[2]) >= (2025, 2, 19)
        } else {
            supportsNoPluginDirs = false
        }
    }
}

/// Builds yt-dlp argv arrays.
///
/// Invariants (enforced by construction and covered by tests):
/// * The URL is always the **last** element and is always preceded by `--`.
/// * Every other element is either a literal from this file, a `FormatSelector`,
///   a path from `VerifiedBinary` / `WorkDirectory`, or the value of `--referer`, which
///   can only come from a `ValidatedURL` (never `--add-headers`: no free-form headers).
/// * `--ignore-config` is always first, so user / system config files (which could
///   contain `--exec`) are never loaded.
public enum ArgumentBuilder {
    public static let progressPrefix = "SKIM1:PROG:"
    public static let filepathPrefix = "SKIM1:FILE:"

    /// Options Skim must never emit. Used by the self-check below and by tests.
    public static let forbiddenOptions: Set<String> = [
        "--exec", "--exec-before-download", "--netrc", "--netrc-location", "--netrc-cmd",
        "--cookies", "--cookies-from-browser", "--load-info-json", "--batch-file", "-a",
        "--config-locations", "--plugin-dirs", "--username", "--password", "-u", "-p",
        "--external-downloader-args", "--downloader-args", "--postprocessor-args", "--ppa",
        "--use-postprocessor", "-o", "--output", "--add-headers", "--add-header",
    ]

    /// The only header Skim ever sets, and only from a `ValidatedURL`.
    public static let refererOption = "--referer"

    static func common(_ caps: YtDlpCapabilities, referer: ValidatedURL?) -> [String] {
        var a = ["--ignore-config"]
        if caps.supportsNoPluginDirs { a.append("--no-plugin-dirs") }
        a += ["--no-playlist", "--no-cache-dir", "--socket-timeout", "30"]
        // Some hosts (embedded players, raw HLS / DASH manifests) answer 403 without the
        // embedding page as Referer. The value is a ValidatedURL: no other text reaches here.
        if let referer { a += [refererOption, referer.absoluteString] }
        return a
    }

    public static func version() -> [String] {
        ["--ignore-config", "--version"]
    }

    public static func metadata(
        url: ValidatedURL,
        referer: ValidatedURL? = nil,
        capabilities caps: YtDlpCapabilities
    ) -> [String] {
        var a = common(caps, referer: referer)
        // --flat-playlist: a playlist link returns its entry list in seconds (and Skim
        // reports it) instead of resolving every video. Single videos are unaffected.
        a += ["--dump-single-json", "--skip-download", "--no-warnings", "--flat-playlist"]
        return terminate(a, url: url)
    }

    public static func download(
        url: ValidatedURL,
        referer: ValidatedURL? = nil,
        selector: FormatSelector,
        mode: DownloadMode,
        workDirectory: WorkDirectory,
        ffmpeg: VerifiedBinary?,
        capabilities caps: YtDlpCapabilities
    ) -> [String] {
        var a = common(caps, referer: referer)
        a += [
            "-f", selector.argument,
            // Integrity: yt-dlp's default is to *skip* fragments it cannot fetch and still
            // report success, silently leaving gaps in HLS / DASH downloads.
            "--abort-on-unavailable-fragments",
            // Retry with exponential back-off (1 s → 20 s) instead of yt-dlp's default
            // immediate retries, so a short network drop does not exhaust them.
            "--retries", "10",
            "--fragment-retries", "10",
            "--retry-sleep", "http:exp=1:20",
            "--retry-sleep", "fragment:exp=1:20",
            "--paths", "home:\(workDirectory.url.path)",
            "--paths", "temp:\(workDirectory.url.path)",
            // Fixed template: remote titles never become path components inside yt-dlp.
            // Skim renames the result itself after sanitising (see SafeDestination.place).
            "--output", "media.%(ext)s",
            "--no-mtime",
            "--no-simulate",
            "--newline",
            "--progress",
            "--progress-template",
            // Field 7 names the stream being downloaded (multi-stream jobs are weighted by
            // size; `info` is that stream's format dict). Fields 8–9 are HLS / DASH fragment
            // counters: early in a fragmented download yt-dlp's byte estimate equals the
            // bytes received (it reads "100 %"), so fragments bound the ratio instead.
            "download:\(progressPrefix)%(progress.status)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s|%(progress.eta)s|%(info.format_id)s|%(progress.fragment_index)s|%(progress.fragment_count)s",
            // `j` = JSON-encode, so any byte in the path is escaped and the line is unambiguous.
            "--print", "after_move:\(filepathPrefix)%(filepath)j",
        ]
        if let ffmpeg {
            a += ["--ffmpeg-location", ffmpeg.url.path]
        }
        switch mode {
        case .video(let container):
            if ffmpeg != nil {
                a += [
                    "--merge-output-format", container.rawValue,
                    "--remux-video", container.rawValue,
                ]
            }
        case .videoAsDelivered:
            if ffmpeg != nil {
                // Only matters if streams must be merged: first container that fits wins.
                a += ["--merge-output-format", "mp4/mkv"]
            }
        case .audio(let format):
            a += ["--extract-audio", "--audio-format", format.rawValue]
            if format == .mp3 {
                a += ["--audio-quality", "320K"]
            }
        }
        return terminate(a, url: url)
    }

    /// Appends `--` and then the URL as the final element.
    private static func terminate(_ options: [String], url: ValidatedURL) -> [String] {
        options + ["--", url.absoluteString]
    }

    /// Structural self-check used before every launch. Returns false if the argv
    /// violates any invariant (defence in depth against future code changes).
    public static func isWellFormed(_ argv: [String], url: ValidatedURL) -> Bool {
        guard argv.count >= 2, argv.last == url.absoluteString, argv[argv.count - 2] == "--" else { return false }
        guard argv.first == "--ignore-config" else { return false }
        guard argv.filter({ $0 == "--" }).count == 1 else { return false }
        guard !argv.contains(where: { $0.contains("\0") }) else { return false }
        let options = argv.dropLast(2)
        // "--output" is emitted exactly once, by us, with the fixed template.
        for (i, arg) in options.enumerated() where forbiddenOptions.contains(arg) {
            guard arg == "--output", i + 1 < options.count,
                  options[options.index(options.startIndex, offsetBy: i + 1)] == "media.%(ext)s"
            else { return false }
        }
        guard options.filter({ $0 == "--output" }).count <= 1 else { return false }
        // "--referer" at most once, and its value must be a canonical ValidatedURL string.
        let refererIndices = options.indices.filter { options[$0] == refererOption }
        guard refererIndices.count <= 1 else { return false }
        if let i = refererIndices.first {
            let v = options.index(after: i)
            guard v < options.endIndex,
                  let referer = try? URLValidator.validate(options[v]),
                  referer.absoluteString == options[v]
            else { return false }
        }
        return true
    }
}
