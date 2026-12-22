import PM5DesktopCore
import PM5Wire
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct BatchPage: View {
    @Bindable var model: DesktopModel
    @State private var isOpening = false
    @State private var isSaving = false
    @State private var export = BatchCSVDocument(data: Data())

    private var session: PM5USBSession { model.session }
    private var canImport: Bool { !model.batch.isImporting && model.batch.run?.isRunning != true }
    private static let spreadsheets: [UTType] = [
        .commaSeparatedText, .tabSeparatedText,
        UTType(filenameExtension: "numbers") ?? .spreadsheet,
        UTType(filenameExtension: "xlsx") ?? .spreadsheet
    ]

    var body: some View {
        ConnectionSection(model: model, purpose: "Write a link or text from each spreadsheet row to a separate tag.")
        source
        if let run = model.batch.run {
            if run.plan.canStart { writer(run) }
            preview(run)
            results(run)
        }
    }

    private var source: some View {
        WorkbenchSection {
            Headline(title: model.batch.fileName ?? "Write tags from a spreadsheet",
                     detail: "Open or drop a CSV or TSV file. Use a Link or Text column and an optional Name column. "
                        + "Without headers, use the first column.") {
                Button("Open Spreadsheet…") { isOpening = true }.disabled(!canImport)
            }
            if model.batch.isImporting { ProgressView("Checking rows…").controlSize(.small) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard canImport, urls.count == 1, let url = urls.first else { return false }
            model.importBatch(url)
            return true
        }
        .fileImporter(isPresented: $isOpening, allowedContentTypes: Self.spreadsheets) { result in
            do { model.importBatch(try result.get()) } catch { model.fail("Couldn’t open this spreadsheet", error) }
        }
    }

    private func preview(_ run: BatchRun) -> some View {
        let plan = run.plan
        return WorkbenchSection(title: "Preview") {
            Text("\(plan.readyCount.formatted()) ready · \(plan.emptyCount.formatted()) empty"
                 + " · \(plan.errorCount.formatted()) with errors")
                .font(.callout)
            if plan.errorCount > 0 { Caution("Fix the rows with errors in your spreadsheet, then open it again.") }
            if plan.rows.isEmpty {
                Text("There are no data rows in this file.").foregroundStyle(.secondary)
            } else {
                Table(plan.rows) {
                    TableColumn("Row") { Text($0.number.formatted()).monospacedDigit() }.width(42)
                    TableColumn("Name", value: \.name)
                    TableColumn("Content", value: \.value)
                    TableColumn("Smallest tag") { row in Text(row.minimumTag.map(tagName) ?? "—") }.width(85)
                    TableColumn("Check") { row in
                        let check = row.problem ?? (row.content == nil ? "Empty — skip" : "Ready")
                        Text(check).help(check)
                    }
                }
                .frame(height: tableHeight(plan.rows.count))
                .accessibilityLabel("Spreadsheet preview")
            }
        }
    }

    private func writer(_ run: BatchRun) -> some View {
        @Bindable var batch = model.batch
        return WorkbenchSection(title: run.isComplete ? "Batch complete" : "Write tags") {
            if let row = run.current {
                let title = row.name.isEmpty ? "Row \(row.number)" : "Row \(row.number) · \(row.name)"
                Headline(title: title, detail: row.value) {
                    if let minimum = row.minimumTag {
                        Text("\(tagName(minimum)) or larger").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let error = run.failure {
                    Caution(error)
                    if let backup = session.backup { BackupButton(url: backup) }
                }
                if run.isRunning, let operation = session.operation {
                    Text(instructions(run.status)).font(.headline)
                    OperationRow(operation: operation) { session.stop() }
                    if model.demo, operation.canStop, run.status == .waitingForTag || run.status == .replaceTag {
                        Button("Present Demo Tag") { model.presentDemoBatchTag() }
                    }
                } else {
                    Text("Each tag’s memory is saved before writing, and the new content is read back to check it.")
                        .font(.callout).foregroundStyle(.secondary)
                    Toggle("These are my tags, or I have permission to change them", isOn: $batch.hasConsent)
                    HStack {
                        Button(actionTitle(run)) { model.startBatch() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canRunBatch)
                        if run.failure != nil { Button("Skip") { run.skipFailedRow() } }
                    }
                }
            }
            Text("\(run.writtenCount.formatted()) written · \(run.skippedCount.formatted()) skipped"
                 + " · \(run.plan.readyCount.formatted()) ready in file")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func results(_ run: BatchRun) -> some View {
        WorkbenchSection {
            Headline(title: "Results", detail: "Includes each write attempt and any rows you skipped.") {
                Button("Export Results…") {
                    export = BatchCSVDocument(data: run.csv())
                    isSaving = true
                }
            }
            if !run.results.isEmpty {
                Table(run.results) {
                    TableColumn("Row") { Text($0.row.number.formatted()).monospacedDigit() }.width(42)
                    TableColumn("Name", value: \.row.name)
                    TableColumn("Content", value: \.row.value)
                    TableColumn("Tag UID") {
                        Text($0.uid ?? "—").monospaced().textSelection(.enabled)
                    }
                    .width(min: 100, ideal: 115)
                    TableColumn("Result") { Text($0.detail).help($0.detail) }
                    TableColumn("Time") { Text($0.time, format: .dateTime.hour().minute().second()) }.width(80)
                }
                .frame(height: tableHeight(run.results.count))
                .accessibilityLabel("Batch results")
            }
        }
        .fileExporter(isPresented: $isSaving, document: export, contentType: .commaSeparatedText,
                      defaultFilename: "PM5 batch results") {
            if case .failure(let error) = $0 { model.fail("Couldn’t export the results", error) }
        }
    }

    private func tableHeight(_ rows: Int) -> CGFloat { CGFloat(min(rows, 8) * 24 + 32) }

    private func actionTitle(_ run: BatchRun) -> String {
        if run.failure != nil { return "Try Again" }
        return run.status == .ready ? "Start Batch" : "Continue Batch"
    }

    private func instructions(_ status: BatchRun.Status) -> String {
        switch status {
        case .replaceTag: return "Lift the tag and place a different one."
        case .writing: return "Keep this tag flat on the PM5 until it’s checked."
        default: return "Place one tag on the PM5."
        }
    }

    private func tagName(_ model: PM5NTAGModel) -> String {
        switch model {
        case .ntag213: return "NTAG213"
        case .ntag215: return "NTAG215"
        case .ntag216: return "NTAG216"
        }
    }
}

private struct BatchCSVDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
