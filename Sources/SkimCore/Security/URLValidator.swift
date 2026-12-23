import Foundation
import Darwin

/// A URL that has passed `URLValidator`. It can only be created by the validator,
/// so any API that takes a `ValidatedURL` cannot receive unchecked input.
public struct ValidatedURL: Sendable, Hashable, CustomStringConvertible {
    public let url: URL
    /// ASCII (punycode) host, lower-cased. This is the host yt-dlp will contact.
    public let host: String

    public var absoluteString: String { url.absoluteString }
    public var description: String { absoluteString }

    fileprivate init(url: URL, host: String) {
        self.url = url
        self.host = host
    }
}

public enum URLValidationError: Error, Equatable, Sendable {
    case empty
    case tooLong
    case illegalCharacter(UInt32)
    case malformedPercentEncoding
    case missingScheme
    case disallowedScheme(String)
    case unparseable
    case missingHost
    case credentialsNotAllowed
    case invalidHost
    case invalidPort
    case privateNetworkHost
}

public struct URLValidationPolicy: Sendable {
    public var maxLength: Int
    /// Loopback / RFC1918 / link-local / `.local` hosts are rejected unless this is true.
    public var allowPrivateNetwork: Bool

    public init(maxLength: Int = 2048, allowPrivateNetwork: Bool = false) {
        self.maxLength = maxLength
        self.allowPrivateNetwork = allowPrivateNetwork
    }

    public static let `default` = URLValidationPolicy()
}

/// Allow-list based URL validation. Only `http` / `https` with a real host survive.
///
/// The output URL is *rebuilt* from validated components (fragment and credentials are
/// dropped, scheme and host are canonicalised); the raw input string is never forwarded.
public enum URLValidator {
    public static let allowedSchemes: Set<String> = ["http", "https"]

    /// RFC 3986 unreserved + reserved + `%`. Any other ASCII byte is rejected.
    /// Non-ASCII is allowed only if it is not a control / format / separator scalar.
    private static let allowedASCII: Set<UInt8> = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=%".utf8
    )

    public static func validate(
        _ raw: String,
        policy: URLValidationPolicy = .default
    ) throws(URLValidationError) -> ValidatedURL {
        // Trim ASCII whitespace only: invisible Unicode (ZWSP, U+3000, BOM…) is rejected below,
        // never silently stripped.
        let input = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        guard !input.isEmpty else { throw .empty }
        guard input.utf8.count <= policy.maxLength else { throw .tooLong }

        try checkCharacters(input)
        try checkPercentEncoding(input)

        // Scheme is decided by the text before the FIRST colon, before Foundation sees it.
        guard let colon = input.firstIndex(of: ":") else { throw .missingScheme }
        let scheme = String(input[..<colon]).lowercased()
        guard allowedSchemes.contains(scheme) else { throw .disallowedScheme(scheme) }
        guard input[colon...].hasPrefix("://") else { throw .unparseable }

        guard let parsed = URLComponents(string: input) else { throw .unparseable }
        guard parsed.scheme?.lowercased() == scheme else { throw .unparseable }
        guard parsed.user == nil, parsed.password == nil else { throw .credentialsNotAllowed }

        guard var host = parsed.encodedHost?.lowercased(), !host.isEmpty else { throw .missingHost }
        if host.hasSuffix(".") { host.removeLast() }   // "localhost." → "localhost"
        guard !host.isEmpty else { throw .missingHost }
        try checkHost(host)

        if let port = parsed.port, !(1...65_535).contains(port) { throw .invalidPort }

        if !policy.allowPrivateNetwork, HostClassifier.isPrivateOrLocal(host) {
            throw .privateNetworkHost
        }

        var rebuilt = URLComponents()
        rebuilt.scheme = scheme
        rebuilt.encodedHost = host
        rebuilt.port = parsed.port
        rebuilt.percentEncodedPath = parsed.percentEncodedPath.isEmpty ? "/" : parsed.percentEncodedPath
        rebuilt.percentEncodedQuery = parsed.percentEncodedQuery
        // Fragment intentionally dropped: never sent to servers, only an injection surface.

        guard let url = rebuilt.url else { throw .unparseable }
        let final = url.absoluteString
        guard final.hasPrefix("\(scheme)://") else { throw .unparseable }

        // Paranoia: the canonical string must still satisfy the character allow-list.
        try checkCharacters(final)
        return ValidatedURL(url: url, host: host)
    }

    /// Convenience for UI code that only needs a yes/no.
    public static func isAcceptable(_ raw: String, policy: URLValidationPolicy = .default) -> Bool {
        (try? validate(raw, policy: policy)) != nil
    }

    // MARK: - Checks

    private static func checkCharacters(_ s: String) throws(URLValidationError) {
        for scalar in s.unicodeScalars {
            if scalar.isASCII {
                guard allowedASCII.contains(UInt8(scalar.value)) else {
                    throw .illegalCharacter(scalar.value)
                }
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .spaceSeparator, .lineSeparator, .paragraphSeparator,
                 .surrogate, .privateUse, .unassigned:
                throw .illegalCharacter(scalar.value)
            default:
                break
            }
            if scalar.value == 0xFFFD { throw .illegalCharacter(scalar.value) }
        }
    }

    private static func checkPercentEncoding(_ s: String) throws(URLValidationError) {
        let bytes = Array(s.utf8)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%") {
                guard i + 2 < bytes.count, bytes[i + 1].isHexDigit, bytes[i + 2].isHexDigit else {
                    throw .malformedPercentEncoding
                }
                // %00 (NUL) and other encoded control bytes are never legitimate here.
                let value = (bytes[i + 1].hexValue << 4) | bytes[i + 2].hexValue
                if value < 0x20 || value == 0x7F { throw .illegalCharacter(UInt32(value)) }
                i += 3
            } else {
                i += 1
            }
        }
    }

    private static func checkHost(_ host: String) throws(URLValidationError) {
        if host.hasPrefix("[") {
            guard host.hasSuffix("]"), HostClassifier.ipv6Bytes(host) != nil else { throw .invalidHost }
            return
        }
        guard host.utf8.count <= 253 else { throw .invalidHost }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            guard (1...63).contains(label.utf8.count) else { throw .invalidHost }
            guard label.utf8.allSatisfy({ $0.isASCIIAlphanumeric || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }),
                  label.first != "-", label.last != "-"
            else { throw .invalidHost }
        }
    }
}

