import Foundation

public enum FilenameError: Error, Equatable, Sendable {
    case disallowedExtension(String)
}

/// Turns untrusted remote titles into a single, harmless path component.
public enum FilenameSanitizer {
    public static let allowedExtensions: Set<String> = [
        "mp4", "m4v", "mov", "webm", "mkv", "m4a", "mp3", "opus", "ogg", "aac", "flac", "wav",
    ]

    /// Leaves room for " (999)" + "." + extension inside the 255-byte APFS limit.
    public static let maxStemBytes = 200
    public static let fallbackStem = "Skim Download"

    public static func makeFilename(title: String, extension ext: String) throws(FilenameError) -> String {
        let cleanExt = try validateExtension(ext)
        return "\(sanitizeStem(title)).\(cleanExt)"
    }

    public static func validateExtension(_ ext: String) throws(FilenameError) -> String {
        let lowered = ext.lowercased()
        guard allowedExtensions.contains(lowered) else { throw .disallowedExtension(ext) }
        return lowered
    }

    public static func sanitizeStem(_ title: String, maxBytes: Int = maxStemBytes) -> String {
        // 1. Canonical composition so visually identical names compare equal.
        let normalized = title.precomposedStringWithCanonicalMapping

        // 2. Drop control / format (incl. bidi overrides like U+202E) / separators;
        //    map path separators and other risky ASCII to "-"; fold any whitespace to " ".
        var scalars = String.UnicodeScalarView()
        for scalar in normalized.unicodeScalars {
            // ZWNJ / ZWJ are needed by emoji sequences and several scripts; harmless in paths.
            if scalar == "\u{200C}" || scalar == "\u{200D}" {
                scalars.append(scalar)
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned:
                if scalar == "\t" || scalar == "\n" || scalar == "\r" { scalars.append(" ") }
                continue
            case .spaceSeparator, .lineSeparator, .paragraphSeparator:
                scalars.append(" ")
                continue
            default:
                break
            }
            switch scalar {
            case "/", "\\", ":", "\u{2215}", "\u{2044}", "\u{FF0F}", "\u{FF3C}":
                // "/" lookalikes too, to avoid "a∕..∕b"-style confusion in Finder.
                scalars.append("-")
            case "\u{FFFD}":
                continue
            default:
                scalars.append(scalar)
            }
        }
        var stem = String(scalars)

        // 3. Collapse runs of whitespace.
        stem = stem.split(whereSeparator: { $0 == " " }).joined(separator: " ")

        // 4. No hidden files, no "." / "..", no leading "-" or "~", no trailing dots/spaces.
        while let first = stem.first, first == "." || first == "-" || first == "~" || first == " " {
            stem.removeFirst()
        }
        while let last = stem.last, last == "." || last == " " {
            stem.removeLast()
        }

        // 5. Byte-limited truncation on Character boundaries (never splits a grapheme).
        if stem.utf8.count > maxBytes {
            var out = ""
            var used = 0
            for ch in stem {
                let n = ch.utf8.count
                if used + n > maxBytes { break }
                out.append(ch)
                used += n
            }
            stem = out
            while let last = stem.last, last == "." || last == " " { stem.removeLast() }
        }

        return stem.isEmpty ? fallbackStem : stem
    }
}
