import Foundation
import XCTest
@testable import PM5Desktop
@testable import PM5DesktopCore

@MainActor
final class FirmwareNewsTests: XCTestCase {
    private static let reviewed = String(repeating: "a", count: 40)
    private static let upstream = String(repeating: "b", count: 40)
    private static let published = String(repeating: "c", count: 40)
    private static let later = String(repeating: "d", count: 40)
    private static let reviewDay = "2026-12-20"

    func testSamePinAndNoOfficialChangesAreNotNews() async throws {
        let checkout = try localCheckout()
        let report = try await checker(published: Self.manifest(Self.reviewed, "2026-12-22"), count: 0).check(
            pin: FirmwareNews.Pin.read(in: checkout)
        )
        XCTAssertNil(report.reviewedUpdate)
        XCTAssertNil(report.officialRelease)
        XCTAssertNil(report.latestChange)
        XCTAssertEqual(report.changeCount, 0)
    }

    func testOfficialTipAlreadyAtReviewedPinNeedsNoCompareRequest() async throws {
        let pin = try FirmwareNews.Pin.read(in: localCheckout())
        let report = try await checker(tip: Self.reviewed).check(pin: pin)
        XCTAssertEqual(report.changeCount, 0)
        XCTAssertNil(report.latestChange)
    }

    func testLaterReviewedPinAndOfficialChangesAreDistinguished() async throws {
        let report = try await checker(published: Self.manifest(Self.published, "2026-12-21"), count: 42).check(
            pin: FirmwareNews.Pin.read(in: localCheckout())
        )
        XCTAssertEqual(report.reviewedUpdate?.commit, Self.published)
        XCTAssertEqual(report.changeCount, 42)
        XCTAssertEqual(report.latestChange, ISO8601DateFormatter().date(from: "2026-12-21T18:02:00Z"))
        XCTAssertNil(report.officialRelease)
    }

    func testAnOlderOrSameDayPublishedPinIsNotNewer() async throws {
        let pin = try FirmwareNews.Pin.read(in: localCheckout())
        for date in ["2026-12-19", "2026-12-20"] {
            let report = try await checker(published: Self.manifest(Self.published, date)).check(pin: pin)
            XCTAssertNil(report.reviewedUpdate)
        }
    }

    func testReleaseUsesPublicationDateAndSanitizesTheTag() async throws {
        let pin = try FirmwareNews.Pin.read(in: localCheckout())
        let sameDay = try await checker(release: Self.release("v4", "2026-12-20T23:59:59Z")).check(pin: pin)
        XCTAssertNil(sameDay.officialRelease)
        let dirtyTag = "v4\u{001B}\u{202E}\u{2028}\n" + String(repeating: "x", count: 100)
        let later = try await checker(release: Self.release(dirtyTag, "2026-12-21T01:00:00Z")).check(pin: pin)
        XCTAssertEqual(later.officialRelease?.tag, "v4" + String(repeating: "x", count: 78))
        XCTAssertNil(later.reviewedUpdate)
    }

    func testDismissalSurvivesRelaunchAndAllowsNewerNotices() async throws {
        let checkout = try localCheckout()
        let defaults = try isolatedDefaults()
        let first = checker(published: Self.manifest(Self.published, "2026-12-21"),
                            release: Self.release("v4", "2026-12-21T01:00:00Z"))
        let news = DesktopFirmwareNews(defaults: defaults, checker: first)
        news.select(checkout)
        await news.check(manually: true)
        XCTAssertNotNil(news.notice.reviewedUpdate)
        XCTAssertNotNil(news.notice.officialRelease)
        news.dismissNotice()
        XCTAssertTrue(news.notice.isEmpty)

        let next = checker(published: Self.manifest(Self.later, "2026-12-22"),
                           release: Self.release("v4", "2026-12-21T01:00:00Z"))
        let relaunched = DesktopFirmwareNews(defaults: defaults, checker: next)
        relaunched.select(checkout)
        XCTAssertNotNil(relaunched.report)
        XCTAssertTrue(relaunched.notice.isEmpty)
        await relaunched.check(manually: true)
        XCTAssertEqual(relaunched.notice.reviewedUpdate?.commit, Self.later)
        XCTAssertNil(relaunched.notice.officialRelease)
    }

