import Foundation
import Observation
import PM5Wire

@MainActor @Observable
public final class BatchRun {
    public enum Status: Equatable { case ready, waitingForTag, replaceTag, writing, paused, failed, complete }
    public enum Outcome: String { case written, failed, skipped }

    public struct Result: Identifiable {
        public let id: Int
        public let row: BatchPlan.Row
        public let uid: String?
        public let outcome: Outcome
        public let detail: String
        public let time: Date
    }

    public let plan: BatchPlan
    public private(set) var results: [Result] = []
    public private(set) var status = Status.ready
    public private(set) var failure: String?
    public private(set) var isRunning = false
    public private(set) var writtenCount = 0
    public private(set) var skippedCount = 0
    private var index: Int
    /// Tags whose row was written and verified. They are never written again in this batch.
    @ObservationIgnored private var usedUIDs: Set<String> = []
    /// Each tag a failed write stopped on, with the row it stopped on. Such a tag may be half-written, so it may
    /// try that same row again, but no other row for the rest of the batch.
    @ObservationIgnored private var failedTags: [String: Int] = [:]

    public init(plan: BatchPlan) {
        self.plan = plan
        index = plan.rows.firstIndex { $0.content != nil } ?? plan.rows.endIndex
        if index == plan.rows.endIndex { status = .complete }
    }

    public var isComplete: Bool { current == nil }
    public var current: BatchPlan.Row? { index < plan.rows.endIndex ? plan.rows[index] : nil }

    public func skipFailedRow() {
        guard !isRunning, failure != nil, let row = current, let last = results.last, last.outcome == .failed else { return }
        if let uid = last.uid {
            usedUIDs.insert(uid)
            failedTags[uid] = nil
        }
        append(row, uid: last.uid, outcome: .skipped, detail: "Skipped")
        skippedCount += 1
        advance()
        status = isComplete ? .complete : .paused
    }

    public func csv() -> Data {
        let formatter = ISO8601DateFormatter()
        var csv = "row,name,content,tag_uid,result,time_utc\r\n"
        for result in results {
            let row = result.row
            // Keep leading zeroes and spell out that the UID is hexadecimal, as in the inventory export.
            let uid = result.uid.map { "0x\($0)" } ?? ""
            let time = formatter.string(from: result.time)
            csv += "\(row.number),\(Self.cell(row.name)),\(Self.cell(row.value)),\(uid),"
                + "\(Self.cell(result.detail)),\(time)\r\n"
        }
        return Data(csv.utf8)
    }

    private static func cell(_ value: String) -> String {
        let first = value.unicodeScalars.first
        let ignored = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        let leading = value.unicodeScalars.first { !ignored.contains($0) }
        let needsPrefix = first.map { $0 == "\t" || $0 == "\r" || $0 == "\n" } == true
            || leading.map { "=+-@＝＋－＠".unicodeScalars.contains($0) } == true
        return "\"" + (needsPrefix ? "'" : "") + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    fileprivate func begin() {
        isRunning = true
        failure = nil
        show(.waitingForTag)
    }

    fileprivate func finish() {
        isRunning = false
        show(isComplete ? .complete : failure == nil ? .paused : .failed)
    }

    fileprivate func show(_ status: Status) { if self.status != status { self.status = status } }
    /// The tag on the PM5 now may write this row, unless one of its rows was written or it failed another row.
    fileprivate func needsDifferentTag(_ uid: String) -> Bool {
        guard !usedUIDs.contains(uid) else { return true }
        // A tag that failed a row may retry only that row.
        if let failedRow = failedTags[uid], failedRow != current?.number { return true }
        return false
    }

    fileprivate func recordWrite(_ row: BatchPlan.Row, uid: String) {
        usedUIDs.insert(uid)
        append(row, uid: uid, outcome: .written, detail: "Written and verified")
        writtenCount += 1
        advance()
    }

    fileprivate func recordFailure(_ row: BatchPlan.Row, uid: String?, reason: String) {
        failure = reason
        if let uid { failedTags[uid] = row.number }
        append(row, uid: uid, outcome: .failed, detail: reason)
    }

    private func append(_ row: BatchPlan.Row, uid: String?, outcome: Outcome, detail: String) {
        results.append(Result(id: results.count, row: row, uid: uid, outcome: outcome, detail: detail, time: Date()))
    }

    private func advance() {
        failure = nil
        index += 1
        while index < plan.rows.endIndex, plan.rows[index].content == nil { index += 1 }
    }
}

extension PM5USBSession {
    public func runBatch(_ batch: BatchRun, feedback: @escaping (BatchRun.Outcome) -> Void = { _ in }) {
        guard state == .connected, operation == nil, batch.plan.canStart,
              !batch.isComplete, !batch.isRunning else { return }
        batch.begin()
        run("Writing batch", canStop: true) { [self] in
            defer { batch.finish() }
            try await writeBatch(batch, feedback: feedback)
        }
    }

