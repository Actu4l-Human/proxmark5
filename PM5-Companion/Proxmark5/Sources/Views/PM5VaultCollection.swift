import SwiftUI

enum PM5VaultCollection {
    static func names(tags: [SavedTag], dumps: [SavedDump]) -> [String] {
        var names = Set<String>()
        for tag in tags {
            if let name = tag.collection, !name.isEmpty { names.insert(name) }
        }
        for dump in dumps {
            if let name = dump.collection, !name.isEmpty { names.insert(name) }
        }
        return names.sorted { lhs, rhs in
            let order = lhs.localizedStandardCompare(rhs)
            return order == .orderedAscending || (order == .orderedSame && lhs < rhs)
        }
    }

    static func date(_ timestamp: Date) -> String { timestamp.formatted(date: .abbreviated, time: .omitted) }

    enum Filter: Hashable {
        case all, unfiled, named(String)

        func tags(in records: [SavedTag], matching query: String) -> [SavedTag] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if self == .all, term.isEmpty { return records }
            return records.filter { tag in
                guard includes(tag.collection) else { return false }
                return term.isEmpty || PM5VaultView.vaultMatches(query: term, fields: [
                    tag.label, tag.uid, tag.scanFamily?.rawValue ?? "", tag.collection ?? "", tag.notes ?? ""
                ]) || PM5VaultCollection.date(tag.timestamp).localizedCaseInsensitiveContains(term)
            }
        }

        func dumps(in records: [SavedDump], matching query: String) -> [SavedDump] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if self == .all, term.isEmpty { return records }
            return records.filter { dump in
                guard includes(dump.collection) else { return false }
                return term.isEmpty || PM5VaultView.vaultMatches(query: term, fields: [
                    dump.name, dump.family, dump.uid, dump.collection ?? "", dump.notes, "\(dump.bytes.count) bytes"
                ]) || PM5VaultCollection.date(dump.createdAt).localizedCaseInsensitiveContains(term)
            }
        }

        private func includes(_ collection: String?) -> Bool {
            switch self {
            case .all: return true
            case .unfiled: return collection == nil || collection == ""
            case .named(let name): return collection == name
            }
        }
    }
}

struct PM5VaultCollectionPicker: View {
    @Binding var filter: PM5VaultCollection.Filter
    let names: [String]

    var body: some View {
        Picker("Collection", selection: $filter) {
            Text("All collections").tag(PM5VaultCollection.Filter.all)
            Text("Unfiled").tag(PM5VaultCollection.Filter.unfiled)
            if case .named(let name) = filter, !names.contains(name) {
                Text(name).tag(filter)
            }
            ForEach(names, id: \.self) { name in
                Text(name).tag(PM5VaultCollection.Filter.named(name))
            }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("vault.collection.filter")
    }
}
