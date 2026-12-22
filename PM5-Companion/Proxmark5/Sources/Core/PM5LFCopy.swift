import Foundation

/// Writing a 125 kHz fob's ID to a T5577, the rewritable blank sold for fob copies.
public enum PM5LFCopy {
    public static let hid: UInt16 = 0x0210
    public static let em410x: UInt16 = 0x0211

    /// False for formats the firmware can't write, and for fobs that hold more than the ID it decoded.
    public static func supports(_ fob: PM5LFTag) -> Bool { (try? request(for: fob)) != nil }

    static func request(for fob: PM5LFTag) throws -> (command: UInt16, payload: Data) {
        let digits = fob.id.count
        guard digits > 0, fob.id.allSatisfy(\.isHexDigit) else { throw PM5FeatureError.invalidHex }
        /// The 32-bit word this many words from the right.
        func word(_ index: Int) -> UInt32 {
            let end = digits - index * 8
            guard end > 0 else { return 0 }
            return UInt32(fob.id.dropFirst(max(0, end - 8)).prefix(min(8, end)), radix: 16) ?? 0
        }
        switch fob.format {
        case .em410x:
            guard digits == 10, fob.detail == nil else { throw unsupported }
            // Q5 and EM4x05 off, clock 64, then the ID's top byte and low word.
            return (em410x, Data([0, 0, 64]) + Data(PM5Wire.le32(word(1)) + PM5Wire.le32(word(0))))
        case .hid:
            // The long format holds 84 bits plus its preamble. The firmware drops anything above them.
            guard digits <= 24, word(2) <= 0x0FFF_FFFF, word(0) != 0 else { throw unsupported }
            let isLong = word(2) != 0 || word(1) > 0xFFF
            return (hid, Data(PM5Wire.le32(word(2)) + PM5Wire.le32(word(1)) + PM5Wire.le32(word(0))) + Data([isLong ? 1 : 0, 0, 0]))
        case .awid, .ioProx:
            throw unsupported
        }
    }

    private static var unsupported: PM5FeatureError {
        .invalidResponse("This fob can’t be copied. Only EM410x and HID Prox IDs can be written to a blank.")
    }
}

extension PM5TagIO {
    /// Writes the fob's ID to the T5577 on the PM5 and checks it. `read` watches for a fob of one format
    /// for a few seconds. The firmware reports success without looking, so only that second read counts.
    public func copy(_ fob: PM5LFTag, read: (PM5LFFormat) async throws -> PM5LFTag?,
                     onWrite: () -> Void = {}) async throws {
        let (command, payload) = try PM5LFCopy.request(for: fob)
        progress("Checking that the original is gone")
        // An original left in place would pass the check afterwards without anything having been copied.
        if try await read(fob.format)?.id == fob.id {
            throw PM5FeatureError.invalidResponse("The PM5 still reads this ID, so nothing was written. "
                + "Take the original away and put the blank there. If this is the blank, it’s already a copy.")
        }
        try Task.checkCancellation()
        onWrite()
        progress("Writing the blank")
        try await request(command, payload, "Write \(fob.format.name) ID", 12).requireSuccess("Writing the blank")
        progress("Reading the blank")
        guard let copy = try await read(fob.format) else {
            throw PM5FeatureError.invalidResponse("The blank doesn’t answer with this ID. Check that it’s a T5577 without a password, then try again.")
        }
        guard copy.id == fob.id, copy.detail == fob.detail else {
            throw PM5FeatureError.invalidResponse("The blank answers with a different ID, so the copy failed.")
        }
    }
}
