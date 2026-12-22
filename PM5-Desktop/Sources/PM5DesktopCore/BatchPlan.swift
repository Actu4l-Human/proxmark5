import Foundation
import PM5Wire

public struct BatchPlan: Sendable {
    public struct Row: Identifiable, Sendable {
        public let number: Int
        public var id: Int { number }
        public let name: String
        public let value: String
        public let content: PM5NDEFContent?
        public let minimumTag: PM5NTAGModel?
        public let problem: String?
    }

    public let rows: [Row]
    public let emptyCount: Int
    public let errorCount: Int
    public var readyCount: Int { rows.count - emptyCount - errorCount }
    public var canStart: Bool { readyCount > 0 && errorCount == 0 }

    private static let maximumBytes = 5_000_000
    private static let maximumRows = 5_000

    public static func open(_ url: URL) throws -> Self {
        try checkExtension(url.pathExtension)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let data: Data
        do {
            data = try BoundedFile.read(url, limit: maximumBytes)
        } catch CocoaError.fileReadTooLarge {
            throw ImportError.tooLarge
        } catch CocoaError.fileReadCorruptFile {
            throw ImportError.unreadableFile
        }
        return try parse(data, fileExtension: url.pathExtension)
    }

    public static func parse(_ data: Data, fileExtension: String) throws -> Self {
        try checkExtension(fileExtension)
        guard data.count <= maximumBytes else { throw ImportError.tooLarge }
        let records = try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let start = raw.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
            let parser = DelimitedRows(bytes: raw, start: start, preferTabs: fileExtension.lowercased() == "tsv")
            return try parser.records(limit: maximumRows + 1)
        }
        let firstNonempty = records.firstIndex { row in
            row.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        let header = firstNonempty.flatMap { Header(records[$0]) }
        guard records.count - (header == nil ? 0 : 1) <= maximumRows else { throw ImportError.tooManyRows }
        var empty = 0
        var errors = 0
        var rows: [Row] = []
        rows.reserveCapacity(min(records.count, maximumRows))
        for (index, fields) in records.enumerated() where header == nil || index != firstNonempty {
            let row = validate(fields, number: index + 1, header: header)
            if row.problem != nil { errors += 1 } else if row.content == nil { empty += 1 }
            rows.append(row)
        }
        return Self(rows: rows, emptyCount: empty, errorCount: errors)
    }

    private struct Header {
        let links: [Int]
        let texts: [Int]
        let name: Int?

        init?(_ fields: [String]) {
            let columns = fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            links = columns.indices.filter { ["link", "url", "uri"].contains(columns[$0]) }
            texts = columns.indices.filter { columns[$0] == "text" }
            name = columns.firstIndex { $0 == "name" || $0 == "label" }
            guard !links.isEmpty || !texts.isEmpty else { return nil }
        }
    }

    private static func validate(_ fields: [String], number: Int, header: Header?) -> Row {
        func field(_ index: Int?) -> String {
            guard let index, fields.indices.contains(index) else { return "" }
            return fields[index]
        }
        func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
        let name = field(header?.name)
        let value: String
        let content: PM5NDEFContent
        if let header {
            let links = header.links.map { trimmed(field($0)) }.filter { !$0.isEmpty }
            let texts = header.texts.map { field($0) }.filter { !trimmed($0).isEmpty }
            guard links.count + texts.count == 1 else {
                let problem = !links.isEmpty || !texts.isEmpty ? "Use just one link or text cell in this row."
                    : fields.allSatisfy { trimmed($0).isEmpty } ? nil : "Add a link or text to this row."
                return Row(number: number, name: name, value: (links + texts).joined(separator: " · "),
                           content: nil, minimumTag: nil, problem: problem)
            }
            if let link = links.first {
                guard URL(string: link)?.scheme != nil else {
                    return Row(number: number, name: name, value: link, content: nil, minimumTag: nil,
                               problem: "Start the link with https:// or another scheme.")
                }
                value = link
                content = .uri(link)
            } else {
                value = texts[0]
                content = .text(value)
            }
        } else {
            let first = field(0)
            let clean = trimmed(first)
            guard !clean.isEmpty else {
                return Row(number: number, name: "", value: "", content: nil, minimumTag: nil, problem: nil)
            }
            let isLink = URL(string: clean)?.scheme != nil
            value = isLink ? clean : first
            content = isLink ? .uri(value) : .text(value)
        }
        let minimum = (try? PM5NDEF.encodeMessage(content)).flatMap { message in
            PM5NTAGModel.allCases.first { model in
                let capacity = Int(model.capacityByte) * 8
                let encoded = try? PM5NDEF.encodeType2(message: message, existingUserMemory: Data(), capacity: capacity)
                return encoded != nil
            }
        }
        return Row(number: number, name: name, value: value, content: content, minimumTag: minimum,
                   problem: minimum == nil ? "This is too long for an NTAG216, the largest supported tag." : nil)
    }

