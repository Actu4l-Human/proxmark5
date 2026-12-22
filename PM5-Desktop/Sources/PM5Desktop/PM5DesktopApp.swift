import AppKit
import PM5DesktopCore
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
struct PM5DesktopApp: App {
    @NSApplicationDelegateAdaptor(DesktopAppDelegate.self) private var delegate
    @State private var model = DesktopModel(demo: CommandLine.arguments.contains("--demo"))

    var body: some Scene {
        Window("PM5 Desktop", id: "dashboard") {
            ContentView(model: model)
                .frame(minWidth: 700, minHeight: 500)
                .background(CloseButtonControl(isEnabled: model.canClose))
                .onAppear { delegate.start(model) }
        }
        .defaultSize(width: 980, height: 720)
        .commands { DesktopCommands(model: model) }
    }
}

@MainActor
private final class DesktopAppDelegate: NSObject, NSApplicationDelegate {
    private var model: DesktopModel?
    private lazy var usbWatcher = USBWatcher { [weak self] in self?.model?.portsChanged($0) }

    func start(_ model: DesktopModel) {
        guard self.model == nil else { return }
        self.model = model
        if !model.demo { usbWatcher.start() }
    }

    func applicationWillTerminate(_ notification: Notification) { usbWatcher.stop() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.needsShutdown else { return .terminateNow }
        guard model.canClose else {
            NSSound.beep()
            return .terminateCancel
        }
        Task {
            await model.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// Closing the only window quits the app. A firmware write refuses to quit, which used to leave
/// the app running with no window and no way to see the result.
private struct CloseButtonControl: NSViewRepresentable {
    let isEnabled: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        // The view joins its window after the first update.
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            if isEnabled { window.styleMask.insert(.closable) } else { window.styleMask.remove(.closable) }
        }
    }
}

private struct DesktopCommands: Commands {
    @Bindable var model: DesktopModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Choose Firmware Folder…") { model.isChoosingFolder = true }
                .keyboardShortcut("o").disabled(model.activity != nil || model.demo)
            Button("Open Memory File…") {
                model.page = .memory
                model.openMemory(in: model.memory(.reference) == nil ? .reference : .candidate)
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
        }
        CommandGroup(before: .sidebar) {
            ForEach(Array(DesktopModel.Page.allCases.enumerated()), id: \.element) { index, page in
                Button(page.rawValue) { model.page = page }
                    .keyboardShortcut(KeyEquivalent(Character("\((index + 1) % 10)")))
            }
            Divider()
        }
        CommandMenu("Device") {
            Button("Check for Update") { model.page = .device; model.checkForUpdate() }
                .keyboardShortcut("u").disabled(!model.canUseUpdater || model.ports.count != 1)
            Button("Verify Firmware") { model.page = .device; model.verify() }
                .disabled(!model.canUseUpdater || model.ports.count != 1)
            Divider()
            if model.session.state == .connected {
                Button("Disconnect") { model.disconnect() }.keyboardShortcut("k")
            } else {
                Button("Connect") { model.page = .tags; model.connect() }.keyboardShortcut("k").disabled(!model.canConnect)
            }
            Button("Find Tag") { model.page = .tags; model.findTag() }
                .keyboardShortcut("f").disabled(model.session.state != .connected || model.session.operation != nil)
            Button("Stop") { model.session.stop() }
                .keyboardShortcut(".").disabled(model.session.operation?.canStop != true)
        }
    }
}

private struct ContentView: View {
    @Bindable var model: DesktopModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<DesktopModel.Page?>(
                get: { model.page }, set: { if let page = $0 { model.page = page } })) {
                ForEach(DesktopModel.Page.groups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.pages) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
            .safeAreaInset(edge: .bottom, spacing: 0) { folderButton }
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if model.demo {
                        Label("Offline demo with sample data and a simulated PM5.", systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let activity = model.activity { ActivityView(activity: activity) { model.cancel() } }
                    if let outcome = model.outcome { OutcomeView(outcome: outcome) { model.dismissOutcome() } }
                    switch model.page {
                    case .device: DevicePage(model: model)
                    case .firmware: FirmwarePage(model: model)
                    case .tags: TagsPage(model: model)
                    case .batch: BatchPage(model: model)
                    case .library: LibraryPage(model: model)
                    case .memory: MemoryComparePage(model: model)
                    case .antenna: AntennaPage(model: model)
                    case .traffic: TrafficPage(model: model)
                    case .emulate: EmulatePage(model: model)
                    case .console: ConsolePage(model: model)
                    }
                }
                .frame(maxWidth: 860, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(model.page.rawValue)
        }
        .task(id: model.firmwareNewsScope) { await model.monitorFirmwareNews() }
        .fileImporter(isPresented: $model.isChoosingFolder, allowedContentTypes: [.folder]) { result in
            do { model.selectCheckout(try result.get()) } catch { model.fail("Couldn’t use this folder", error) }
        }
        .sheet(item: Binding(get: { model.candidate.map(FolderSelection.init) }, set: { if $0 == nil { model.candidate = nil } })) {
            trustSheet($0.checkout)
        }
    }

    private var folderButton: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            Button { model.isChoosingFolder = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Firmware folder").font(.caption).foregroundStyle(.secondary)
                        Text(model.demo ? "Sample data" : model.checkout?.root.lastPathComponent ?? "Choose…").lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(12)
            .disabled(model.activity != nil || model.demo)
            .help(model.checkout?.root.path ?? "Choose the folder that contains PM5-Updates")
        }
    }

    private func trustSheet(_ checkout: UpdaterCheckout) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Trust this folder?").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(checkout.root.path).font(.callout.monospaced()).textSelection(.enabled)
            Text("PM5 Desktop will run this folder’s updater as you until you quit, starting with a read of its firmware status. "
                 + "Only trust a PM5 project you got from a source you know.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.candidate = nil }.keyboardShortcut(.cancelAction)
                Button("Trust Folder") { model.approveCheckout() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}

private struct FolderSelection: Identifiable {
    let checkout: UpdaterCheckout
    var id: URL { checkout.root }
}

/// Shown wherever a page needs the firmware folder first.
struct FolderActions: View {
    let model: DesktopModel

    var body: some View {
        if let folder = model.rememberedFolder {
            Button("Choose Another…") { model.isChoosingFolder = true }
            Button("Trust and Use “\(folder.lastPathComponent)”") { model.trustRememberedFolder() }
                .buttonStyle(.borderedProminent)
                .help("Runs the updater in \(folder.path) as you until you quit")
        } else {
            Button("Choose Folder…") { model.isChoosingFolder = true }.buttonStyle(.borderedProminent)
        }
    }
}
