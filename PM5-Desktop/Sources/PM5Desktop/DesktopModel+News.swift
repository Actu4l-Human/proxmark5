import Foundation
import Observation
import PM5DesktopCore

extension DesktopModel {
    struct FirmwareNewsScope: Equatable {
        let checkout: UpdaterCheckout?
        let automatic: Bool
    }

    var firmwareNewsScope: FirmwareNewsScope {
        FirmwareNewsScope(checkout: checkout, automatic: news.automatic)
    }

    func monitorFirmwareNews() async {
        guard !demo else { return }
        await news.monitor(checkout)
    }

    func checkFirmwareNews() async {
        guard !demo, let checkout else { return }
        news.select(checkout)
        await news.check(manually: true)
    }
}

@MainActor @Observable
final class DesktopFirmwareNews {
    struct Notice {
        let reviewedUpdate: FirmwareNews.Pin?
        let officialRelease: FirmwareNews.Release?
        var isEmpty: Bool { reviewedUpdate == nil && officialRelease == nil }
    }

    var automatic: Bool {
        didSet { defaults.set(automatic, forKey: Self.automaticKey) }
    }
    private(set) var report: FirmwareNews.Report?
    private(set) var lastSuccessfulCheck: Date?
    private(set) var failed = false
    private(set) var checkout: UpdaterCheckout?
    var isChecking: Bool { request != nil }

    var notice: Notice {
        Notice(reviewedUpdate: report?.reviewedUpdate.flatMap { update in
            dismissedReview.map { $0 >= update.reviewed } == true ? nil : update
        }, officialRelease: report?.officialRelease.flatMap { release in
            dismissedRelease.map { $0 >= release.published } == true ? nil : release
        })
    }

    private static let automaticKey = "FirmwareNewsAutomatic"
    private static let lastAttemptKey = "FirmwareNewsLastAttempt"
    private static let lastSuccessKey = "FirmwareNewsLastSuccess"
    private static let dismissedReviewKey = "FirmwareNewsDismissedReview"
    private static let dismissedReleaseKey = "FirmwareNewsDismissedRelease"
    private static let day: TimeInterval = 86_400

    private let defaults: UserDefaults
    private let checker: FirmwareNews
    private let now: () -> Date
    private var lastAttempt: Date?
    private var dismissedReview: Date?
    private var dismissedRelease: Date?
    private var request: Task<FirmwareNews.Report, Error>?

    private struct SavedCheck: Codable {
        let report: FirmwareNews.Report
        let checkedAt: Date
    }

    init(defaults: UserDefaults, checker: FirmwareNews = .live, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.checker = checker
        self.now = now
        automatic = defaults.object(forKey: Self.automaticKey) as? Bool ?? true
        lastAttempt = defaults.object(forKey: Self.lastAttemptKey) as? Date
        dismissedReview = defaults.object(forKey: Self.dismissedReviewKey) as? Date
        dismissedRelease = defaults.object(forKey: Self.dismissedReleaseKey) as? Date
    }

    func select(_ checkout: UpdaterCheckout?) {
        guard self.checkout != checkout else { return }
        request?.cancel()
        request = nil
        self.checkout = checkout
        report = nil
        lastSuccessfulCheck = nil
        failed = false
        guard let checkout, let data = defaults.data(forKey: Self.lastSuccessKey), data.count <= 4096,
              let saved = try? JSONDecoder().decode(SavedCheck.self, from: data),
              let pin = try? FirmwareNews.Pin.read(in: checkout), saved.report.pin == pin else { return }
        report = saved.report
        lastSuccessfulCheck = saved.checkedAt
    }

    func monitor(_ checkout: UpdaterCheckout?) async {
        guard !Task.isCancelled else { return }
        select(checkout)
        guard checkout != nil else { return }
        while automatic && self.checkout == checkout && !Task.isCancelled {
            let delay = nextAutomaticDelay
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            } else if let request {
                _ = await request.result
            } else {
                await check(manually: false)
            }
        }
    }

    private var nextAutomaticDelay: TimeInterval {
        guard let lastAttempt else { return 0 }
        return max(0, min(Self.day, lastAttempt.addingTimeInterval(Self.day).timeIntervalSince(now())))
    }

    func check(manually: Bool) async {
        guard let checkout, request == nil, !Task.isCancelled,
              manually || (automatic && nextAutomaticDelay == 0) else { return }
        let started = now()
        lastAttempt = started
        defaults.set(started, forKey: Self.lastAttemptKey)
        failed = false
        let work = Task { [checker] in
            try Task.checkCancellation()
            let pin = try FirmwareNews.Pin.read(in: checkout)
            return try await checker.check(pin: pin)
        }
        request = work
        let result = await withTaskCancellationHandler {
            await work.result
        } onCancel: { work.cancel() }
        guard request == work else { return }
        request = nil
        guard !Task.isCancelled, !work.isCancelled else { return }
        switch result {
        case .success(let report):
            let checkedAt = now()
            self.report = report
            lastSuccessfulCheck = checkedAt
            let saved = SavedCheck(report: report, checkedAt: checkedAt)
            if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: Self.lastSuccessKey) }
        case .failure:
            failed = true
        }
    }

    func dismissNotice() {
        let notice = notice
        if let reviewed = notice.reviewedUpdate?.reviewed {
            dismissedReview = reviewed
            defaults.set(reviewed, forKey: Self.dismissedReviewKey)
        }
        if let published = notice.officialRelease?.published {
            dismissedRelease = published
            defaults.set(published, forKey: Self.dismissedReleaseKey)
        }
    }
}
