import PM5DesktopCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct MemoryComparePage: View {
    let model: DesktopModel
    @State private var slot: DesktopModel.MemorySlot = .reference
    @State private var selecting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PageHeader("Memory compare", icon: "doc.on.doc", detail: "Inspect Companion JSON memory files locally and compare the bytes without opening a radio connection.")
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) { filePanel(.reference); filePanel(.candidate) }
                VStack(alignment: .leading, spacing: 14) { filePanel(.reference); filePanel(.candidate) }
            }
            if let difference = model.difference {
                comparison(difference)
            } else {
                DashboardEmpty(title: "Choose two files to compare", icon: "doc.on.doc",
                               description: "Open a Companion JSON export in either slot. A second file enables byte-by-byte comparison.")
            }
        }
        .fileImporter(isPresented: $selecting, allowedContentTypes: [.json]) { result in
            do { model.importMemory(try result.get(), slot: slot) }
            catch { model.error = error.localizedDescription }
        }
    }

    private func filePanel(_ slot: DesktopModel.MemorySlot) -> some View {
        let file = model.memory(slot)
        return WorkbenchSection(title: slot == .reference ? "Reference" : "Comparison") {
            if let file {
                DashboardFact(title: "Name", value: file.name.displayText)
                DashboardFact(title: "Family and UID", value: "\(file.family.displayText) · \(file.uid.displayText)")
                if let collection = file.collection, !collection.isEmpty {
                    DashboardFact(title: "Collection", value: collection.displayText)
                }
                DashboardFact(title: "Captured", value: file.createdAt.formatted(date: .abbreviated, time: .shortened))
                DashboardFact(title: "Memory size", value: "\(file.bytes.count.formatted()) bytes")
                if !file.notes.isEmpty { DashboardFact(title: "Notes", value: file.notes.displayText) }
                DisclosureGroup("Inspect memory bytes") { MemoryBytesView(bytes: file.bytes).id(file.bytes.count) }
            } else {
                Label("No file selected", systemImage: "doc").foregroundStyle(.secondary)
            }
            HStack {
                Button(file == nil ? "Open JSON…" : "Replace…") { self.slot = slot; selecting = true }
                if file != nil { Button("Clear") { model.clearMemory(slot) } }
            }
            .disabled(model.busy != nil)
        }
        .frame(minWidth: 275)
    }

    private func comparison(_ difference: MemoryFile.Difference) -> some View {
        WorkbenchSection(title: "Comparison result") {
            StatusBadge(title: difference.isIdentical ? "Memory bytes are identical" : "\(difference.differentBytes.formatted()) differing bytes",
                        positive: difference.isIdentical)
            if !difference.isIdentical {
                Text("\(difference.rangeCount.formatted()) changed ranges, including extra trailing bytes. Metadata is shown above and is not included in the comparison.")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(difference.ranges, id: \.lowerBound) { range in
                    let final = range.upperBound - 1
                    Text("\(offset(range.lowerBound))–\(offset(final)) · \(range.count) byte\(range.count == 1 ? "" : "s")")
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
                if difference.rangeCount > difference.ranges.count {
                    Text("Showing the first \(difference.ranges.count) ranges.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func offset(_ index: Int) -> String { String(format: "0x%08X", UInt32(index)) }
}

private struct MemoryBytesView: View {
    let bytes: Data
    @State private var page = 0
    private let pageSize = 256

    var body: some View {
        let pages = (bytes.count + pageSize - 1) / pageSize
        let start = page * pageSize
        let end = min(start + pageSize, bytes.count)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { page -= 1 } label: { Image(systemName: "chevron.left") }
                    .disabled(page == 0).accessibilityLabel("Previous memory page")
                Text("\(page + 1) of \(pages)").font(.caption.monospacedDigit())
                Button { page += 1 } label: { Image(systemName: "chevron.right") }
                    .disabled(page + 1 >= pages).accessibilityLabel("Next memory page")
            }
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(stride(from: start, to: end, by: 16)), id: \.self) { index in
                        let line = bytes[index..<min(index + 16, end)].map { String(format: "%02X", $0) }.joined(separator: " ")
                        Text(String(format: "%08X  ", UInt32(index)) + line).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                .padding(.bottom, 3)
            }
            .accessibilityLabel("Memory bytes on page \(page + 1)")
        }
        .padding(.vertical, 5)
    }
}
