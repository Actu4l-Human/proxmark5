import Foundation

extension PM5ViewModel {
    enum ScanMatch {
        case typeA(ISO14443ATag), typeV(PM5TypeVTag), other(PM5OtherCard)
    }

    func probeScanProtocols(_ capabilities: PM5Capabilities) async throws -> ScanMatch? {
        let reader = tagIO
        guard !identifyStopRequested else { return nil }
        if capabilities.supports(PM5TypeA.reader), let tag = try await reader.probeA() { return .typeA(tag) }
        guard !identifyStopRequested else { return nil }
        if capabilities.supports(PM5Command.hf15Command), let tag = try await reader.probeV() { return .typeV(tag) }
        for family in PM5OtherCard.Family.allCases where capabilities.supports(family.command) {
            guard !identifyStopRequested else { return nil }
            if let card = try await reader.probe(family) { return .other(card) }
        }
        return nil
    }

    func scanTagDetails(for match: ScanMatch) async -> PM5TagDetails? {
        let reader = PM5TagIO(request: { command, payload, label, timeout in
            guard !self.isIdentifying || !self.identifyStopRequested else { throw CancellationError() }
            return try await self.request(command, payload: payload, label: label, timeout: timeout)
        }, progress: { _ in })
        do {
            switch match {
            case .typeA(let tag): return try await reader.details(of: tag)
            case .typeV(let tag): return try await reader.details(of: tag)
            case .other: return nil
            }
        } catch is CancellationError {
            return nil
        } catch {
            log("Tag details weren’t available.")
            return nil
        }
    }
}