    func testAutomaticAttemptsAreLimitedAcrossLaunchesEvenAfterFailure() async throws {
        let checkout = try localCheckout()
        let defaults = try isolatedDefaults()
        let current = Date(timeIntervalSince1970: 2_000_000_000)
        let failed = DesktopFirmwareNews(defaults: defaults, checker: checker(status: 429), now: { current })
        failed.select(checkout)
        await failed.check(manually: false)
        XCTAssertTrue(failed.failed)
        XCTAssertNil(failed.lastSuccessfulCheck)

        let tooSoon = DesktopFirmwareNews(defaults: defaults, checker: checker(), now: { current.addingTimeInterval(86_399) })
        tooSoon.select(checkout)
        await tooSoon.check(manually: false)
        XCTAssertNil(tooSoon.lastSuccessfulCheck)

        let followingDay = current.addingTimeInterval(86_400)
        let due = DesktopFirmwareNews(defaults: defaults, checker: checker(), now: { followingDay })
        due.select(checkout)
        await due.check(manually: false)
        XCTAssertEqual(due.lastSuccessfulCheck, followingDay)
        XCTAssertFalse(due.failed)
    }

    func testToggleOffStaysOffAndAllowsCheckNowOnlyWithATrustedFolder() async throws {
        let checkout = try localCheckout()
        let defaults = try isolatedDefaults()
        let initial = DesktopFirmwareNews(defaults: defaults, checker: checker())
        XCTAssertTrue(initial.automatic)
        initial.automatic = false
        let news = DesktopFirmwareNews(defaults: defaults, checker: checker())
        XCTAssertFalse(news.automatic)
        await news.check(manually: true)
        XCTAssertNil(news.lastSuccessfulCheck)
        news.select(checkout)
        await news.check(manually: false)
        XCTAssertNil(news.lastSuccessfulCheck)
        await news.check(manually: true)
        XCTAssertNotNil(news.lastSuccessfulCheck)
    }

    func testRemovingTrustCancelsAnInFlightCheckAndClearsItsState() async throws {
        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (hold, release) = AsyncStream<Void>.makeStream()
        let (cancellation, signalCancellation) = AsyncStream<Bool>.makeStream()
        let fetch = checker(count: 42) { url in
            guard url.host == "raw.githubusercontent.com" else { return }
            signalStart.yield(())
            var wait = hold.makeAsyncIterator()
            _ = await wait.next()
            signalCancellation.yield(Task.isCancelled)
        }
        let news = DesktopFirmwareNews(defaults: try isolatedDefaults(), checker: fetch)
        news.select(try localCheckout())
        let task = Task { await news.check(manually: true) }
        var starts = started.makeAsyncIterator()
        _ = await starts.next()
        news.select(nil)
        release.finish()
        await task.value
        signalStart.finish()
        signalCancellation.finish()
        var observations = cancellation.makeAsyncIterator()
        let wasCancelled = await observations.next()
        XCTAssertEqual(wasCancelled, true)
        XCTAssertFalse(news.isChecking)
        XCTAssertNil(news.report)
        XCTAssertNil(news.lastSuccessfulCheck)
        XCTAssertFalse(news.failed)
    }

    func testFailedCheckRetainsLastSuccessfulDateAndReport() async throws {
        let checkout = try localCheckout()
        let defaults = try isolatedDefaults()
        let firstDate = Date(timeIntervalSince1970: 2_000_000_000)
        let first = DesktopFirmwareNews(defaults: defaults, checker: checker(count: 42), now: { firstDate })
        first.select(checkout)
        await first.check(manually: true)
        XCTAssertEqual(first.report?.changeCount, 42)

        let failing = DesktopFirmwareNews(defaults: defaults, checker: checker(status: 500))
        failing.select(checkout)
        await failing.check(manually: true)
        XCTAssertTrue(failing.failed)
        XCTAssertEqual(failing.lastSuccessfulCheck, firstDate)
        XCTAssertEqual(failing.report?.changeCount, 42)
    }

    func testHTTPServerErrorsAndRateLimitsDoNotProduceAReport() async throws {
        let pin = try FirmwareNews.Pin.read(in: localCheckout())
        for status in [403, 429, 500] {
            await rejects(.http(status)) { try await self.checker(status: status).check(pin: pin) }
        }
    }

