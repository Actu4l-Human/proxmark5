import Foundation

/// A Wi-Fi BWM connection is plain TCP. Restrict it to literal private/local
/// IPv4 addresses so an accidentally pasted public host cannot receive PM5
/// command frames. Host names, WAN IPs and loopback addresses are rejected.
public struct PM5NetworkTarget: Equatable {
    public let address: String
    public let port: UInt16

    public init(address: String, port: String = "18888") throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = address.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4,
              fields.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              fields.allSatisfy({ $0 == "0" || $0.first != "0" }),
              let a = UInt8(fields[0]), let b = UInt8(fields[1]),
              let c = UInt8(fields[2]), let d = UInt8(fields[3]) else {
            throw PM5FeatureError.invalidResponse("Enter a literal private IPv4 address for your BWM (for example 192.168.1.50).")
        }
        let isPrivate = a == 10 || (a == 172 && (16...31).contains(Int(b))) ||
            (a == 192 && b == 168) || (a == 169 && b == 254)
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPrivate, !(a == 169 && b == 254 && c == 0 && d == 0),
              trimmedPort.range(of: "^[0-9]{1,5}$", options: .regularExpression) != nil,
              let p = UInt16(trimmedPort), p > 0 else {
            throw PM5FeatureError.invalidResponse("PM5 Wi-Fi requires a private/local address and a valid TCP port (1–65535).")
        }
        self.address = "\(a).\(b).\(c).\(d)"
        self.port = p
    }
}
