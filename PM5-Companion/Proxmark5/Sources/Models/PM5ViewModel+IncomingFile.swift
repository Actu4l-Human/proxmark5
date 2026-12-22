import Foundation

extension PM5ViewModel {
    func receiveIncomingFile(_ url: URL, in incoming: PM5IncomingFiles,
                             inbox: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
                                .first?.appendingPathComponent("Inbox", isDirectory: true)) {
        incoming.receive(url, inbox: inbox, updating: isIncomingFileBlockedByUpdate)
    }

    func offeredIncomingFile(in incoming: PM5IncomingFiles, active: Bool) -> PM5IncomingFile? {
        guard canShowIncomingFile(active: active), !isBusy, !isVaultBusy,
              !isIncomingFileBlockedByUpdate else { return nil }
        return incoming.pending
    }

    func incomingFileFailure(in incoming: PM5IncomingFiles, active: Bool) -> PM5IncomingFile.Failure? {
        canShowIncomingFile(active: active) ? incoming.failure : nil
    }

    func takeIncomingFileFailure(in incoming: PM5IncomingFiles, active: Bool) -> PM5IncomingFile.Failure? {
        guard canShowIncomingFile(active: active) else { return nil }
        return incoming.takeFailure()
    }

    func confirmIncomingFile(_ file: PM5IncomingFile, in incoming: PM5IncomingFiles,
                             active: Bool) async -> PM5IncomingFile.Kind? {
        guard canShowIncomingFile(active: active) else { return nil }
        if isIncomingFileBlockedByUpdate {
            incoming.refuse(file)
            return nil
        }
        guard !isBusy, !isVaultBusy, incoming.take(file) else { return nil }
        defer { incoming.finish(file) }
        switch file.kind {
        case .operatingSystem: importOSImage(from: file.url)
        case .module: importFirmware(from: file.url)
        case .binary, .json: importDump(from: file.url)
        }
        await waitForVaultOperations()
        return file.kind
    }

    private func canShowIncomingFile(active: Bool) -> Bool {
        active && !appLock.isLocked && !isLifecycleTransitioning
    }

    private var isIncomingFileBlockedByUpdate: Bool {
        // BWM update owns the device before its recovery journal write completes.
        osFlash.isRunning || firmwareUpdate.isUpdating || (isBusy && progress == "Updating BWM firmware")
    }
}
