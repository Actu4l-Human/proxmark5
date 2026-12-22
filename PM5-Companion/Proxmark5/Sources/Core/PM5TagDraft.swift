import Foundation

/// What someone typed for a new tag, checked and turned into one record. Both apps use the same fields and rules.
public struct PM5TagDraft: Equatable, Sendable {
    public enum Form: String, CaseIterable, Identifiable, Sendable {
        case link = "Link", text = "Text", phone = "Phone", email = "Email", map = "Map", wifi = "Wi-Fi"
        public var id: Self { self }
    }

    public enum State: Equatable, Sendable { case empty, problem(String), ready(PM5NDEFContent) }

    public var form = Form.link
    public var link = ""
    public var text = ""
    public var phone = ""
    public var address = ""
    public var subject = ""
    public var message = ""
    public var place = ""
    public var network = ""
    public var password = ""

    public init() {}

    public var content: PM5NDEFContent? { if case .ready(let content) = state { return content } else { return nil } }
    public var problem: String? { if case .problem(let text) = state { return text } else { return nil } }

    /// What phones do with this kind of tag, where that isn't obvious.
    public var note: String? {
        guard form == .wifi else { return nil }
        return "Android phones offer to join the network. iPhones ignore Wi-Fi tags. Anyone who reads the tag can see the password."
    }

    public var state: State {
        let content: PM5NDEFContent
        switch form {
        case .link:
            let value = Self.trimmed(link)
            guard !value.isEmpty else { return .empty }
            // "example.com:8080" parses as a URL whose scheme is a host name.
            guard let url = URL(string: value), let scheme = url.scheme, !scheme.contains(".") else {
                return .problem("Start the link with https:// or another scheme so phones can open it.")
            }
            content = .uri(url.absoluteString)
        case .text:
            guard !Self.trimmed(text).isEmpty else { return .empty }
            content = .text(text)
        case .phone:
            let value = phone.filter { !$0.isWhitespace && !"-().".contains($0) }
            guard !value.isEmpty else { return .empty }
            let digits = value.hasPrefix("+") ? value.dropFirst() : value[...]
            guard (3...20).contains(digits.count), digits.allSatisfy({ ("0"..."9").contains($0) }) else {
                return .problem("Use digits only, starting with + and the country code if people abroad may call.")
            }
            content = .uri("tel:" + value)
        case .email:
            let value = Self.trimmed(address)
            guard !value.isEmpty else { return .empty }
            guard let link = Self.mailLink(to: value, subject: subject, message: message) else {
                return .problem("Enter one email address, such as name@example.com.")
            }
            content = .uri(link)
        case .map:
            let value = Self.trimmed(place)
            guard !value.isEmpty else { return .empty }
            guard let link = Self.mapLink(to: value) else { return .problem("Enter an address, a place or coordinates.") }
            content = .uri(link)
        case .wifi:
            guard !network.isEmpty else { return .empty }
            guard network.utf8.count <= 32 else { return .problem("A network name has at most 32 characters.") }
            guard password.isEmpty || Self.isWiFiKey(password) else {
                return .problem("A Wi-Fi password has 8 to 63 characters. Leave it empty for an open network.")
            }
            content = .wifi(PM5WiFiNetwork(name: network, password: password.isEmpty ? nil : password))
        }
        guard PM5NTAGModel.smallest(for: content) != nil else {
            return .problem("This is too long, even for the largest supported tag (NTAG216).")
        }
        return .ready(content)
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private static func mailLink(to address: String, subject: String, message: String) -> String? {
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !address.contains(where: { $0.isWhitespace || ",;?&".contains($0) }),
              parts[1].split(separator: ".", omittingEmptySubsequences: false).filter({ !$0.isEmpty }).count >= 2,
              !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else { return nil }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = address
        // RFC 6068 wants CRLF line breaks.
        let fields = [("subject", subject), ("body", message.replacingOccurrences(of: "\n", with: "\r\n"))].filter { !$0.1.isEmpty }
        if !fields.isEmpty { components.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) } }
        return components.string
    }

    /// An Apple Maps link: iPhones open it in Maps, other phones in the browser.
    private static func mapLink(to place: String) -> String? {
        guard var components = URLComponents(string: "https://maps.apple.com/") else { return nil }
        let numbers = place.split(separator: ",").map { Double(trimmed(String($0))) }
        if numbers.count == 2, let latitude = numbers[0], let longitude = numbers[1],
           abs(latitude) <= 90, abs(longitude) <= 180 {
            let position = "\(latitude),\(longitude)"
            components.queryItems = [URLQueryItem(name: "ll", value: position), URLQueryItem(name: "q", value: position)]
        } else {
            components.queryItems = [URLQueryItem(name: "q", value: place)]
        }
        // A plain + means a space to the web server.
        let query = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components.percentEncodedQuery = query
        return components.string
    }

    private static func isWiFiKey(_ key: String) -> Bool {
        if key.utf8.count == 64 { return key.allSatisfy(\.isHexDigit) }
        return (8...63).contains(key.utf8.count) && key.utf8.allSatisfy { (0x20...0x7E).contains($0) }
    }
}

extension PM5NTAGModel {
    public var name: String {
        switch self {
        case .ntag213: return "NTAG213"
        case .ntag215: return "NTAG215"
        case .ntag216: return "NTAG216"
        }
    }

    /// The smallest new tag with room for this record. Nil when it fits none of them.
    public static func smallest(for content: PM5NDEFContent) -> Self? {
        guard let message = try? PM5NDEF.encodeMessage(content) else { return nil }
        return allCases.first {
            // NTAG213 leaves the factory with a lock control block in front of its empty message.
            let factory = $0 == .ntag213 ? Data([1, 3, 0xA0, 0x0C, 0x34, 3, 0, 0xFE]) : Data([3, 0, 0xFE])
            return (try? PM5NDEF.encodeType2(message: message, existingUserMemory: factory, capacity: Int($0.capacityByte) * 8)) != nil
        }
    }
}
