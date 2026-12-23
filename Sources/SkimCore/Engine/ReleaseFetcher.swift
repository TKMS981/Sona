import Foundation

public enum FetchError: Error, Equatable, Sendable {
    case disallowedURL(String)
    case httpStatus(Int)
    case tooLarge
    case transport(String)
}

/// Network access used by `BinaryManager`. Abstracted so tests can inject fixtures.
public protocol ReleaseFetching: Sendable {
    func data(from url: URL, maxBytes: Int) async throws -> Data
    /// Download to `destination` (must not exist). Implementations enforce `maxBytes`.
    func download(from url: URL, maxBytes: Int, to destination: URL) async throws
}

/// HTTPS-only fetcher pinned to GitHub hosts. Redirects to any other host are refused.
public struct GitHubReleaseFetcher: ReleaseFetching {
    public static let allowedHosts: Set<String> = [
        "api.github.com",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.connectionProxyDictionary = [:]
        config.httpAdditionalHeaders = ["User-Agent": "Skim-macOS"]
        session = URLSession(configuration: config)
    }

    public static func isAllowed(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased(), allowedHosts.contains(host),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443
        else { return false }
        return true
    }

    public func data(from url: URL, maxBytes: Int) async throws -> Data {
        guard Self.isAllowed(url) else { throw FetchError.disallowedURL(url.absoluteString) }
        var req = URLRequest(url: url)
        if url.host == "api.github.com" {
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        }
        let (bytes, response) = try await session.bytes(for: req, delegate: RedirectGuard())
        try Self.check(response, maxBytes: maxBytes)
        var out = Data()
        for try await b in bytes {
            out.append(b)
            if out.count > maxBytes { throw FetchError.tooLarge }
        }
        return out
    }

    public func download(from url: URL, maxBytes: Int, to destination: URL) async throws {
        guard Self.isAllowed(url) else { throw FetchError.disallowedURL(url.absoluteString) }
        let (tmp, response) = try await session.download(for: URLRequest(url: url), delegate: RedirectGuard())
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Self.check(response, maxBytes: maxBytes)
        let size = (try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size] as? Int) ?? Int.max
        guard size <= maxBytes else { throw FetchError.tooLarge }
        try FileManager.default.moveItem(at: tmp, to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    private static func check(_ response: URLResponse, maxBytes: Int) throws {
        guard let http = response as? HTTPURLResponse else { throw FetchError.transport("non-HTTP response") }
        if let final = http.url, !isAllowed(final) { throw FetchError.disallowedURL(final.absoluteString) }
        guard http.statusCode == 200 else { throw FetchError.httpStatus(http.statusCode) }
        if http.expectedContentLength > Int64(maxBytes) { throw FetchError.tooLarge }
    }
}

/// Refuses redirects that leave HTTPS or the GitHub host allow-list.
final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let url = request.url, GitHubReleaseFetcher.isAllowed(url) else { return nil }
        return request
    }
}
