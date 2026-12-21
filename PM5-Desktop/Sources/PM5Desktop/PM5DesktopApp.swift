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
            DesktopDashboard(model: model)
                .frame(minWidth: 700, minHeight: 500)
                .onAppear { delegate.model = model }
        }
        .defaultSize(width: 1_080, height: 720)
    }
}

@MainActor
private final class DesktopAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: DesktopModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model?.busy == nil ? .terminateNow : .terminateCancel
    }
}

@MainActor
private struct DesktopDashboard: View {
    @Bindable var model: DesktopModel
    @State private var choosingCheckout = false

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<DesktopModel.Page?>(get: { model.page }, set: { if let page = $0 { model.page = page } })) {
                Section("Workbench") {
                    ForEach(DesktopModel.Page.allCases) { page in
                        Label(page.rawValue, systemImage: page.icon).tag(page)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 175, ideal: 205)
            .safeAreaInset(edge: .bottom, spacing: 0) { checkoutBadge }
        } detail: {
            VStack(spacing: 0) {
                if model.demo {
                    Label("Offline demo · fixture data", systemImage: "sparkle.magnifyingglass")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.09))
                }
                if let busy = model.busy {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(busy).font(.callout)
                        Spacer()
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(Color.accentColor.opacity(0.09))
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if let notice = model.notice {
                            Label(notice, systemImage: "checkmark.circle").font(.callout)
                                .foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        switch model.page {
                        case .device: USBDevicePage(model: model)
                        case .builds: BuildsPage(model: model)
                        case .transfer: TransferPage(model: model)
                        case .memory: MemoryComparePage(model: model)
                        }
                    }
                    .frame(maxWidth: 920, alignment: .leading)
                    .padding(26)
                    .frame(maxWidth: .infinity)
                }
                .background(Color(nsColor: .windowBackgroundColor))
            }
            .navigationTitle(model.page.rawValue)
        }
        .toolbar {
            Button { choosingCheckout = true } label: { Label("Choose Checkout…", systemImage: "folder") }
                .disabled(model.busy != nil || model.demo)
        }
        .fileImporter(isPresented: $choosingCheckout, allowedContentTypes: [.folder]) { result in
            do { model.selectCheckout(try result.get()) } catch { model.error = error.localizedDescription }
        }
        .sheet(item: Binding(get: { model.candidate.map(CheckoutSelection.init) }, set: { if $0 == nil { model.candidate = nil } })) { selection in
            checkoutApproval(selection.checkout)
        }
        .alert("PM5 Desktop", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var checkoutBadge: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Label(model.demo ? "Offline demo" : model.checkout == nil ? "No checkout" : "Trusted checkout",
                  systemImage: model.demo ? "sparkle.magnifyingglass" : model.checkout == nil ? "folder" : "checkmark.shield")
                .font(.callout.weight(.semibold))
            if let checkout = model.checkout {
                Text(checkout.root.lastPathComponent).font(.caption).lineLimit(1)
                    .foregroundStyle(.secondary).help(checkout.root.path)
            } else {
                Text(model.demo ? "Fixture data · no USB access" : "Select a local project to begin.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    private func checkoutApproval(_ checkout: UpdaterCheckout) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader("Trust this checkout?", icon: "checkmark.shield",
                       detail: "Selecting a folder does not run anything. Approve only your own trusted PM5 monorepo.")
            Text(checkout.root.path).font(.callout.monospaced()).textSelection(.enabled)
            Text("When you choose a dashboard action, Desktop runs this checkout’s updater and its local dependencies as your user. Approval lasts until you quit or change checkouts.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.candidate = nil }.keyboardShortcut(.cancelAction)
                Button("Trust Checkout") { model.approveCheckout() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 490)
    }
}

private struct CheckoutSelection: Identifiable {
    let checkout: UpdaterCheckout
    var id: URL { checkout.root }
}
