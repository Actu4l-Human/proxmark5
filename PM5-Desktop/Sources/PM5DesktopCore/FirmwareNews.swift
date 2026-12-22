import Foundation

public struct FirmwareNews: Sendable {
    public struct Pin: Codable, Equatable, Sendable {
        public let commit: String
        public let reviewed: Date

        public static func read(in checkout: UpdaterCheckout) throws -> Self {
            try checkout.assertUnchanged()
            let url = checkout.directory.appendingPathComponent("upstream.json")
            return try decodeManifest(checkout.readArtifact(url, limit: FirmwareNews.bodyLimit))
        }

        fileprivate static func decodeManifest(_ data: Data) throws -> Self {
            let manifest = try FirmwareNews.decode(Manifest.self, data)
            guard manifest.pm5.repository == FirmwareNews.repository,
                  let commit = FirmwareNews.commitID(manifest.pm5.commit) else { throw Failure.malformed }
            return try Self(commit: commit, reviewed: FirmwareNews.date(manifest.reviewed, format: "yyyy-MM-dd"))
        }
    }

    public struct Release: Codable, Sendable {
        public let tag: String
        public let published: Date
    }

    public struct Report: Codable, Sendable {
        public let pin: Pin
        public let reviewedUpdate: Pin?
        public let changeCount: Int
        public let latestChange: Date?
        public let officialRelease: Release?

        public var comparisonURL: URL {
            URL(string: "https://github.com/\(FirmwareNews.repository)/compare/\(pin.commit)...master")!
        }
    }

    public enum Failure: Error, Equatable {
        case http(Int)
        case tooLarge
        case malformed
        case untrustedURL
    }

    public typealias Fetch = @Sendable (URL) async throws -> (Data, HTTPURLResponse)

    private static let repository = "RfidResearchGroup/proxmark3"
    private static let api = "https://api.github.com/repos/\(repository)"
    private static let manifestURL = URL(
        string: "https://raw.githubusercontent.com/Actu4l-Human/proxmark5/main/PM5-Updates/upstream.json"
    )!
    private static let bodyLimit = 128 * 1024
    private static let timeout: TimeInterval = 10
    private static let day: TimeInterval = 86_400
    private let fetch: Fetch

    public init(fetch: @escaping Fetch) { self.fetch = fetch }

    public static var live: Self { Self { try await fetchFromGitHub($0) } }

    public func check(pin: Pin) async throws -> Report {
        async let published = manifest()
        async let release = latestRelease(after: pin.reviewed)
        async let official = changes(since: pin.commit)

        let publishedPin = try await published
        let isNewer = publishedPin.reviewed > pin.reviewed && publishedPin.commit != pin.commit
        let (count, date) = try await official
        return try await Report(pin: pin, reviewedUpdate: isNewer ? publishedPin : nil, changeCount: count,
                                latestChange: date, officialRelease: release)
    }

    private func manifest() async throws -> Pin {
        try await Pin.decodeManifest(body(Self.manifestURL))
    }

    private func changes(since commit: String) async throws -> (Int, Date?) {
        let latest = try await body(URL(string: "\(Self.api)/commits?sha=master&per_page=1")!)
        let commits = try Self.decode([Commit].self, latest)
        guard commits.count == 1, let head = commits.first, let tip = Self.commitID(head.sha) else {
            throw Failure.malformed
        }
        let date = try Self.timestamp(head.commit.committer.date)
        guard tip != commit else { return (0, nil) }

        // A frozen head keeps the count and date consistent. GitHub only includes changed files on page 1.
        let comparison = try await body(URL(string: "\(Self.api)/compare/\(commit)...\(tip)?per_page=1&page=2")!)
        let count = try Self.decode(Comparison.self, comparison).aheadBy
        guard count >= 0 else { throw Failure.malformed }
        return (count, count == 0 ? nil : date)
    }

    private func latestRelease(after review: Date) async throws -> Release? {
        let data: Data
        do {
            data = try await body(URL(string: "\(Self.api)/releases/latest")!)
        } catch Failure.http(404) { return nil }
        let release = try Self.decode(GitHubRelease.self, data)
        let published = try Self.timestamp(release.publishedAt)
        let tag = Self.cleanTag(release.tagName)
        guard !release.draft, !release.prerelease, !tag.isEmpty else { throw Failure.malformed }
        // The manifest records a UTC day, not a time within it.
        guard published >= review.addingTimeInterval(Self.day) else { return nil }
        return Release(tag: tag, published: published)
    }

    private func body(_ url: URL) async throws -> Data {
        let (data, reply) = try await fetch(url)
        guard let destination = reply.url, Self.permits(destination) else { throw Failure.untrustedURL }
        guard reply.statusCode == 200 else { throw Failure.http(reply.statusCode) }
        guard data.count <= Self.bodyLimit else { throw Failure.tooLarge }
        return data
    }

    private static func permits(_ url: URL) -> Bool {
        url.scheme == "https" && (url.host == "api.github.com" || url.host == "raw.githubusercontent.com")
            && url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }

    private static func fetchFromGitHub(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        guard permits(url) else { throw Failure.untrustedURL }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        if url.host == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        }
        let (bytes, response) = try await session.bytes(for: request)
        guard let reply = response as? HTTPURLResponse else { throw Failure.malformed }
        guard reply.statusCode == 200 else { return (Data(), reply) }
        guard reply.expectedContentLength <= bodyLimit else { throw Failure.tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < bodyLimit else { throw Failure.tooLarge }
            data.append(byte)
        }
        return (data, reply)
    }

    // No redirects are needed by the fixed endpoints. In particular, never follow one to another host.
    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
            -> (URLSession.AuthChallengeDisposition, URLCredential?) { Self.disposition(for: challenge) }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
            -> (URLSession.AuthChallengeDisposition, URLCredential?) { Self.disposition(for: challenge) }

        private static func disposition(for challenge: URLAuthenticationChallenge)
            -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            (challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws -> Value {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(type, from: data)
        } catch { throw Failure.malformed }
    }

    private static func commitID(_ value: String) -> String? {
        guard value.utf8.count == 40,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        return value.lowercased()
    }

    private static func date(_ value: String, format: String) throws -> Date {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = format
        guard let result = parser.date(from: value), parser.string(from: result) == value else {
            throw Failure.malformed
        }
        return result
    }

    private static func timestamp(_ value: String) throws -> Date {
        try date(value, format: "yyyy-MM-dd'T'HH:mm:ss'Z'")
    }

    private static func cleanTag(_ value: String) -> String {
        let excluded = CharacterSet.controlCharacters.union(.newlines)
        let safe = value.unicodeScalars.lazy.filter { !excluded.contains($0) }
        return String(String.UnicodeScalarView(safe.prefix(80))).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Project: Decodable { let repository: String; let commit: String }
    private struct Manifest: Decodable { let reviewed: String; let pm5: Project }

    private struct Committer: Decodable { let date: String }
    private struct Metadata: Decodable { let committer: Committer }
    private struct Commit: Decodable { let sha: String; let commit: Metadata }
    private struct Comparison: Decodable { let aheadBy: Int }

    private struct GitHubRelease: Decodable {
        let tagName: String
        let publishedAt: String
        let draft: Bool
        let prerelease: Bool
    }
}