    private func writeBatch(_ batch: BatchRun, feedback: (BatchRun.Outcome) -> Void) async throws {
        guard supports(PM5TypeA.reader) else {
            throw PM5FeatureError.invalidResponse("This PM5’s firmware can’t write NFC Type 2 tags.")
        }
        while !stopRequested, state == .connected, let row = batch.current, let content = row.content {
            var uid: String?
            backup = nil
            do {
                guard let found = try await nextBatchTag(batch) else { return }
                uid = found.uid
                let selected = try await selectBatchTag(found, minimum: row.minimumTag)
                guard !stopRequested else { return }
                batch.show(.writing)
                // Its memory is saved before the first write, so the same tag may try this row again.
                _ = try await io.writeNDEF(content, to: selected) { original in
                    self.backup = try MemoryFile(original).save(in: self.backupFolder)
                }
                batch.recordWrite(row, uid: selected.uid)
                feedback(.written)
                operation?.progress = ""
                batch.show(batch.isComplete ? .complete : .replaceTag)
            } catch {
                if state == .disconnected, uid == nil { return }
                let reason = backup == nil ? error.localizedDescription
                    : IncompleteWrite(reason: error).localizedDescription
                batch.recordFailure(row, uid: uid, reason: reason)
                feedback(.failed)
                if state == .connected { try await turnFieldOff() }
                return
            }
            if state == .connected { try await turnFieldOff() }
        }
    }

    private func nextBatchTag(_ batch: BatchRun) async throws -> Tag? {
        while !stopRequested, state == .connected {
            if let found = try await batchTag() {
                guard !stopRequested else { return nil }
                if !batch.needsDifferentTag(found.uid) { return found }
                batch.show(.replaceTag)
            } else {
                batch.show(.waitingForTag)
            }
            try await Task.sleep(for: .milliseconds(180))
        }
        return nil
    }

    private func batchTag() async throws -> Tag? {
        if let tag = try await io.probeA() { return .typeA(tag) }
        if !stopRequested, supports(PM5Command.hf15Command), let tag = try await io.probeV() { return .typeV(tag) }
        return nil
    }

    private func selectBatchTag(_ found: Tag, minimum: PM5NTAGModel?) async throws -> ISO14443ATag {
        guard found.isType2 else { throw BatchTagError.unsupported }
        let selected = try await io.selectType2()
        guard selected.uid == found.uid else {
            let message = "The tag changed before writing. Leave one tag on the PM5 and try again."
            throw PM5FeatureError.invalidResponse(message)
        }
        let reply = try await request(PM5TypeA.reader, payload: PM5TypeA.getVersion())
        let response = try PM5TypeAResponse(reply: reply)
        guard let version = try? response.type2Version(), let model = PM5NTAGModel(version: version) else {
            throw BatchTagError.unsupported
        }
        guard let minimum, model.capacityByte >= minimum.capacityByte else { throw BatchTagError.tooSmall }
        return selected
    }

    private enum BatchTagError: LocalizedError {
        case unsupported, tooSmall

        var errorDescription: String? {
            switch self {
            case .unsupported: return "This tag isn’t supported. Use an NTAG213, NTAG215 or NTAG216."
            case .tooSmall:
                return "This tag is too small for the row. Use the size shown in the preview or a larger tag."
            }
        }
    }
}
