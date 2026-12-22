import AppKit
import PM5DesktopCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ConsolePage: View {
    @Bindable var model: DesktopModel
    @State private var export = TextReport(text: "")
    @State private var isSaving = false

    var body: some View {
        WorkbenchSection {
            if !model.demo && model.checkout == nil {
                Headline(title: "Choose your firmware folder",
                         detail: "Console uses the Proxmark client built in that folder.") {
                    FolderActions(model: model)
                }
            } else if !model.demo && model.ports.count != 1 {
                Headline(title: model.ports.isEmpty ? "No PM5 connected" : "More than one PM5 connected",
                         detail: "Connect exactly one PM5 over USB to use Console.") {}
            } else if let problem = model.consoleBuildProblem {
                Headline(title: "The Proxmark client isn’t ready", detail: problem.localizedDescription) {
                    Button("Open Firmware") { model.page = .firmware }.buttonStyle(.borderedProminent)
                }
            } else {
                Headline(title: "Read-only client commands",
                         detail: "Identify ISO 14443-A NFC tags or EM410x fobs, and check your PM5. "
                             + "Tag identifiers are hidden.") {}
            }
        }

        WorkbenchSection(title: "Commands") {
            ViewThatFits(in: .horizontal) {
                HStack { presets }
                VStack(alignment: .leading) { presets }
            }
            .disabled(!model.canRunConsole)
            if model.console.running != nil {
                Button("Stop") { model.cancel() }.accessibilityHint("Interrupts the running client command")
            }
        }

        transcript
            .fileExporter(isPresented: $isSaving, document: export, contentType: .plainText,
                          defaultFilename: "PM5-Console.txt") { result in
                if case .failure(let error) = result { model.fail("Couldn’t save console output", error) }
            }
    }

    @ViewBuilder private var presets: some View {
        ForEach(ClientConsole.Preset.allCases, id: \.self) { preset in
            Button(preset.title) { model.runConsole(preset) }
        }
    }

    private var transcript: some View {
        let lines = model.console.transcript.lines
        return WorkbenchSection(title: "Output") {
            if lines.isEmpty {
                Text("Command output appears here.").foregroundStyle(.secondary)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        Text(lines.joined(separator: "\n"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        Color.clear.frame(height: 1).id("end").accessibilityHidden(true)
                    }
                    .onAppear { scroll.scrollTo("end", anchor: .bottom) }
                    .onChange(of: lines) { _, _ in scroll.scrollTo("end", anchor: .bottom) }
                }
                .frame(height: 240)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }
            HStack {
                Button("Copy") { NSPasteboard.general.copy(lines.joined(separator: "\n")) }
                    .accessibilityLabel("Copy Console Output")
                Button("Save…") {
                    export = TextReport(text: lines.joined(separator: "\n"))
                    isSaving = true
                }
                .accessibilityLabel("Save Console Output")
                Button("Clear") { model.console.clear() }.accessibilityLabel("Clear Console Output")
            }
            .disabled(lines.isEmpty)
        }
    }
}
