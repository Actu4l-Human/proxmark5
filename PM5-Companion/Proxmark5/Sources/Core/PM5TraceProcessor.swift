import Foundation

protocol PM5TraceProcessing: Sendable {
    func process(_ bytes: Data, asHFA: Bool) async throws -> PM5ProcessedTrace
}

public struct PM5ProcessedTrace: Sendable {
    public let records: [PM5TraceRecord]
    public let analysis: [PM5TraceFrameAnalysis]
    public let isHFA: Bool
}

/// Actor isolation keeps CPU-heavy trace interpretation off the UI executor.
public actor PM5TraceProcessor: PM5TraceProcessing {
    private let beforeProcessing: @Sendable () -> Void

    public init() { beforeProcessing = {} }

    init(beforeProcessing: @escaping @Sendable () -> Void) {
        self.beforeProcessing = beforeProcessing
    }

    public func process(_ bytes: Data, asHFA: Bool) async throws -> PM5ProcessedTrace {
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

extension PM5Trace {
    public static func reportedLength(in debugText: String, maximumBufferBytes: Int) -> Int? {
        guard let match = debugText.range(of: "traceLen\\s*[.:=]*\\s*(\\d+)", options: .regularExpression),
              let size = Int(debugText[match].filter(\.isNumber)), size >= 0,
              size <= maximumCaptureBytes, size <= maximumBufferBytes else { return nil }
        return size
    }
}
