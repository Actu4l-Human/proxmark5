import SwiftUI

@MainActor
struct PM5MemoryInspectorView: View {
    @ObservedObject var model: PM5ViewModel
    let snapshot: SavedDump
    var canRestore = false
    @State private var restoreTarget: PM5ViewModel.Type2Target?
    @Environment(\.scenePhase) private var scenePhase
    @State private var baselineID: UUID?
    @State private var comparison: Comparison?
    @State private var page = 0
    @State private var onlyChanges = false
    @State private var offsetInput = ""
    @State private var offsetError = false
    @State private var focusedOffset: Int?
    @FocusState private var editingOffset: Bool

    private typealias Inspector = PM5MemoryInspector
    private struct Pair: Equatable {
        let current: UUID
        let baseline: UUID?
    }
    private struct Comparison {
        let pair: Pair
        let summary: Inspector.Summary
    }

    private var baseline: SavedDump? {
        guard let baselineID else { return nil }
        return model.savedDumps.first { $0.id == baselineID }
    }
    private var pair: Pair { Pair(current: snapshot.id, baseline: baseline?.id) }
    private var summary: Inspector.Summary? { comparison?.pair == pair ? comparison?.summary : nil }
    private var byteCount: Int { max(snapshot.bytes.count, baseline?.bytes.count ?? 0) }
    private var pages: Int { Inspector.pageCount(byteCount: byteCount) }
    private var displayPage: Int { min(page, max(0, pages - 1)) }

