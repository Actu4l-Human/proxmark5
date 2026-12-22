import PM5DesktopCore
import PM5Wire
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct EmulatePage: View {
    @Bindable var model: DesktopModel

    @State private var source = Source.lastRead
    @State private var imported: MemoryFile?
    @State private var isOpening = false
    @State private var isImporting = false
    @State private var authorized = false

    private var session: PM5USBSession { model.session }
    private var memory: MemoryFile? { source == .lastRead ? session.capture : imported }
    private var isIdle: Bool { session.state == .connected && session.operation == nil && model.activity == nil }

    var body: some View {
        ConnectionSection(model: model, purpose: "Emulate an NFC Type 2 test tag over USB.")
        WorkbenchSection(title: "Emulate a test tag") {
            Text("The PM5 uses a new random UID when you load a memory file and carries no passwords or signature.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Load a supported NTAG213, NTAG215 or NTAG216 memory file, then start the verified image when ready.")
                .font(.callout).foregroundStyle(.secondary)
            if let operation = session.operation {
                OperationRow(operation: operation) { session.stop() }
            }
            if let name = session.loadedEmulatorImage {
                DashboardFact(title: "Verified image", value: name.displayText)
            }
            Toggle("This is my test data, or I have permission to use it", isOn: $authorized)
                .disabled(session.operation != nil)
            if session.loadedEmulatorImage != nil {
                Button("Start Emulation") { session.startLoadedEmulation() }
                    .buttonStyle(.borderedProminent).disabled(!isIdle || !authorized)
            }
        }
        WorkbenchSection(title: "Choose tag memory") {
            Picker("Source", selection: $source) {
                Text("Last Read Tag").tag(Source.lastRead)
                Text("Memory File").tag(Source.file)
            }
            .pickerStyle(.segmented).frame(maxWidth: 300)
            if let memory {
                DashboardFact(title: memory.name.displayText, value: "\(memory.family.displayText) · \(memory.bytes.count.formatted()) bytes")
                if memory.family != "NFC Type 2" { Caution("Choose a saved NFC Type 2 tag.") }
            } else {
                Text(source == .lastRead ? "Read an NFC Type 2 tag on the Tags page first." : "Open a PM5 memory JSON file.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if source == .file { Button("Open Memory File…") { isOpening = true } }
                Button("Load and Verify") {
                    if let memory { session.loadEmulatorImage(memory) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isIdle || !authorized || memory?.family != "NFC Type 2")
            }
        }
        .disabled(isImporting)
        .fileImporter(isPresented: $isOpening, allowedContentTypes: [.json]) { result in
            Task {
                isImporting = true
                defer { isImporting = false }
                do {
                    let url = try result.get()
                    imported = try await Task.detached(priority: .userInitiated) { try MemoryFile.open(url) }.value
                } catch { model.fail("Couldn’t open the memory file", error) }
            }
        }
    }

    private enum Source { case lastRead, file }
}