    private static func checkExtension(_ value: String) throws {
        switch value.lowercased() {
        case "csv", "tsv": return
        case "numbers", "xlsx": throw ImportError.needsExport
        default: throw ImportError.unsupportedFile
        }
    }

    private enum ImportError: LocalizedError {
        case needsExport, unsupportedFile, tooLarge, tooManyRows, unreadableFile, invalidEncoding, malformedRow(Int)

        var errorDescription: String? {
            switch self {
            case .needsExport: return "Export this spreadsheet as CSV first, then open the CSV file."
            case .unsupportedFile: return "Choose a CSV or TSV file."
            case .tooLarge: return "The file is larger than 5 MB."
            case .tooManyRows: return "The file has more than 5,000 rows of data."
            case .unreadableFile: return "Choose a regular file no larger than 5 MB."
            case .invalidEncoding: return "Save this file as UTF-8, then open it again."
            case .malformedRow(let row):
                return "Check the quoting in row \(row). Put two quotes inside a quoted cell to keep one quote."
            }
        }
    }

    private struct DelimitedRows {
        let bytes: UnsafeRawBufferPointer
        let start: Int
        let separator: UInt8

        init(bytes: UnsafeRawBufferPointer, start: Int, preferTabs: Bool) {
            self.bytes = bytes
            self.start = start
            let candidates: [UInt8] = [44, 59, 9]
            if preferTabs {
                separator = 9
                return
            }
            var counts = [0, 0, 0]
            var quoted = false
            var hasContent = false
            for byte in bytes[start...] {
                if byte == 34 {
                    quoted.toggle()
                    hasContent = true
                } else if !quoted {
                    if let index = candidates.firstIndex(of: byte) {
                        counts[index] += 1
                    } else if byte == 10 || byte == 13 {
                        if hasContent || counts.contains(where: { $0 > 0 }) { break }
                    } else if byte != 32 { hasContent = true }
                }
            }
            let maximum = counts.max() ?? 0
            separator = candidates[counts.firstIndex(of: maximum) ?? 0]
        }

        func records(limit: Int) throws -> [[String]] {
            var rows: [[String]] = []
            var fields: [String] = []
            var cursor = start
            while cursor < bytes.count {
                fields.append(try readField(&cursor, row: rows.count + 1))
                if cursor < bytes.count, bytes[cursor] == separator {
                    cursor += 1
                    if cursor < bytes.count { continue }
                    fields.append("")
                } else if cursor < bytes.count {
                    if bytes[cursor] == 13, cursor + 1 < bytes.count, bytes[cursor + 1] == 10 { cursor += 1 }
                    cursor += 1
                }
                guard rows.count < limit else { throw ImportError.tooManyRows }
                rows.append(fields)
                fields = []
            }
            return rows
        }

        private func readField(_ cursor: inout Int, row: Int) throws -> String {
            let quoted = bytes[cursor] == 34
            if quoted { cursor += 1 }
            let begin = cursor
            var escaped = false
            if quoted {
                escaped = try readQuotedField(&cursor, row: row)
            } else {
                while cursor < bytes.count, !isBoundary(bytes[cursor]) {
                    guard bytes[cursor] != 34 else { throw ImportError.malformedRow(row) }
                    cursor += 1
                }
            }
            guard let value = String(bytes: bytes[begin..<cursor], encoding: .utf8) else {
                throw ImportError.invalidEncoding
            }
            if quoted {
                cursor += 1
                guard cursor == bytes.count || isBoundary(bytes[cursor]) else { throw ImportError.malformedRow(row) }
            }
            return escaped ? value.replacingOccurrences(of: "\"\"", with: "\"") : value
        }

        private func readQuotedField(_ cursor: inout Int, row: Int) throws -> Bool {
            var escaped = false
            while cursor < bytes.count {
                if bytes[cursor] == 34 {
                    guard cursor + 1 < bytes.count, bytes[cursor + 1] == 34 else { return escaped }
                    cursor += 1
                    escaped = true
                }
                cursor += 1
            }
            throw ImportError.malformedRow(row)
        }

        private func isBoundary(_ byte: UInt8) -> Bool { byte == separator || byte == 13 || byte == 10 }
    }
}