/// Classifies hosts that point at the local machine or private networks.
enum HostClassifier {
    static func isPrivateOrLocal(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local")
            || h.hasSuffix(".internal") || h.hasSuffix(".home.arpa") {
            return true
        }
        if let v6 = ipv6Bytes(h) { return isPrivateIPv6(v6) }
        if let v4 = ipv4Address(h) { return isPrivateIPv4(v4) }
        return false
    }

    /// Uses `inet_aton`, which — like the resolvers yt-dlp ends up calling — also accepts
    /// shorthand forms such as `127.1`, `0x7f.0.0.1` and `2130706433`.
    static func ipv4Address(_ host: String) -> UInt32? {
        var addr = in_addr()
        let ok = host.withCString { inet_aton($0, &addr) }
        guard ok == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var h = host
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) } else { return nil }
        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }   // zone id
        var addr = in6_addr()
        let ok = h.withCString { inet_pton(AF_INET6, $0, &addr) }
        guard ok == 1 else { return nil }
        return withUnsafeBytes(of: addr) { Array($0) }
    }

    static func isPrivateIPv4(_ a: UInt32) -> Bool {
        func inRange(_ base: UInt32, _ bits: UInt32) -> Bool {
            let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << (32 - bits)
            return a & mask == base & mask
        }
        return inRange(0x0000_0000, 8)      // 0.0.0.0/8
            || inRange(0x0A00_0000, 8)      // 10/8
            || inRange(0x6440_0000, 10)     // 100.64/10 CGNAT
            || inRange(0x7F00_0000, 8)      // 127/8
            || inRange(0xA9FE_0000, 16)     // 169.254/16
            || inRange(0xAC10_0000, 12)     // 172.16/12
            || inRange(0xC000_0000, 24)     // 192.0.0/24
            || inRange(0xC0A8_0000, 16)     // 192.168/16
            || inRange(0xC612_0000, 15)     // 198.18/15
            || inRange(0xE000_0000, 4)      // multicast
            || inRange(0xF000_0000, 4)      // reserved + broadcast
    }

    static func isPrivateIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return true }
        if b.allSatisfy({ $0 == 0 }) { return true }                              // ::
        if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true }        // ::1
        if b[0] & 0xFE == 0xFC { return true }                                    // fc00::/7
        if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return true }                    // fe80::/10
        if b[0] == 0xFF { return true }                                           // multicast
        // IPv4-mapped ::ffff:a.b.c.d and IPv4-compatible ::a.b.c.d
        if b[0..<10].allSatisfy({ $0 == 0 }) && ((b[10] == 0xFF && b[11] == 0xFF) || (b[10] == 0 && b[11] == 0)) {
            let v4 = UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15])
            return isPrivateIPv4(v4)
        }
        // NAT64 64:ff9b::/96 embedding a private v4
        if b[0] == 0x00, b[1] == 0x64, b[2] == 0xFF, b[3] == 0x9B, b[4..<12].allSatisfy({ $0 == 0 }) {
            let v4 = UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15])
            return isPrivateIPv4(v4)
        }
        return false
    }
}

extension UInt8 {
    var isHexDigit: Bool {
        (48...57).contains(self) || (65...70).contains(self) || (97...102).contains(self)
    }
    var hexValue: UInt8 {
        switch self {
        case 48...57: self - 48
        case 65...70: self - 55
        case 97...102: self - 87
        default: 0
        }
    }
    var isASCIIAlphanumeric: Bool {
        (48...57).contains(self) || (65...90).contains(self) || (97...122).contains(self)
    }
}
