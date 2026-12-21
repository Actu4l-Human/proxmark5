import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class PM5DeviceDashboard {
    private static let defaultsKey = "PM5DeviceDashboard.v1"
    private static let maximumEndpoints = 8
    private static let maximumSamples = 96
    private static let maximumReceipts = 32
    private static let retention: TimeInterval = 30 * 86_400
    private static let sampleInterval: TimeInterval = 5 * 60
    private static let maximumStoredBytes = 256 * 1024

    private struct EndpointHistory: Codable {
        var battery: [PM5BatterySample] = []
        var updates: [PM5UpdateReceipt] = []
        var lastActivity: Date { max(battery.last?.date ?? .distantPast, updates.last?.date ?? .distantPast) }
    }

    private struct History: Codable {
        let salt: UUID
        var endpoints: [String: EndpointHistory] = [:]
    }

    private let defaults: UserDefaults
    private let now: () -> Date
    private var history: History
    private(set) var health: PM5DeviceHealth?
    private(set) var requiresReconnect = false

    init(defaults: UserDefaults, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        if let data = defaults.data(forKey: Self.defaultsKey),
           data.count <= Self.maximumStoredBytes,
           let decoded = try? JSONDecoder().decode(History.self, from: data),
           decoded.endpoints.count <= Self.maximumEndpoints,
           decoded.endpoints.allSatisfy({ key, endpoint in
               key.utf8.count == 44 && Data(base64Encoded: key)?.count == SHA256.byteCount &&
                   Self.isValid(endpoint)
           }) {
            history = decoded
            if prune(at: now()) { saveHistory() }
        } else {
            history = History(salt: UUID())
            defaults.removeObject(forKey: Self.defaultsKey)
        }
    }

    private static func isValid(_ endpoint: EndpointHistory) -> Bool {
        endpoint.battery.count <= maximumSamples && endpoint.updates.count <= maximumReceipts &&
            endpoint.battery.allSatisfy { (0...100).contains($0.chargePercent) } &&
            endpoint.updates.allSatisfy { receipt in
                receipt.version.map { PM5UpdateReceipt.isFirmwareLabel($0, for: receipt.component) } ?? true
            }
    }

    func beginHealthCheck() { health = nil }

    func finishHealthCheck(_ result: PM5DeviceHealth) {
        health = result
        switch result.capabilitiesCheck {
        case .changed, .unavailable: requiresReconnect = true
        case .matches: break
        }
    }

    func disconnected() {
        health = nil
        requiresReconnect = false
    }

    func recordBattery(_ battery: PM5Battery, device: PM5DeviceContext) {
        guard PM5BatteryAnalytics.hasValidCharge(battery) else { return }
        let timestamp = now()
        let key = endpointKey(device)
        let pruned = prune(at: timestamp)
        if let last = history.endpoints[key]?.battery.last,
           timestamp >= last.date, timestamp.timeIntervalSince(last.date) < Self.sampleInterval {
            if pruned { saveHistory() }
            return
        }
        ensureEndpoint(key)
        let count = history.endpoints[key]?.battery.count ?? 0
        if count >= Self.maximumSamples {
            history.endpoints[key]?.battery.removeFirst(count - Self.maximumSamples + 1)
        }
        history.endpoints[key]?.battery.append(PM5BatterySample(
            date: timestamp, chargePercent: battery.chargePercent, currentMilliamps: battery.currentMilliamps,
            temperatureCelsius: battery.temperatureCelsius, healthPercent: PM5BatteryAnalytics.capacityHealthPercent(battery)))
        saveHistory()
    }

    /// Call with a firmware label and an app-authored outcome, never a filename or error detail.
    func recordUpdate(_ component: String, version: String, outcome: String, device: PM5DeviceContext) {
        guard let component = PM5UpdateReceipt.Component(rawValue: component),
              let outcome = PM5UpdateReceipt.Outcome(rawValue: outcome) else { return }
        let version = PM5UpdateReceipt.safeVersion(version, for: component, device: device)
        let timestamp = now()
        let key = endpointKey(device)
        let pruned = prune(at: timestamp)
        if outcome.isVersionCheck,
           let last = history.endpoints[key]?.updates.last(where: { $0.component == component }),
           last.version == version, last.result == outcome {
            if pruned { saveHistory() }
            return
        }
        ensureEndpoint(key)
        let count = history.endpoints[key]?.updates.count ?? 0
        if count >= Self.maximumReceipts {
            history.endpoints[key]?.updates.removeFirst(count - Self.maximumReceipts + 1)
        }
        history.endpoints[key]?.updates.append(PM5UpdateReceipt(id: UUID(), date: timestamp, component: component,
                                                               version: version, result: outcome))
        saveHistory()
    }

    func batteryHistory(for device: PM5DeviceContext) -> [PM5BatterySample] {
        let cutoff = now().addingTimeInterval(-Self.retention)
        return history.endpoints[endpointKey(device)]?.battery.filter { $0.date >= cutoff } ?? []
    }

    func updateHistory(for device: PM5DeviceContext) -> [PM5UpdateReceipt] {
        let cutoff = now().addingTimeInterval(-Self.retention)
        guard let updates = history.endpoints[endpointKey(device)]?.updates else { return [] }
        return updates.reversed().filter { $0.date >= cutoff }
    }

    func clearHistory(for device: PM5DeviceContext) {
        let key = endpointKey(device)
        if history.endpoints.removeValue(forKey: key) != nil { saveHistory() }
    }

    // A local pseudonym, not an authenticated hardware ID. Cross-transport correlation is deliberately absent.
    private func endpointKey(_ device: PM5DeviceContext) -> String {
        let value = "\(history.salt.uuidString)\n\(device.transport)\n\(device.endpoint)"
        return Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    private func ensureEndpoint(_ key: String) {
        guard history.endpoints[key] == nil else { return }
        if history.endpoints.count == Self.maximumEndpoints,
           let oldest = history.endpoints.min(by: { lhs, rhs in
               if lhs.value.lastActivity == rhs.value.lastActivity { return lhs.key < rhs.key }
               return lhs.value.lastActivity < rhs.value.lastActivity
           })?.key {
            history.endpoints.removeValue(forKey: oldest)
        }
        history.endpoints[key] = EndpointHistory()
    }

    @discardableResult
    private func prune(at timestamp: Date) -> Bool {
        let cutoff = timestamp.addingTimeInterval(-Self.retention)
        var changed = false
        for key in Array(history.endpoints.keys) {
            guard let endpoint = history.endpoints[key] else { continue }
            guard endpoint.battery.contains(where: { $0.date < cutoff }) ||
                    endpoint.updates.contains(where: { $0.date < cutoff }) else { continue }
            history.endpoints[key]?.battery.removeAll { $0.date < cutoff }
            history.endpoints[key]?.updates.removeAll { $0.date < cutoff }
            if let retained = history.endpoints[key], retained.battery.isEmpty && retained.updates.isEmpty {
                history.endpoints.removeValue(forKey: key)
            }
            changed = true
        }
        return changed
    }

    private func saveHistory() {
        if history.endpoints.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(history) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

struct PM5BatterySample: Codable {
    let date: Date
    let chargePercent: Int
    let currentMilliamps: Int
    let temperatureCelsius: Double
    let healthPercent: Int?
}

@MainActor
extension PM5ViewModel {
    var deviceFirmware: PM5DeviceFirmware {
        PM5DeviceFirmware(versionText: version ?? "", bwmVersion: firmwareUpdate.runningVersion)
    }
}
