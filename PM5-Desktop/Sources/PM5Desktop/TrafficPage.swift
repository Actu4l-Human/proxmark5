import PM5DesktopCore
import PM5Wire
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct TrafficPage: View {
    @Bindable var model: DesktopModel

    @State private var authorized = false
    @State private var page = 0
    @State private var selection: PM5TraceRecord.ID?
    @State private var textExport = TextReport(text: "")
    @State private var isExportingText = false
    @State private var isExportingRaw = false

    private static let pageSize = 50
    private var session: PM5USBSession { model.session }

    var body: some View {
        ConnectionSection(model: model, purpose: "Record exchanges between a reader and a card over USB.")
        WorkbenchSection(title: "Record ISO 14443-A traffic") {
            Text("Place the PM5 near the reader and card. The recording downloads when you press Stop or the PM5 ends it.")
                .font(.callout).foregroundStyle(.secondary)
            if let operation = session.operation {
                OperationRow(operation: operation) { session.stop() }
            } else {
                Toggle("I have permission to record this exchange", isOn: $authorized)
                Button("Start Recording") { session.captureTraffic() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!authorized || session.state != .connected || model.activity != nil)
            }
        }
        if let capture = session.trafficCapture {
            frames(capture)
                .onChange(of: capture.id) { page = 0; selection = nil }
        }
    }

    private func frames(_ capture: PM5USBSession.TrafficCapture) -> some View {
        let frames = capture.trace.records
        let first = page * Self.pageSize < frames.count ? page * Self.pageSize : 0
        let end = min(first + Self.pageSize, frames.count)
        return WorkbenchSection(title: "Recorded frames") {
            Table(frames[first..<end], selection: $selection) {
                TableColumn("Time (µs)") { frame in
                    Text(time(capture.trace.analysis[frame.id].timestampMicroseconds)).monospacedDigit()
                }.width(min: 70, ideal: 90)
                TableColumn("Direction") { frame in
                    Text(frame.fromTag ? "Tag → Reader" : "Reader → Tag")
                }.width(min: 95, ideal: 110)
                TableColumn("Bytes") { frame in
                    let prefix = PM5Hex.encode(frame.frame.prefix(16))
                    Text(prefix + (frame.frame.count > 16 ? "…" : "")).monospaced()
                }
                TableColumn("Meaning") { frame in
                    Text(capture.trace.analysis[frame.id].annotation)
                }.width(min: 110, ideal: 210)
            }
            .frame(height: CGFloat(min(330, max(90, 28 + (end - first) * 24))))
            .accessibilityLabel("Recorded ISO 14443-A frames")
            HStack {
                Button("Previous Page") { page -= 1; selection = nil }.disabled(first == 0)
                Spacer()
                Text(frames.isEmpty ? "No decoded frames" : "Frames \(first + 1)–\(end) of \(frames.count.formatted())")
                    .font(.caption).monospacedDigit()
                Spacer()
                Button("Next Page") { page += 1; selection = nil }.disabled(end == frames.count)
            }
            if let selection, frames.indices.contains(selection) {
                frameDetail(frames[selection], analysis: capture.trace.analysis[selection])
            }
            Text("Times use the 13.56 MHz carrier. Unknown and protected frames are not decoded.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Export Text…") {
                    textExport = TextReport(text: capture.textReport())
                    isExportingText = true
                }
                .fileExporter(isPresented: $isExportingText, document: textExport, contentType: .plainText,
                              defaultFilename: "PM5-traffic.txt", onCompletion: exportFinished)
                Button("Export Raw…") { isExportingRaw = true }
                    .fileExporter(isPresented: $isExportingRaw, document: RawTraceDocument(data: capture.bytes),
                                  contentType: .data, defaultFilename: "PM5-traffic.bin", onCompletion: exportFinished)
            }
        }
    }

    private func frameDetail(_ frame: PM5TraceRecord, analysis: PM5TraceFrameAnalysis) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            let duration = (analysis.durationIsSaturated ? "≥" : "") + time(analysis.durationMicroseconds)
            Text("\(analysis.annotation) · \(analysis.crcA.rawValue) · Duration \(duration) µs")
            if let gap = analysis.gapMicroseconds { Text("Gap from previous frame: \(time(gap)) µs") }
            Text("Parity bytes: \(analysis.parityHex)").monospaced()
            ScrollView(.horizontal) { Text(PM5Hex.encode(frame.frame)).monospaced().textSelection(.enabled) }
                .accessibilityLabel("Frame bytes")
        }
        .font(.caption)
    }

    private func time(_ microseconds: Double) -> String { String(format: "%.2f", microseconds) }

    private func exportFinished(_ result: Result<URL, Error>) {
        if case .failure(let error) = result { model.fail("Couldn’t export traffic", error) }
    }
}

private struct RawTraceDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw PM5FeatureError.invalidLength }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