    var body: some View {
        let rows = Inspector.rows(page: displayPage, current: snapshot.bytes, baseline: baseline?.bytes)
        let visibleRows = baseline != nil && onlyChanges
            ? rows.filter { !$0.differences.isEmpty || containsFocus($0) } : rows
        ScrollViewReader { scroll in
            List {
                snapshotHeader
                comparisonControls
                regions(for: snapshot, role: "Current")
                if let baseline { regions(for: baseline, role: "Baseline") }
                if pages > 0 {
                    pageControls
                    pageButtons
                    Section {
                        if visibleRows.isEmpty { Text("No differences on this page.").foregroundStyle(.secondary) }
                        ForEach(visibleRows) { row in
                            PM5MemoryInspectorRow(row: row, focusedOffset: containsFocus(row) ? focusedOffset : nil)
                                .id(row.offset)
                                .accessibilityIdentifier("memory.inspect.row.\(Inspector.hexOffset(row.offset))")
                        }
                    } header: {
                        Text("Snapshot bytes")
                    } footer: {
                        Text("ASCII shows printable bytes; a dot stands for an unprintable byte.")
                    }
                } else {
                    Section { Label("This snapshot has no bytes.", systemImage: "memorychip") }
                }
            }
            .onChange(of: page) { _, _ in
                if focusedOffset == nil { scroll.scrollTo("inspector.page", anchor: .top) }
            }
            .onChange(of: focusedOffset) { _, offset in
                if let offset {
                    let row = offset - offset % Inspector.bytesPerRow
                    scroll.scrollTo(row, anchor: .center)
                }
            }
        }
        .navigationTitle("Memory inspector")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $restoreTarget) { target in
            let sameTag = PM5Type2Saved.isSameTag(snapshot.uid, target.uid)
            let blocker: String? = if case .page = restorable, !sameTag {
                "A saved page can only go back to its original tag."
            } else { nil }
            PM5Type2Confirmation(model: model, target: target, title: "Write a saved copy", actionTitle: "Write to Tag",
                                 consent: "I own this tag or have explicit permission to write it", blocker: blocker) {
                if blocker == nil {
                    Text(sameTag ? "This is the tag the saved copy came from."
                         : "This tag will get the saved content but keep its own UID.")
                    Text("The tag’s current memory is backed up in the Vault before anything is written.")
                } else {
                    Text("This is a different tag from the one the saved page came from.")
                }
            } confirm: { model.restoreSavedType2(snapshot, confirmedTarget: target) }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .background { restoreTarget = nil } }
        .task(id: pair) {
            page = 0
            focusedOffset = nil
            offsetInput = ""
            offsetError = false
            onlyChanges = false
            if let baseline {
                let selection = Pair(current: snapshot.id, baseline: baseline.id)
                let differences = Inspector.summary(current: snapshot.bytes, baseline: baseline.bytes)
                comparison = Comparison(pair: selection, summary: differences)
            } else {
                comparison = nil
                baselineID = nil
            }
        }
    }

    private var restorable: PM5Type2Saved? {
        guard canRestore else { return nil }
        return PM5Type2Saved(family: snapshot.family, bytes: snapshot.bytes, notes: snapshot.notes)
    }

    private var snapshotHeader: some View {
        Section("Current snapshot") {
            Text(snapshot.name).font(.headline)
            Text("\(snapshot.family) · UID \(snapshot.uid) · \(snapshot.bytes.count) bytes")
                .font(.subheadline).foregroundStyle(.secondary)
            Text(snapshot.createdAt, format: .dateTime.year().month().day().hour().minute())
                .font(.caption).foregroundStyle(.secondary)
            if restorable != nil {
                Button("Write to a Tag…", systemImage: "square.and.pencil") {
                    model.checkType2Target { restoreTarget = $0 }
                }
                .disabled(!model.canUseRF || model.isBusy)
                if let notice = model.tagWriteNotice {
                    Label(notice, systemImage: "checkmark.circle")
                        .font(.caption).accessibilityAddTraits(.updatesFrequently)
                }
            }
        }
    }

    private var comparisonControls: some View {
        let candidates = model.savedDumps.filter { $0.id != snapshot.id }
        return Section {
            if candidates.isEmpty {
                Text("Save or import another snapshot to compare it with this one.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                Picker("Compare with", selection: $baselineID) {
                    Text("No comparison").tag(nil as UUID?)
                    ForEach(candidates) { candidate in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate.name)
                            Group {
                                Text("\(candidate.family) · UID \(candidate.uid)")
                                Text("\(candidate.bytes.count) bytes · \(candidate.createdAt.formatted())")
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(Optional(candidate.id))
                    }
                }
                .pickerStyle(.navigationLink)
                .accessibilityIdentifier("memory.inspect.compare")
            }
            if let baseline, let summary {
                if summary.changedPages.isEmpty {
                    Label("Snapshots are byte-for-byte identical.", systemImage: "equal.circle")
                } else {
                    Text("\(summary.changed) changed · \(summary.added) added · \(summary.removed) removed")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("memory.inspect.summary")
                    Toggle("Only rows with differences", isOn: $onlyChanges)
                }
                if baseline.family != snapshot.family || baseline.uid != snapshot.uid {
                    Label("Family or UID labels differ. Verify you selected the intended snapshots.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Comparison")
        } footer: {
            if baseline != nil {
                Text("Baseline → current, matched by offset. Insertions in the middle appear as changes after that offset.")
            }
        }
    }

    private var pageControls: some View {
        Section {
            let first = displayPage * Inspector.bytesPerPage
            let last = first + min(byteCount - first, Inspector.bytesPerPage) - 1
            LabeledContent("Page \(displayPage + 1) of \(pages)", value: offsetRange(first...last))
                .font(.caption.monospacedDigit())
                .id("inspector.page")
            TextField("Hex offset, e.g. 01A0", text: $offsetInput)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .focused($editingOffset)
                .onSubmit(jumpToOffset)
                .accessibilityIdentifier("memory.inspect.offset")
            Button(action: jumpToOffset) {
                Label("Go to offset", systemImage: "location.viewfinder")
            }
            .disabled(offsetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if offsetError {
                Text("Enter a hexadecimal offset from 0 to \(Inspector.hexOffset(byteCount - 1)).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Position")
        }
    }

    private var pageButtons: some View {
        Section {
            Button("Previous page", systemImage: "chevron.left") { showPage(displayPage - 1) }
                .disabled(displayPage == 0)
            Button("Next page", systemImage: "chevron.right") { showPage(displayPage + 1) }
                .disabled(displayPage + 1 >= pages)
                .accessibilityIdentifier("memory.inspect.next-page")
            if let changedPages = summary?.changedPages, !changedPages.isEmpty {
                let earlier = changedPages.last { $0 < displayPage }
                let later = changedPages.first { $0 > displayPage }
                Button("Previous page with changes", systemImage: "backward.end") {
                    if let earlier { showPage(earlier) }
                }.disabled(earlier == nil)
                Button("Next page with changes", systemImage: "forward.end") {
                    if let later { showPage(later) }
                }.disabled(later == nil)
            }
        } header: {
            Text("Browse pages")
        }
    }

    @ViewBuilder
    private func regions(for dump: SavedDump, role: String) -> some View {
        let regions = Inspector.type2Regions(family: dump.family, bytes: dump.bytes)
        if !regions.isEmpty {
            Section {
                DisclosureGroup("\(role) · Type 2 regions") {
                    ForEach(regions) { region in
                        let range = region.range
                        LabeledContent(region.name, value: offsetRange(range.lowerBound...(range.upperBound - 1)))
                    }
                    Text("Based on the Capability Container. These ranges do not identify which bytes are safe to write.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func offsetRange(_ offsets: ClosedRange<Int>) -> String {
        "\(Inspector.hexOffset(offsets.lowerBound))–\(Inspector.hexOffset(offsets.upperBound))"
    }

    private func containsFocus(_ row: Inspector.Row) -> Bool {
        guard let focusedOffset else { return false }
        return row.offset <= focusedOffset && focusedOffset < row.offset + Inspector.bytesPerRow
    }

    private func jumpToOffset() {
        guard let offset = Inspector.offset(from: offsetInput, byteCount: byteCount) else { offsetError = true; return }
        offsetError = false
        editingOffset = false
        page = offset / Inspector.bytesPerPage
        focusedOffset = offset
    }

    private func showPage(_ target: Int) {
        focusedOffset = nil
        offsetError = false
        page = target
    }
}

private struct PM5MemoryInspectorRow: View {
    let row: PM5MemoryInspector.Row
    let focusedOffset: Int?
    private typealias Inspector = PM5MemoryInspector

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let focusedOffset {
                Label("Selected offset \(Inspector.hexOffset(focusedOffset))", systemImage: "location.viewfinder")
                    .font(.caption.weight(.semibold))
            }
            Text(Inspector.hexOffset(row.offset))
                .font(.caption.monospaced().weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityLabel("Row offset \(Inspector.hexOffset(row.offset))")
            if let baseline = row.baseline { bytes(baseline, name: "Before") }
            bytes(row.current, name: row.baseline == nil ? "Bytes" : "After")
            ForEach(row.differences) { delta in
                Text(changeText(delta))
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .contain)
    }

    private func bytes(_ data: Data, name: String) -> some View {
        let hex = data.isEmpty ? "—" : Inspector.hex(data)
        return VStack(alignment: .leading, spacing: 2) {
            Text("\(name): \(hex)")
                .accessibilityLabel(data.isEmpty ? "\(name): no bytes" : "\(name): \(hex)")
            if !data.isEmpty { Text("ASCII: \(Inspector.ascii(data))").foregroundStyle(.secondary) }
        }
        .font(.caption.monospaced())
        .textSelection(.enabled)
    }

    private func changeText(_ delta: Inspector.Difference) -> String {
        let kind = delta.before == nil ? "Added" : delta.after == nil ? "Removed" : "Changed"
        let values = "\(Inspector.hexByte(delta.before)) → \(Inspector.hexByte(delta.after))"
        return "\(Inspector.hexOffset(delta.offset)): \(kind) \(values)"
    }
}