    func testOversizedMalformedAndForeignResponsesAreRejected() async throws {
        let pin = try FirmwareNews.Pin.read(in: localCheckout())
        await rejects(.tooLarge) {
            try await self.checker(published: Data(repeating: 0x20, count: 256 * 1024)).check(pin: pin)
        }
        await rejects(.malformed) {
            try await self.checker(published: Self.manifest(Self.published, "2026-02-30")).check(pin: pin)
        }
        await rejects(.malformed) {
            try await self.checker(published: Self.manifest("../master", "2026-12-22")).check(pin: pin)
        }
        await rejects(.malformed) {
            try await self.checker(release: Data(#"{"tag_name":"v4","published_at":"tomorrow"}"#.utf8)).check(pin: pin)
        }
        await rejects(.untrustedURL) {
            try await self.checker(finalURL: URL(string: "https://example.invalid/redirect")!).check(pin: pin)
        }
    }

    func testRedirectDelegateRefusesForeignDestinationBeforeRequest() async throws {
        let source = try XCTUnwrap(URL(string: "https://api.github.com/start"))
        let destination = try XCTUnwrap(URL(string: "https://example.invalid/redirect"))
        let response = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: 302, httpVersion: nil,
                                                    headerFields: ["Location": destination.absoluteString]))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let redirected = await FirmwareNews.NoRedirects().urlSession(
            session, task: session.dataTask(with: source), willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: destination)
        )
        XCTAssertNil(redirected)
    }

    private func rejects(_ expected: FirmwareNews.Failure, _ operation: () async throws -> FirmwareNews.Report,
                         file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await operation()
            XCTFail("Expected the check to fail", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? FirmwareNews.Failure, expected, file: file, line: line)
        }
    }

    private func localCheckout() throws -> UpdaterCheckout {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("PM5-Updates", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try Data("# unused\n".utf8).write(to: folder.appendingPathComponent("update.py"))
        try Data("# unused\n".utf8).write(to: folder.appendingPathComponent("pm5usb.py"))
        try Self.manifest(Self.reviewed, Self.reviewDay).write(to: folder.appendingPathComponent("upstream.json"))
        return try UpdaterCheckout.validate(root)
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "PM5Desktop.FirmwareNewsTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func checker(published: Data? = nil, count: Int = 0, release: Data? = nil, status: Int = 200,
                         finalURL: URL? = nil, tip: String? = nil,
                         beforeFetch: @escaping @Sendable (URL) async -> Void = { _ in }) -> FirmwareNews {
        let published = published ?? Self.manifest(Self.reviewed, Self.reviewDay)
        let reviewedCommit = Self.reviewed
        let upstreamCommit = tip ?? Self.upstream
        return FirmwareNews { url in
            await beforeFetch(url)
            let body: Data
            let code: Int
            switch url.absoluteString {
            case "https://raw.githubusercontent.com/Actu4l-Human/proxmark5/main/PM5-Updates/upstream.json":
                (body, code) = (published, status)
            case "https://api.github.com/repos/RfidResearchGroup/proxmark3/commits?sha=master&per_page=1":
                (body, code) = (Data("""
                [{"sha":"\(upstreamCommit)","commit":{"committer":{"date":"2026-12-21T18:02:00Z"}}}]
                """.utf8), 200)
            case "https://api.github.com/repos/RfidResearchGroup/proxmark3/compare/\(reviewedCommit)...\(upstreamCommit)?per_page=1&page=2"
                where upstreamCommit != reviewedCommit:
                (body, code) = (Data(#"{"ahead_by":\#(count),"commits":[]}"#.utf8), 200)
            case "https://api.github.com/repos/RfidResearchGroup/proxmark3/releases/latest":
                (body, code) = (release ?? Data(), release == nil ? 404 : 200)
            default:
                throw URLError(.unsupportedURL)
            }
            guard let response = HTTPURLResponse(url: finalURL ?? url, statusCode: code, httpVersion: nil, headerFields: nil)
            else { throw URLError(.badServerResponse) }
            return (body, response)
        }
    }

    private static func manifest(_ commit: String, _ reviewed: String) -> Data {
        Data(#"{"reviewed":"\#(reviewed)","pm5":{"repository":"RfidResearchGroup/proxmark3","commit":"\#(commit)"}}"#.utf8)
    }

    private static func release(_ tag: String, _ publishedAt: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["tag_name": tag, "published_at": publishedAt,
                                                     "draft": false, "prerelease": false])
    }
}

