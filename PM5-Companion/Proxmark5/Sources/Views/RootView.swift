import SwiftUI
import UniformTypeIdentifiers
import CoreLocation
import NetworkExtension
import Observation

/// Reads network identity only; never starts location updates or requests coordinates.
@MainActor
@Observable
final class PM5CurrentWiFi: NSObject, CLLocationManagerDelegate {
    private(set) var isReading = false
    private(set) var message = "iOS requires Precise Location permission to read the network name. You still enter the Wi-Fi password."
    @ObservationIgnored private var locationManager: CLLocationManager?
    @ObservationIgnored private var onNetwork: ((String) -> Void)?
    @ObservationIgnored private var requestID: UUID?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?

    func read(onNetwork: @escaping (String) -> Void) {
        guard !isReading else { return }
        if locationManager == nil {
            let manager = CLLocationManager()
            manager.delegate = self
            locationManager = manager
        }
        self.onNetwork = onNetwork
        isReading = true
        handleAuthorization()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self, self.isReading, self.requestID == nil else { return }
            self.handleAuthorization()
        }
    }

    private func handleAuthorization() {
        guard let manager = locationManager else { return }
        switch manager.authorizationStatus {
        case .notDetermined:
            message = "Allow location access with Precise Location enabled to use your current Wi-Fi name."
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            guard manager.accuracyAuthorization == .fullAccuracy else {
                finish("Enable Precise Location for PM5 Companion in Settings, or enter the network name manually.")
                return
            }
            fetchNetwork()
        case .denied, .restricted:
            finish("Wi-Fi name access is unavailable. Enter it manually, or allow location access for PM5 Companion in Settings.")
        @unknown default:
            finish("Enter the Wi-Fi network name manually.")
        }
    }

    private func fetchNetwork() {
        let id = UUID()
        requestID = id
        message = "Reading current Wi-Fi…"
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, self.requestID == id else { return }
            self.finish("Wi-Fi lookup timed out. Try again or enter the network name manually.")
        }
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            let ssid = network?.ssid
            Task { @MainActor in
                guard let self, self.requestID == id else { return }
                guard let ssid, !ssid.isEmpty else {
                    self.finish("Current Wi-Fi is unavailable. Connect your iPhone to Wi-Fi and try again, or enter the name manually.")
                    return
                }
                self.onNetwork?(ssid)
                self.finish("Network name filled in. Enter its password below. The network must offer 2.4 GHz for PM5.")
            }
        }
    }

    private func finish(_ message: String) {
        self.message = message
        cancel()
    }

    func cancel() {
        requestID = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        onNetwork = nil
        isReading = false
    }
}

@MainActor
struct PM5CurrentWiFiButton: View {
    @Binding var ssid: String
    @Binding var password: String
    @State private var currentWiFi = PM5CurrentWiFi()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                currentWiFi.read { name in
                    if ssid != name { password = "" }
                    ssid = name
                }
            } label: {
                Label(currentWiFi.isReading ? "Reading Wi-Fi…" : "Use current Wi-Fi", systemImage: "wifi")
            }
            .buttonStyle(.bordered)
            .disabled(currentWiFi.isReading)
            Text(currentWiFi.message).font(.caption).foregroundStyle(.secondary)
        }
        .onDisappear { currentWiFi.cancel() }
    }
}

@MainActor
struct RootView: View {
    @ObservedObject var model: PM5ViewModel
    let incoming: PM5IncomingFiles
    @Environment(\.scenePhase) private var scenePhase
    private enum Tab { case device, scan, memory, advanced, vault }
    @State private var selectedTab = Tab.device
    @State private var deviceRoot = UUID()
    @State private var vaultRoot = UUID()
    @State private var firmwareDestination: PM5IncomingFile.Kind?

