import AppKit
import Foundation
import Observation
import PM5DesktopCore
import PM5Wire

@MainActor @Observable final class LibraryWorkbench {
    private(set) var records: [TagLibrary.Record] = []
    private(set) var backups: [TagLibrary.Record] = []
    private(set) var libraryError: String?
    private(set) var backupError: String?
    private(set) var isLoading = false
    private(set) var message: String?
    private(set) var problem: String?
    @ObservationIgnored private let worker: Worker
    @ObservationIgnored private let demo: Bool
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var isShuttingDown = false

    init(root: URL, backupFolder: URL, demo: Bool) {
        self.demo = demo
        worker = Worker(library: TagLibrary(folder: root.appendingPathComponent("Library", isDirectory: true),
                                            backupFolder: backupFolder), demoRoot: demo ? root : nil)
    }

    var needsShutdown: Bool { demo || isLoading }

    func refresh() {
        if isLoading { refreshPending = true } else { run { _ in nil } }
    }

    func save(_ memory: MemoryFile) {
        run(failure: "Couldn’t save this read.") { Self.summary(try $0.save(memory)) }
    }

    func save(_ identity: TagLibrary.Identity) {
        run(failure: "Couldn’t save this tag.") { Self.summary(try $0.save(identity)) }
    }

    func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        run(failure: "Couldn’t import files.") { library in
            let result = try library.importFiles(urls)
            return Message(text: "\(result.added.formatted()) added, \(result.duplicates.formatted()) already in the library.",
                           problem: result.failed == 0 ? nil : "Couldn’t import \(result.failed.formatted()) of the selected files.")
        }
    }

    func edit(_ entry: TagLibrary.Entry, name: String, notes: String, collection: String) {
        run(failure: "Couldn’t save changes.") { library in
            _ = try library.edit(entry.id, name: name, notes: notes, collection: collection)
            return Message(text: "Changes saved.")
        }
    }

    func keep(_ backup: TagLibrary.Record) {
        run(failure: "Couldn’t keep this backup.") { Self.summary(try $0.keep(backup)) }
    }

    func trash(_ record: TagLibrary.Record) {
        run(failure: "Couldn’t move this item to the Trash.") { library in
            try library.trash(record)
            return Message(text: "Moved to the Trash.")
        }
    }

    func shutDown() async {
        isShuttingDown = true
        await task?.value
        await worker.shutDown()
    }

    private struct Message: Sendable {
        var text: String? = nil
        var problem: String? = nil
    }

    private nonisolated static func summary(_ result: TagLibrary.SaveResult) -> Message {
        switch result {
        case .added: return Message(text: "Saved to the library.")
        case .duplicate: return Message(text: "This item is already in the library.")
        }
    }

    private func run(failure: String? = nil, _ action: @escaping @Sendable (TagLibrary) throws -> Message?) {
        guard !isShuttingDown else { return }
        guard !isLoading else {
            // A refresh can simply follow the one running. An action the user chose must not vanish unsaid.
            if failure != nil { problem = "The library is busy. Try again in a moment." }
            return
        }
        isLoading = true
        if failure != nil {
            message = nil
            problem = nil
        }
        task = Task {
            let snapshot = await worker.perform(action)
            apply(snapshot.records, to: &records, error: &libraryError)
            apply(snapshot.backups, to: &backups, error: &backupError)
            switch snapshot.message {
            case .success(let result):
                if let result {
                    message = result.text
                    problem = result.problem
                }
            case .failure: problem = failure ?? "Couldn’t open the library."
            }
            isLoading = false
            task = nil
            if refreshPending {
                refreshPending = false
                refresh()
            }
        }
    }

    private func apply(_ result: Result<[TagLibrary.Record], Error>, to items: inout [TagLibrary.Record], error: inout String?) {
        switch result {
        case .success(let updated): items = updated; error = nil
        case .failure(let failure): error = failure is TagLibrary.Failure ? failure.localizedDescription : "The folder couldn’t be read."
        }
    }

    private struct Snapshot: Sendable {
        let records: Result<[TagLibrary.Record], Error>
        let backups: Result<[TagLibrary.Record], Error>
        let message: Result<Message?, Error>
    }

    private actor Worker {
        private let library: TagLibrary
        private let demoRoot: URL?
        private var seeded = false

        init(library: TagLibrary, demoRoot: URL?) {
            self.library = library
            self.demoRoot = demoRoot
        }

        func perform(_ action: @Sendable (TagLibrary) throws -> Message?) -> Snapshot {
            let message = Result {
                if let demoRoot, !seeded {
                    try seed(demoRoot)
                    seeded = true
                }
                return try action(library)
            }
            return Snapshot(records: Result { try library.list() }, backups: Result { try library.backups() }, message: message)
        }

        private func seed(_ root: URL) throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            for fixture in ["memory-a", "memory-b"] {
                let memory = try DesktopFixtures.memory(fixture)
                _ = try library.save(memory)
            }
            _ = try library.save(.init(uid: "02004E2C8A6", family: "HID Prox LF", lfFormat: .hid,
                                       detail: "26 bit · FC 113 · Card 25939"))
            let backups = root.appendingPathComponent("Backups", isDirectory: true)
            _ = try DesktopFixtures.memory("memory-a").save(in: backups)
        }

        func shutDown() {
            if let demoRoot { try? FileManager.default.removeItem(at: demoRoot) }
        }
    }
}

extension DesktopModel {
    func saveTagToLibrary(_ tag: PM5USBSession.Tag) {
        switch tag {
        case .lf(let fob):
            library.save(.init(uid: fob.id, family: fob.format.label, lfFormat: fob.format, detail: fob.detail))
        case .typeA(let found):
            library.save(.init(uid: found.uid, family: tag.kind, detail: "ATQA \(found.atqa) · SAK \(found.sak)"))
        case .typeV(let found):
            library.save(.init(uid: found.uid, family: tag.kind))
        case .other(let card):
            library.save(.init(uid: card.id, family: card.family.name, detail: card.family.note))
        }
    }

    func compareLibraryMemory(_ memory: MemoryFile, in slot: MemorySlot) {
        setMemory(memory, slot: slot)
        page = .memory
    }

    /// Starts putting a saved copy back on a tag: the Tags page asks for the tag, then confirms it.
    func restoreFromLibrary(_ memory: MemoryFile) {
        guard PM5Type2Saved(family: memory.family, bytes: memory.bytes, notes: memory.notes) != nil else { return }
        restoreRequest = memory
        page = .tags
    }

    func cancelRestore() { restoreRequest = nil }
}
