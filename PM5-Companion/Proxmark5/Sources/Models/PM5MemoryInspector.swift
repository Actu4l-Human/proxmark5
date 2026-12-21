import Foundation

/// A raw, positional comparison. Offsets are relative to the snapshot, not to a physical tag address.
enum PM5MemoryInspector {
    static let bytesPerPage = 256
    static let bytesPerRow = 8

    struct Difference: Equatable, Identifiable {
        let offset: Int
        let before: UInt8?
        let after: UInt8?
        var id: Int { offset }
    }

    struct Row: Identifiable {
        let offset: Int
        let current: Data
        let baseline: Data?
        let differences: [Difference]
        var id: Int { offset }
    }

    struct Summary {
        let changed: Int
        let added: Int
        let removed: Int
        let changedPages: [Int]
    }

    struct Region: Identifiable {
        let name: String
        let range: Range<Int>
        var id: Int { range.lowerBound }
    }

    static func pageCount(byteCount: Int) -> Int {
        guard byteCount > 0 else { return 0 }
        return (byteCount - 1) / bytesPerPage + 1
    }

    static func rows(page: Int, current: Data, baseline: Data? = nil) -> [Row] {
        let length = max(current.count, baseline?.count ?? 0)
        guard page >= 0, page < pageCount(byteCount: length) else { return [] }
        let start = page * bytesPerPage
        let end = start + min(length - start, bytesPerPage)
        func bytes(_ data: Data, at offset: Int) -> Data {
            guard offset < data.count else { return Data() }
            let index = data.startIndex + offset
            return data[index..<index + min(bytesPerRow, data.count - offset)]
        }
        return stride(from: start, to: end, by: bytesPerRow).map { offset in
            let after = bytes(current, at: offset)
            let before = baseline.map { bytes($0, at: offset) }
            let differences = before.map { before in
                (0..<max(before.count, after.count)).compactMap { index -> Difference? in
                    let old = index < before.count ? before[before.startIndex + index] : nil
                    let new = index < after.count ? after[after.startIndex + index] : nil
                    return old == new ? nil : Difference(offset: offset + index, before: old, after: new)
                }
            } ?? []
            return Row(offset: offset, current: after, baseline: before, differences: differences)
        }
    }

    static func summary(current: Data, baseline: Data) -> Summary {
        let shared = min(current.count, baseline.count)
        var changed = 0
        var changedPages: [Int] = []
        current.withUnsafeBytes { (after: UnsafeRawBufferPointer) in
            baseline.withUnsafeBytes { (before: UnsafeRawBufferPointer) in
                for offset in 0..<shared where before[offset] != after[offset] {
                    changed += 1
                    let page = offset / bytesPerPage
                    if changedPages.last != page { changedPages.append(page) }
                }
            }
        }
        if current.count != baseline.count {
            let first = max(shared / bytesPerPage, (changedPages.last ?? -1) + 1)
            changedPages.append(contentsOf: first..<pageCount(byteCount: max(current.count, baseline.count)))
        }
        return Summary(changed: changed, added: current.count - shared, removed: baseline.count - shared,
                       changedPages: changedPages)
    }

    static func hexOffset(_ offset: Int) -> String { String(format: "0x%06llX", Int64(offset)) }
    static func hexByte(_ value: UInt8?) -> String { value.map { String(format: "%02X", Int($0)) } ?? "—" }
    static func hex(_ bytes: Data) -> String { bytes.map { hexByte($0) }.joined(separator: " ") }
    static func ascii(_ bytes: Data) -> String {
        String(bytes: bytes.map { (0x20...0x7E).contains($0) ? $0 : 0x2E }, encoding: .ascii) ?? ""
    }

    static func offset(from input: String, byteCount: Int) -> Int? {
        let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = term.lowercased().hasPrefix("0x") ? term.dropFirst(2) : term[...]
        guard digits.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }), let value = Int(digits, radix: 16), value < byteCount else { return nil }
        return value
    }

    static func type2Regions(family: String, bytes: Data) -> [Region] {
        // A page backup is not a complete snapshot. A family label alone (e.g. in an
        // imported archive) is also not evidence of a supported Capability Container.
        guard family == "NFC Type 2", let geometry = try? PM5Type2Memory(first16: bytes.prefix(16)),
              bytes.count == 16 + geometry.userBytes else { return [] }
        return [
            Region(name: "UID / manufacturer area", range: 0..<9),
            Region(name: "Internal byte", range: 9..<10),
            Region(name: "Static lock bytes", range: 10..<12),
            Region(name: "Capability Container", range: 12..<16),
            Region(name: "Advertised data area", range: 16..<bytes.count)
        ]
    }
}