    private func page<Content: View>(_ tab: Tab, title: String, @ViewBuilder content: () -> Content) -> some View {
        // Reserve a separate row: a stack-level inset can cover the native Back
        // button, while an inset on the root content disappears on a push.
        VStack(spacing: 0) {
            PM5SessionStatusView(model: model, showsDeviceShortcut: tab != .device) {
                firmwareDestination = nil
                deviceRoot = UUID()
                selectedTab = .device
            }
            // Let safety messages wrap before the scrollable page claims its share.
            .layoutPriority(1)
            NavigationStack {
                content()
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
        .tag(tab)
    }

    var body: some View {
        Group {
            if model.appLock.isLocked { PM5LockedView(model: model) }
            else { workspace }
        }
        .background(PM5PrivacyCover(obscured: model.appLock.isEnabled && scenePhase != .active))
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.appDidEnterBackground() }
            if phase == .active { model.appDidBecomeActive() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            model.retryLocalStorage()
        }
    }

    private var workspace: some View {
        let active = scenePhase == .active
        let offeredFile = model.offeredIncomingFile(in: incoming, active: active)
        let incomingFailure = offeredFile == nil ? model.incomingFileFailure(in: incoming, active: active) : nil
        return TabView(selection: $selectedTab) {
            page(.device, title: "Proxmark5") { PM5DeviceView(model: model, firmwareDestination: firmwareDestination) }
                .id(deviceRoot)
                .tabItem { Label("Device", systemImage: "antenna.radiowaves.left.and.right") }
            page(.scan, title: "Scan") { PM5ScanView(model: model) }
                .tabItem { Label("Scan", systemImage: "waveform.path") }
            page(.memory, title: "Memory") { PM5MemoryView(model: model) }
                .tabItem { Label("Memory", systemImage: "memorychip") }
            page(.advanced, title: "Advanced") { PM5AdvancedView(model: model) }
                .tabItem { Label("Advanced", systemImage: "slider.horizontal.3") }
            page(.vault, title: "Vault") { PM5VaultView(model: model) }
                .id(vaultRoot)
                .tabItem { Label("Vault", systemImage: "archivebox") }
        }
        .sheet(item: Binding(
            get: { offeredFile },
            set: { _ in }
        )) { file in
            if !model.appLock.isLocked && scenePhase == .active {
                PM5IncomingFileSheet(file: file, confirm: { confirmIncomingFile(file) }, cancel: { incoming.cancel(file) })
                .interactiveDismissDisabled()
            }
        }
        .onChange(of: incomingFailure, initial: true) { _, _ in
            if let failure = model.takeIncomingFileFailure(in: incoming, active: scenePhase == .active) {
                model.errorText = failure.message
            }
        }
        .alert("PM5 Companion", isPresented: Binding(
            get: { model.isPresentingError },
            set: { presented in
                // SwiftUI can update this binding while reconciling presentation.
                // Keying on the error token means a deferred dismissal can
                // never erase a newer error, even when its text is identical.
                guard !presented else { return }
                let dismissedToken = model.errorToken
                Task { @MainActor in
                    if model.errorToken == dismissedToken { model.isPresentingError = false }
                }
            }
        )) {
            Button("OK", role: .cancel) { model.isPresentingError = false }
        } message: {
            Text(model.errorText ?? "Unexpected error")
        }
    }

    private func confirmIncomingFile(_ file: PM5IncomingFile) {
        Task {
            guard let kind = await model.confirmIncomingFile(file, in: incoming, active: scenePhase == .active) else { return }
            switch kind {
            case .operatingSystem, .module:
                firmwareDestination = kind
                deviceRoot = UUID()
                selectedTab = .device
            case .binary, .json:
                vaultRoot = UUID()
                selectedTab = .vault
            }
        }
    }
}

/// A fob chosen for copying. The fob type itself has no identity of its own.
private struct FobToCopy: Identifiable {
    let fob: PM5LFTag
    var id: String { fob.format.rawValue + ":" + fob.id }
}

/// Copying a fob: what happens, in steps, with a consent that starts off.
private struct PM5FobCopySheet: View {
    @ObservedObject var model: PM5ViewModel
    let fob: PM5LFTag
    @Environment(\.dismiss) private var dismiss
    @State private var isAuthorized = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    LabeledContent("\(fob.format.name) ID", value: fob.id)
                        .monospacedDigit()
                    if let detail = fob.detail { LabeledContent("Decoded", value: detail) }
                    PM5WarningText("The blank’s old content is overwritten and can’t be saved first.")
                    Text("1. Take the original away from the PM5.\n2. Put a T5577 there, the rewritable kind sold for fob copies.")
                    Text("Companion checks that the original is gone, writes the ID, then reads the blank back.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("The blank is on the PM5, and this is my fob or I have permission to copy it", isOn: $isAuthorized)
                    Button("Copy to Blank", role: .destructive) {
                        model.copyLFTag(fob)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isAuthorized || !model.canUseRF || model.isBusy)
                }
                .padding()
            }
            .navigationTitle("Copy this fob to a blank")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

private struct PM5IncomingFileSheet: View {
    let file: PM5IncomingFile
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("Name", value: file.name)
                LabeledContent("Kind", value: file.kind.title)
                LabeledContent("Size", value: file.size.formatted(.byteCount(style: .file)))
                Text(file.kind.explanation)
            }
            .navigationTitle("Open File")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel, action: cancel) }
                ToolbarItem(placement: .confirmationAction) { Button(file.kind.action, action: confirm) }
            }
        }
    }
}

