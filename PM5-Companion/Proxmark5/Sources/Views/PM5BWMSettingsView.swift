import SwiftUI

/// BWM module settings reached over the PM5 link: auto power-off, Wi-Fi stop and
/// Bluetooth pairing. Nothing here is sent until the user presses a control.
@MainActor
struct PM5BWMSettingsView: View {
    @ObservedObject var model: PM5ViewModel
    @State private var autoOffEnabled = false
    @State private var idleSeconds: UInt32 = 0
    @State private var unplugPowersOff = false
    @State private var passkey = ""
    @State private var confirmingPairing: PairingChange?

    private enum PairingChange { case require, turnOff }

    private var controlsDisabled: Bool {
        model.isBusy || !model.isRecoveryReady || model.requiresRecoveryValidation || model.isLifecycleTransitioning
    }

    /// Off and the offered presets, plus whatever the module currently uses so the
    /// picker never silently replaces an unlisted value.
    private var idleChoices: [UInt32] {
        var choices: [UInt32] = [0, 300, 900, 1800, 3600]
        if let current = model.autoOff?.idleSeconds, !choices.contains(current) { choices.append(current) }
        return choices
    }

    private static func idleLabel(_ seconds: UInt32) -> String {
        seconds == 0 ? "Off" : seconds.isMultiple(of: 60) ? "\(seconds / 60) min" : "\(seconds) s"
    }

    @ViewBuilder private var powerControls: some View {
        if let on = model.pm5PowerSave {
            Divider()
            HStack {
                Text("PM5 power save: \(on ? "on" : "off")")
                Spacer()
                Button(on ? "Turn off" : "Turn on") { model.setPM5PowerSave(!on) }
                    .accessibilityLabel(on ? "Turn off PM5 power save" : "Turn on PM5 power save")
            }
            Text("Resets to on when the PM5 restarts.").font(.caption).foregroundStyle(.secondary)
        }
        if let on = model.bwmPowerSave {
            HStack {
                Text("BWM power save: \(on ? "on" : "off")")
                Spacer()
                Button(on ? "Turn off" : "Turn on") { model.setBWMPowerSave(!on) }
                    .accessibilityLabel(on ? "Turn off BWM power save" : "Turn on BWM power save")
            }
            Text("Off keeps the module at full clock and advertising fast; uses more battery. Stored on the module.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let sleep = model.wifiSleep {
            Menu("Wi-Fi modem sleep: \(String(describing: sleep.mode).capitalized)") {
                ForEach(PM5BWMWiFiSleep.Mode.allCases, id: \.rawValue) { mode in
                    Button(String(describing: mode).capitalized) { model.setWiFiSleep(mode) }
                }
            }
            if sleep.wifiOff {
                Text("Wi-Fi is off; applies at the next start.").font(.caption).foregroundStyle(.secondary)
            }
        }
        HStack {
            Button("Pause charging") { model.setBWMCharging(false) }
            Button("Resume charging") { model.setBWMCharging(true) }
        }.buttonStyle(.bordered)
        Text("One-shot: the charger returns to its default within a few minutes.")
            .font(.caption).foregroundStyle(.secondary)
    }

    var body: some View {
        PM5Card(title: "BWM settings") {
            Button("Read BWM settings") { model.refreshBWMSettings() }
                .accessibilityIdentifier("bwm.read")
                .disabled(controlsDisabled)

            if let settings = model.autoOff {
                Text(settings.enabled ? "Idle power-off: \(Self.idleLabel(settings.idleSeconds))" : "Idle power-off: off")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("bwm.autooff.idle")
                Toggle("Automatic power-off", isOn: $autoOffEnabled).disabled(controlsDisabled)
                Toggle("Power off when USB is unplugged", isOn: $unplugPowersOff).disabled(controlsDisabled)
                Picker("Idle power-off on battery", selection: $idleSeconds) {
                    ForEach(idleChoices, id: \.self) { Text(Self.idleLabel($0)).tag($0) }
                }
                .disabled(controlsDisabled)
                Button("Save power settings") {
                    model.setAutoOff(enabled: autoOffEnabled, idleSeconds: idleSeconds, unplugPowersOff: unplugPowersOff)
                }
                .buttonStyle(.bordered)
                .disabled(controlsDisabled)
                if !settings.persisted {
                    Text("The module did not store this setting; it resets at the next boot.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }

            powerControls.disabled(controlsDisabled)
            Divider()
            Button("Read BWM diagnostics") { model.refreshBWMInfo() }
                .disabled(controlsDisabled || !model.canReadBWMInfo)
            if !model.canReadBWMInfo {
                Text("Needs a PM5 OS from December 2026 or newer on the app's list.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.bwmInfo?.summaryLines ?? [], id: \.self) { line in
                Text(line).font(.system(.caption2, design: .monospaced))
            }
            if let security = model.bleDetails {
                Divider()
                Text("Bluetooth pairing: \(security.bondingRequired.map { $0 ? "required" : "not required" } ?? "unknown")")
                    .font(.subheadline.weight(.semibold))
                if security.bondingRequired == true, security.usesFactoryPasskey {
                    Text("The factory passkey 123456 is in use. Set your own.")
                        .font(.caption).foregroundStyle(.orange)
                }
                SecureField("New 6-digit passkey", text: $passkey)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .disabled(controlsDisabled)
                if security.bondingRequired == true {
                    HStack {
                        Button("Change passkey") { if model.changeBLEPasskey(passkey) { passkey = "" } }
                            .disabled(controlsDisabled)
                        Button("Turn pairing off…") { confirmingPairing = .turnOff }
                            .disabled(controlsDisabled)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("Require pairing…") { confirmingPairing = .require }
                        .buttonStyle(.bordered)
                        .disabled(controlsDisabled)
                }
            }

            Text("Pairing protects Bluetooth only; BWM Wi-Fi stays unauthenticated. Changing pairing restarts the module's Bluetooth and drops a Bluetooth connection. If the passkey is lost, turn pairing off from a Mac over USB with \"pm5 bwm ble pairing --off\" (firmware before December 2026: \"hw bwm ble pairing --off\"). If iOS then refuses to reconnect, remove the PM5 under Settings › Bluetooth.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .onChange(of: model.autoOff) { _, settings in
            guard let settings else { return }
            autoOffEnabled = settings.enabled
            idleSeconds = settings.idleSeconds
            unplugPowersOff = settings.unplugPowersOff
        }
        .confirmationDialog(confirmingPairing == .turnOff ? "Turn Bluetooth pairing off?" : "Require Bluetooth pairing?",
                            isPresented: Binding(get: { confirmingPairing != nil }, set: { if !$0 { confirmingPairing = nil } }),
                            titleVisibility: .visible) {
            Button(confirmingPairing == .turnOff ? "Turn pairing off" : "Require pairing", role: .destructive) {
                if confirmingPairing == .turnOff {
                    model.disableBLEPairing()
                } else if model.enableBLEPairing(passkey: passkey) {
                    passkey = ""
                }
                confirmingPairing = nil
            }
            Button("Cancel", role: .cancel) { confirmingPairing = nil }
        } message: {
            Text(confirmingPairing == .turnOff
                 ? "Any nearby phone can connect to the PM5 over Bluetooth and send commands unauthenticated. The module restarts its Bluetooth and this connection drops."
                 : "Only a paired iPhone can use the PM5's Bluetooth. Keep the passkey you entered; the module restarts its Bluetooth and this connection drops.")
        }
    }
}
