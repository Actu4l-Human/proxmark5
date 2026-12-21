import Foundation

protocol PM5TraceProcessing: Sendable {
    func process(_ bytes: Data, asHFA: Bool) async throws -> PM5ProcessedTrace
}

struct PM5ProcessedTrace: Sendable {
    let records: [PM5TraceRecord]
    let analysis: [PM5TraceFrameAnalysis]
    let isHFA: Bool
}

/// Actor isolation keeps CPU-heavy trace interpretation off the UI executor.
actor PM5TraceProcessor: PM5TraceProcessing {
    private let beforeProcessing: @Sendable () -> Void

    init(beforeProcessing: @escaping @Sendable () -> Void = {}) {
        self.beforeProcessing = beforeProcessing
    }

    func process(_ bytes: Data, asHFA: Bool) async throws -> PM5ProcessedTrace {
        try Task.checkCancellation()
        beforeProcessing()
        try Task.checkCancellation()
        let records = try PM5Trace.decode(bytes, checkCancellation: { try Task.checkCancellation() })
        let analysis = asHFA
            ? try PM5TraceAnalysis.hf14a(records, checkCancellation: { try Task.checkCancellation() })
            : []
        try Task.checkCancellation()
        return PM5ProcessedTrace(records: records, analysis: analysis, isHFA: asHFA)
    }
}