struct PM5Card<Content: View>: View {
    let title: String
    let content: Content
    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title.uppercased())
                .font(.system(.caption2, design: .rounded).weight(.bold))
                .tracking(1.5)
                .foregroundStyle(.secondary)
            content
        }
        .padding(17)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 19))
    }
}

struct PM5Page<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) { content }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 24)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }
}

@MainActor
struct PM5BusyLine: View {
    @ObservedObject var model: PM5ViewModel
    var body: some View {
        if model.isBusy {
            HStack(spacing: 9) {
                ProgressView().controlSize(.small)
                Text(model.progress).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor
struct PM5DeviceView: View {
    @ObservedObject var model: PM5ViewModel
    var firmwareDestination: PM5IncomingFile.Kind?
    @AppStorage("PM5WiFiHost") private var wifiHost = ""
    @AppStorage("PM5WiFiPort") private var wifiPort = "18888"
    @State private var setupSSID = ""
    @State private var setupPassword = ""
    @State private var understandsWiFiSecurity = false
    @State private var showingJournalRecovery = false
    @State private var showingRFRecovery = false
    @State private var showingLogShare = false
    @State private var shareText = ""
    var body: some View {
        ScrollViewReader { scroll in
            devicePage.onAppear {
                if let firmwareDestination { scroll.scrollTo(firmwareDestination, anchor: .top) }
            }
        }
    }

    private var devicePage: some View {
        PM5Page {
            PM5Card(title: "Wireless connection") {
                if model.isReconnectPending {
                    Button("Cancel automatic reconnect", role: .cancel) { model.cancelAutomaticReconnect() }
                        .buttonStyle(.bordered)
                }
                HStack(spacing: 10) {
                    Image(systemName: model.isResponsive ? "checkmark.circle.fill" : "circle.dotted")
                        .foregroundStyle(model.isResponsive ? Color.green : Color.orange)
                    Text(model.connectionText).font(.subheadline.weight(.semibold))
                    Spacer()
                }
                Picker("Connection method", selection: Binding(
                    get: { model.transport },
                    set: { model.selectTransport($0) })) {
                    ForEach(PM5ViewModel.TransportKind.allCases, id: \.self) { method in
                        Text(method.rawValue).tag(method)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(model.isConnected || model.isConnecting || model.isBusy)

                if model.transport == .bluetooth {
                    HStack {
                        Button { model.scan() } label: {
                            Label(model.isSearching ? "Scan again" : "Find PM5", systemImage: "magnifyingglass")
                        }.buttonStyle(.borderedProminent)
                            .disabled(model.isConnecting || model.isConnected || model.isBusy)
                        if model.isConnected {
                            Button("Disconnect", role: .destructive) { model.disconnect() }
                                .buttonStyle(.bordered)
                        } else if model.isConnecting {
                            Button("Cancel connection") { model.disconnect() }.buttonStyle(.bordered)
                        } else if model.isSearching {
                            Button("Stop") { model.stopScan() }.buttonStyle(.bordered)
                        }
                    }
                    if let device = model.lastBluetoothDevice, !model.isConnected, !model.isConnecting {
                        HStack {
                            Button { model.reconnectLast() } label: {
                                Label("Reconnect to \(device.name)", systemImage: "antenna.radiowaves.left.and.right")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.isBusy)
                            Button("Forget") { model.forgetLastBluetoothDevice() }
                                .buttonStyle(.bordered)
                        }
                    }
                    ForEach(model.nearby) { device in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.name).font(.subheadline.weight(.medium))
                                Text("RSSI \(device.rssi) dBm")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Connect") { model.connect(to: device.id) }
                                .disabled(model.isConnected || model.isConnecting || model.isBusy)
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Connect to \(device.name)")
                                .accessibilityIdentifier("Connect")
                        }
                    }
                    if model.isSearching && model.nearby.isEmpty {
                        Label("Looking for AE86 / Proxmark5…", systemImage: "dot.radiowaves.left.and.right")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Connect directly to the BWM TCP server on your own private Wi-Fi. Configure it from this app while connected over BLE; no Mac is required.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("192.168.1.50", text: $wifiHost)
                            .textContentType(.none)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("PM5 private IPv4 address")
                        TextField("18888", text: $wifiPort)
                            .keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 85)
                            .accessibilityLabel("PM5 TCP port")
                    }
                    if model.isConnected || model.isConnecting {
                        Button(model.isConnecting ? "Cancel connection" : "Disconnect", role: .destructive) { model.disconnect() }
                            .buttonStyle(.bordered)
                    } else {
                        Button { model.connectWiFi(host: wifiHost, port: wifiPort) } label: {
                            Label("Connect directly over Wi-Fi", systemImage: "wifi")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Label("TCP port \(wifiPort) is unencrypted. Use only your own trusted Wi-Fi / hotspot. Public IP addresses are blocked.", systemImage: "exclamationmark.shield")
                        .font(.caption2).foregroundStyle(.orange)
                }
            }

            if model.isRecoveryReady && !model.rfShutdownUnconfirmed {
                PM5Card(title: "Device tools") {
                    PM5DeviceDashboardView(model: model)
                    Divider()
                    NavigationLink {
                        PM5Page { PM5TuningView(model: model) }
                            .navigationTitle("Antenna & lights")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Label("Antenna tuning & RGB", systemImage: "waveform.path.ecg")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .accessibilityIdentifier("tuning.open")
                    Divider()
                    Toggle("Reconnect automatically", isOn: $model.autoReconnectEnabled)
                        .accessibilityIdentifier("device.reconnect")
                    Text("Try the same endpoint once after an idle disconnect or successful update, only while this app is open. Never resume scanning or flashing. Use trusted networks only.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if model.transport == .bluetooth && model.isConnected {
                PM5Card(title: "Wi-Fi setup over Bluetooth") {
                    Text("Join the PM5 to a trusted 2.4 GHz Wi-Fi network. You can then disconnect BLE and choose Wi-Fi to connect directly. Passwords are not saved.")
                        .font(.caption).foregroundStyle(.secondary)
                    PM5CurrentWiFiButton(ssid: $setupSSID, password: $setupPassword)
                        .disabled(model.isBusy)
                    TextField("Wi-Fi network name (SSID)", text: $setupSSID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    SecureField("Wi-Fi password (empty for open network)", text: $setupPassword)
                        .textContentType(.password)
                        .textFieldStyle(.roundedBorder)
                    Toggle("I understand setup sends the password over an unencrypted BLE link", isOn: $understandsWiFiSecurity)
                        .font(.caption)
                    HStack {
                        Button("Check Wi-Fi status") { model.refreshWiFiStatus() }
                            .disabled(model.isBusy)
                        Button("Configure Wi-Fi") {
                            if model.configureWiFi(ssid: setupSSID, password: setupPassword, port: wifiPort) {
                                setupPassword = ""
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isBusy || !understandsWiFiSecurity || setupSSID.isEmpty)
                    }
                    .buttonStyle(.bordered)
                    Button("Turn BWM Wi-Fi off") { model.stopBWMWiFi() }
                        .buttonStyle(.bordered)
                        .disabled(model.isBusy)
                    if let settings = model.wifiSettings {
                        Text("BWM Wi-Fi: \(settings.stateDescription)")
                            .font(.caption).foregroundStyle(.secondary)
                        if settings.isUDP == true {
                            Text("The BWM is serving UDP; this app connects over TCP. Configure Wi-Fi here again to switch it to TCP.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        if let address = settings.address {
                            Text("Assigned IPv4: \(address)")
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                            Button("Use this Wi-Fi address") {
                                wifiHost = address
                                model.disconnect()
                            }
                            .font(.caption)
                            .disabled(model.isBusy || model.isLifecycleTransitioning || settings.isUDP == true)
                            if settings.isUDP != true {
                                Text("After BLE disconnects, choose the Wi-Fi connection method above.")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text("The stock BWM BLE and TCP transports do not encrypt or authenticate commands. Configure only in a trusted RF/network environment; don't use a sensitive Wi-Fi password on an untrusted BLE link.")
                        .font(.caption2).foregroundStyle(.orange)
                }
            }

            PM5Card(title: "Device telemetry") {
                if let recoveryError = model.recoveryError {
                    Text("Device recovery state unavailable").font(.headline)
                    PM5WarningText(recoveryError)
                    // The sheet stays mounted on the page so a successful
                    // recovery (which nils this error) cannot tear it down
                    // before the outcome text is shown.
                    Button("Recover damaged journal…") { showingJournalRecovery = true }
                    Button("Retry loading recovery state") { model.retryRecoveryLoad() }
                        .disabled(model.isBusy || model.isVaultBusy || model.isLifecycleTransitioning)
                } else if !model.isRecoveryReady {
                    ProgressView("Loading device recovery state…")
                }
                if !model.pendingRFRecoveries.isEmpty {
                    Button("Resolve an RF recovery record…") { showingRFRecovery = true }
                        .accessibilityIdentifier("rf.recovery.open")
                        .disabled(model.isBusy || model.isVaultBusy || !model.isRecoveryReady || model.isLifecycleTransitioning)
                }
                if !model.rfLifecycleMessage.isEmpty {
                    Text(model.rfShutdownUnconfirmed ? "RF shutdown unconfirmed" : "RF session")
                        .font(.headline)
                    Text(model.rfLifecycleMessage)
                        .font(.caption)
                        .foregroundStyle(model.rfShutdownUnconfirmed ? Color.orange : Color.secondary)
                }
                if model.isLifecycleTransitioning { ProgressView("Closing PM5 session…") }
                Text(model.revalidationBlocker ?? model.compatibilityMessage)
                    .font(.caption)
                    .foregroundStyle(model.canUseRF ? Color.secondary : Color.orange)
                if let capabilities = model.capabilities {
                    Text("Capabilities v\(capabilities.version) · PM5 \(capabilities.isPM5 ? "reported" : "not reported") · BWM \(capabilities.hasBWM ? "reported" : "not reported")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Button("Ping") { model.ping() }
                    Button("Version") { model.readVersion() }
                    Button("Battery") { model.refreshBattery() }
                    Button("BLE policy") { model.refreshBLE() }
                }
                .buttonStyle(.bordered)
                .font(.caption)
                .disabled(!model.isConnected || model.isBusy || !model.isRecoveryReady
                          || model.requiresRecoveryValidation || model.isLifecycleTransitioning)
                if let version = model.version {
                    Text(version).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
                if let battery = model.battery, battery.isPresent && battery.gaugeOK {
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(battery.chargePercent)%")
                            .font(.system(.largeTitle, design: .rounded).weight(.bold))
                            .foregroundStyle(.mint)
                        VStack(alignment: .leading) {
                            Text("\(battery.voltageMillivolts) mV • \(battery.currentMilliamps) mA")
                            Text("Health \(battery.healthPercent)% • \(String(format: "%.1f", battery.temperatureCelsius)) °C")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    ProgressView(value: Double(max(0, min(battery.chargePercent, 100))), total: 100).tint(.mint)
                } else if model.battery != nil {
                    Text("Battery telemetry unavailable (module or gauge not responding).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let security = model.bleDetails {
                    Text("BLE: \(security.enabled.map { $0 ? "enabled" : "disabled" } ?? "state unknown") • \(security.bondingRequired.map { $0 ? "bonding required" : "unencrypted / open" } ?? "bonding policy unknown")")
                        .font(.caption).foregroundStyle(security.bondingRequired == true ? Color.secondary : Color.orange)
                    Text("Name \(security.name) · address \(security.address)")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                PM5BusyLine(model: model)
            }

            if model.isConnected && model.capabilities?.hasBWM == true {
                PM5BWMSettingsView(model: model)
            }

            PM5FirmwareUpdateView(model: model).id(PM5IncomingFile.Kind.module)
            PM5OSUpdateView(model: model).id(PM5IncomingFile.Kind.operatingSystem)

            PM5Card(title: "Diagnostics") {
                Button { model.readStatus() } label: {
                    Label("Collect hardware status", systemImage: "waveform.path.ecg")
                }
                .disabled(!model.isConnected || model.isBusy || !model.isRecoveryReady
                          || model.requiresRecoveryValidation || model.isLifecycleTransitioning)
                Button {
                    shareText = PM5LogRedactor.sanitize(model.logs.joined(separator: "\n"))
                    showingLogShare = true
                } label: {
                    Label("Share redacted diagnostics", systemImage: "square.and.arrow.up")
                }
                Text("Local and shared logs redact common identifiers and credentials. Review diagnostics before sharing.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("diagnostics.privacy")
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(model.logs.enumerated()), id: \.offset) { _, text in
                            Text(text).font(.system(.caption2, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(height: 190)
            }
            Text("Only operate on your own tags and authorized systems. Stock BWM BLE and Wi-Fi may be unauthenticated and unencrypted; use in a trusted environment.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        // Mounted on the page, not on the conditional branches: a workflow
        // success that clears its trigger must not dismiss the sheet early.
        .sheet(isPresented: $showingJournalRecovery) { PM5JournalRecoveryView(model: model) }
        .sheet(isPresented: $showingRFRecovery) { PM5RFRecoveryView(model: model) }
        .sheet(isPresented: $showingLogShare) {
            ShareLink(item: shareText) {
                Label("Share redacted diagnostics", systemImage: "square.and.arrow.up")
            }
            .padding()
        }
    }
}

@MainActor
struct PM5FirmwareUpdateView: View {
    @ObservedObject var model: PM5ViewModel
    @State private var showingImporter = false
    @State private var confirmingUpdate = false

    var body: some View {
        let state = model.firmwareUpdate
        PM5Card(title: "BWM firmware update") {
            Text("Update the ESP32-C2 wireless module over Wi-Fi. For the main operating system, use PM5 OS update below.")
                .font(.subheadline)
            Text("This app supports BWM updates over Wi-Fi only. Configure Wi-Fi over Bluetooth above, then connect using Wi-Fi. The PM5 OS must be one of this app's reviewed builds; modified builds are refused.")
                .font(.caption).foregroundStyle(.secondary)
            if let runningVersion = state.runningVersion {
                Text("Running BWM version: \(runningVersion)").font(.callout)
            }
            if let record = state.verificationRecord {
                Text(state.verificationHeading)
                    .font(.headline)
                Text("\(record.filename) · Expected version: \(record.imageVersion.isEmpty ? "unspecified" : record.imageVersion)")
                    .font(.caption)
                Text("Recorded device: \(record.device.description)").font(.caption)
                Text("SHA-256: \(record.imageSHA256)")
                    .font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                Text("Endpoint matching is not hardware authentication. A version match does not verify installed image bytes.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Button("Read BWM version") { model.readBWMVersion() }
                .disabled(!model.isConnected || model.isBusy || model.capabilities?.hasBWM != true
                          || !model.isRecoveryReady || model.requiresRecoveryValidation || model.isLifecycleTransitioning)
            Button("Choose firmware .bin…") { showingImporter = true }
                .disabled(model.isBusy || state.isImporting)
            if state.isImporting { ProgressView("Reading firmware image…") }
            if let image = state.image {
                Text(state.filename).font(.callout).textSelection(.enabled)
                Text("\(image.bytes.count) bytes · Image version: \(image.version.isEmpty ? "unspecified" : image.version)")
                    .font(.caption).foregroundStyle(.secondary)
                if state.isUpdating || state.bytesSent > 0 {
                    ProgressView(value: Double(state.bytesSent), total: Double(image.bytes.count)) {
                        Text("Bytes transferred")
                    }
                }
                Button("Update BWM over Wi-Fi") { confirmingUpdate = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canUpdateFirmware)
                if let blocker = model.firmwareUpdateBlocker {
                    PM5WarningText(blocker)
                }
            }
            Text(state.message).font(.caption).foregroundStyle(.secondary)
            Text("Keep PM5 powered and this app open until finalization completes. Interrupted uploads must restart from the beginning.")
                .font(.caption)
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): model.importFirmware(from: url)
            case .failure(let error): model.errorText = error.localizedDescription
            }
        }
        .onChange(of: model.connectionEpoch) { confirmingUpdate = false }
        .confirmationDialog("Install the selected BWM firmware?", isPresented: $confirmingUpdate, titleVisibility: .visible) {
            Button("Install firmware", role: .destructive) { model.updateBWMFirmware() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Install \(state.filename) on the connected wireless module. Use a trusted BWM image and stable power. The module will reboot and disconnect; reconnect afterward to verify its version.")
        }
    }
}

@MainActor
struct PM5ScanView: View {
    @ObservedObject var model: PM5ViewModel
    @State private var format: PM5LFFormat = .em410x
    @State private var fobToCopy: FobToCopy?
    @Environment(\.scenePhase) private var scenePhase
    private var available: Bool { model.canUseRF && !model.isBusy }

    var body: some View {
        PM5Page {
            PM5InventoryView(model: model)
            PM5Card(title: "High frequency · 13.56 MHz") {
                if model.isIdentifying {
                    Button("Stop looking", role: .destructive) { model.stopIdentify() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button { model.identifyUntilFound() } label: {
                        Label("Identify until a tag is found", systemImage: "viewfinder")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.borderedProminent).disabled(!available)
                }
                Text("Looks for ISO 14443-A and B, ISO 15693, ST25TB or SRx, FeliCa, and iCLASS or PicoPass, if supported by your PM5.")
                    .font(.caption).foregroundStyle(.secondary)
                Button { model.scanISO14443A() } label: {
                    Label("Identify ISO 14443-A", systemImage: "waveform.path")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.bordered).disabled(!available)
                Button { model.scanISO15693() } label: {
                    Label("Inventory ISO 15693 (NFC-V)", systemImage: "radiowaves.left")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.bordered).disabled(!available)
                if let tag = model.lastTag {
                    Divider()
                    Text("ISO 14443-A").font(.caption).foregroundStyle(.secondary)
                    Text(tag.uid).font(.system(.headline, design: .monospaced)).textSelection(.enabled)
                    Text("ATQA \(tag.atqa) · SAK \(tag.sak) · ATS \(tag.ats)")
                        .font(.caption2).foregroundStyle(.secondary)
                    tagFacts(model.lastTagDetails)
                    Button("Save HF-A UID to vault") { model.saveLastTag() }.buttonStyle(.bordered)
                        .disabled(model.isVaultBusy || model.tagVaultError != nil)
                }
                if let tag = model.lastTypeV {
                    Divider()
                    Text("ISO 15693").font(.caption).foregroundStyle(.secondary)
                    Text(tag.uid).font(.system(.headline, design: .monospaced)).textSelection(.enabled)
                    tagFacts(model.lastTypeVDetails)
                    Button("Save NFC-V UID to vault") { model.saveLastTypeV() }.buttonStyle(.bordered)
                        .disabled(model.isVaultBusy || model.tagVaultError != nil)
                }
                if let card = model.lastOtherCard {
                    Divider()
                    Text(card.family.name).font(.caption).foregroundStyle(.secondary)
                    Text(card.id).font(.system(.headline, design: .monospaced)).textSelection(.enabled)
                    Text(card.family.note).font(.caption).foregroundStyle(.secondary)
                }
            }
            PM5Card(title: "Low frequency · 125 kHz") {
                Picker("LF format", selection: $format) {
                    ForEach(PM5LFFormat.allCases, id: \.self) { choice in
                        Text(choice.name).tag(choice)
                    }
                }
                .disabled(model.isBusy)
                Text("Continuous monitor; press Stop when finished. T55xx and other formats are not decoded.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.radioMode == .lfWatch {
                    Button(role: .destructive) { model.stopLongOperation() } label: {
                        Label("Stop LF monitoring", systemImage: "stop.fill")
                    }.buttonStyle(.borderedProminent)
                } else {
                    Button { model.startLFWatch(format) } label: {
                        Label("Watch for \(format.name) tags", systemImage: "dot.radiowaves.left.and.right")
                    }.buttonStyle(.bordered).disabled(!available)
                }
                if let tag = model.lastLFTag {
                    Text(tag.format.label).font(.caption).foregroundStyle(.secondary)
                    Text(tag.id).font(.system(.headline, design: .monospaced)).textSelection(.enabled)
                    if let detail = tag.detail { Text(detail).font(.subheadline) }
                    if PM5LFCopy.supports(tag) {
                        Button("Copy to a Blank…", systemImage: "doc.on.doc") { fobToCopy = FobToCopy(fob: tag) }
                            .buttonStyle(.bordered).disabled(!available)
                    } else {
                        PM5WarningText(tag.detail == "Holds more data than this ID"
                            ? "This fob holds more than its ID, so it can’t be copied here."
                            : "Only EM410x and HID Prox fobs can be copied to a blank.")
                    }
                    Button("Save LF ID to vault") { model.saveLastLF() }
                        .disabled(model.isVaultBusy || model.tagVaultError != nil)
                    if let notice = model.tagWriteNotice {
                        Label(notice, systemImage: "checkmark.circle").font(.caption)
                    }
                }
            }
            PM5BusyLine(model: model)
            Text("Both wireless transports send native binary PM5 commands, not desktop CLI text. Tag decoders are limited to the families shown.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .sensoryFeedback(.success, trigger: model.tagFoundCount)
        .sheet(item: $fobToCopy) { PM5FobCopySheet(model: model, fob: $0.fob) }
        .onChange(of: scenePhase) { _, phase in if phase == .background { fobToCopy = nil } }
    }

    @ViewBuilder
    private func tagFacts(_ details: PM5TagDetails?) -> some View {
        if let details {
            ForEach(details.facts) { fact in
                if details.hasValidSignature == false && fact.id == "Genuine NXP chip" {
                    PM5WarningText(fact.value)
                } else {
                    Text("\(fact.title): \(fact.value)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}
