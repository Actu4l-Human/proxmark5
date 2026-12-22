import PM5DesktopCore
import SwiftUI

@MainActor
struct MemoryComparePage: View {
    @Bindable var model: DesktopModel
    @State private var isSaving = false
    @State private var report = TextReport(text: "")
    private static let shownRanges = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let difference = model.difference, let reference = model.memory(.reference), let candidate = model.memory(.candidate) {
                result(difference, reference, candidate)
            } else {
                WorkbenchSection {
                    Headline(title: "Compare two tag reads",
                             detail: "Open or drop two JSON files saved by the iPhone app or the Tags page.") {}
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) { filePanel(.reference); filePanel(.candidate) }
                VStack(alignment: .leading, spacing: 14) { filePanel(.reference); filePanel(.candidate) }
            }
        }
        .fileImporter(isPresented: $model.isOpeningMemory, allowedContentTypes: [.json]) { result in
            do { model.importMemory(try result.get(), slot: model.openingSlot) } catch { model.fail("Couldn’t open this file", error) }
        }
        .fileExporter(isPresented: $isSaving, document: report, contentType: .plainText, defaultFilename: "PM5-memory-comparison") {
            if case .failure(let error) = $0 { model.fail("Couldn’t save the comparison", error) }
        }
    }

    private func title(_ difference: MemoryFile.Difference) -> String {
        if difference.isIdentical { return "The memory is identical" }
        if difference.differentBytes == 0 { return "No differences in what both files contain" }
        return "\(difference.differentBytes.formatted()) byte\(difference.differentBytes == 1 ? "" : "s") changed"
    }

    private func result(_ difference: MemoryFile.Difference, _ reference: MemoryFile, _ candidate: MemoryFile) -> some View {
        WorkbenchSection {
            Headline(title: title(difference), detail: "\(reference.name.displayText) → \(candidate.name.displayText)") {
                Button("Save Comparison…") {
                    guard let text = model.memoryReport() else { return }
                    report = TextReport(text: text)
                    isSaving = true
                }
            }
            if !difference.uncomparedSectors.isEmpty {
                Caution("Not compared: sector\(difference.uncomparedSectors.count == 1 ? "" : "s") "
                        + difference.uncomparedSectors.map(String.init).joined(separator: ", ")
                        + ". The key didn’t open \(difference.uncomparedSectors.count == 1 ? "it" : "them") in at least one file.")
            }
            if let before = reference.records, let after = candidate.records, before.map(\.value) != after.map(\.value) {
                Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow {
                        Text("Reference contents").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Comparison contents").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    GridRow {
                        VStack(alignment: .leading, spacing: 4) { RecordList(records: before) }
                        VStack(alignment: .leading, spacing: 4) { RecordList(records: after) }
                    }
                }
            }
            if !difference.ranges.isEmpty { changes(difference, reference, candidate) }
        }
    }

    private func changes(_ difference: MemoryFile.Difference, _ reference: MemoryFile, _ candidate: MemoryFile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 7) {
                GridRow {
                    Text("Changed")
                    Text("Reference").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Comparison").frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption).foregroundStyle(.secondary)
                ForEach(difference.ranges.prefix(Self.shownRanges), id: \.lowerBound) { range in
                    Divider()
                    GridRow {
                        VStack(alignment: .leading, spacing: 1) {
                            if let location = reference.location(of: range, comparedTo: candidate) { Text(location) }
                            Text(offsets(range)).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Text(reference.hex(in: range, limit: 16)).font(.callout.monospaced()).textSelection(.enabled)
                        Text(candidate.hex(in: range, limit: 16)).font(.callout.monospaced()).textSelection(.enabled)
                    }
                }
            }
            if difference.ranges.count > Self.shownRanges {
                Text("Showing the first \(Self.shownRanges) of \(difference.ranges.count.formatted()) changes. Save the comparison for the full list.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func offsets(_ range: Range<Int>) -> String {
        let first = String(format: "0x%04X", range.lowerBound)
        return range.count == 1 ? first : first + String(format: "–0x%04X", range.upperBound - 1)
    }

    private func filePanel(_ slot: DesktopModel.MemorySlot) -> some View {
        let file = model.memory(slot)
        return WorkbenchSection(title: slot == .reference ? "Reference" : "Comparison") {
            if let file {
                Text(file.name.displayText)
                Text("\(file.family.displayText) · \(file.uid.displayText)\n\(file.bytes.count.formatted()) bytes · "
                     + file.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if let records = file.records { RecordList(records: records) }
                if let collection = file.collection, !collection.isEmpty {
                    DashboardFact(title: "Collection", value: collection.displayText)
                }
                if !file.notes.isEmpty { DashboardFact(title: "Notes", value: file.notes.displayText) }
                DisclosureGroup("Memory bytes") { MemoryBytesView(bytes: file.bytes).id(file.id) }
            } else {
                Text("Drop a JSON file here").foregroundStyle(.secondary)
            }
            HStack {
                Button(file == nil ? "Open…" : "Replace…") { model.openMemory(in: slot) }
                if file != nil { Button("Clear") { model.setMemory(nil, slot: slot) } }
            }
        }
        .frame(minWidth: 275)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.pathExtension.lowercased() == "json" else { return false }
            model.importMemory(url, slot: slot)
            return true
        }
    }
}

struct MemoryBytesView: View {
    let bytes: Data
    @State private var page = 0
    private let pageSize = 256

    var body: some View {
        let pages = (bytes.count + pageSize - 1) / pageSize
        let start = page * pageSize
        let end = min(start + pageSize, bytes.count)
        VStack(alignment: .leading, spacing: 8) {
            if pages > 1 {
                HStack {
                    Button { page -= 1 } label: { Image(systemName: "chevron.left") }
                        .disabled(page == 0).accessibilityLabel("Previous memory page")
                    Text("\(page + 1) of \(pages)").font(.caption.monospacedDigit())
                    Button { page += 1 } label: { Image(systemName: "chevron.right") }
                        .disabled(page + 1 >= pages).accessibilityLabel("Next memory page")
                }
            }
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(stride(from: start, to: end, by: 16)), id: \.self) { index in
                        let line = bytes[index..<min(index + 16, end)].map { String(format: "%02X", $0) }.joined(separator: " ")
                        Text(String(format: "%04X  ", UInt32(index)) + line).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                .padding(.bottom, 3)
            }
            .accessibilityLabel("Memory bytes on page \(page + 1)")
        }
        .padding(.vertical, 5)
    }
}
