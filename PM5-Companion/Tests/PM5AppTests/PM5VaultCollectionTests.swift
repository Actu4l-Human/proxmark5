#if os(iOS)
import Foundation
import XCTest
@testable import Proxmark5

@MainActor
final class PM5VaultCollectionTests: XCTestCase {
    func testCollectionAndSearchApplyTogetherWithoutLosingSourceIdentity() {
        var lab = SavedTag(uid: "04AABB", label: "Type A")
        lab.collection = "Lab bench"
        lab.notes = "Before swap"
        var travel = SavedTag(uid: "048811", label: "Type A")
        travel.collection = "Travel"
        travel.notes = "Before swap"
        let loose = SavedTag(uid: "049911", label: "Before swap")
        let all = [travel, loose, lab]
        let matchingTags = PM5VaultCollection.Filter.named("Lab bench").tags(in: all, matching: "before SWAP")
        XCTAssertEqual(matchingTags.map(\.id), [lab.id])
        XCTAssertEqual(PM5VaultCollection.Filter.unfiled.tags(in: all, matching: "before swap").map(\.id), [loose.id])
        XCTAssertEqual(PM5VaultCollection.Filter.all.tags(in: all, matching: "lab bench").map(\.id), [lab.id])
    }

    func testDumpSearchIncludesVisibleNotesAndCollection() {
        var dump = SavedDump(name: "Read 1", family: "NFC Type 2", uid: "04AABB", bytes: Data([1]),
                             notes: "After repair")
        dump.collection = "Work"
        XCTAssertEqual(PM5VaultCollection.Filter.all.dumps(in: [dump], matching: "repair").map(\.id), [dump.id])
        let matchingDumps = PM5VaultCollection.Filter.named("Work").dumps(in: [dump], matching: "04:AA")
        XCTAssertEqual(matchingDumps.map(\.id), [dump.id])
        XCTAssertTrue(PM5VaultCollection.Filter.unfiled.dumps(in: [dump], matching: "repair").isEmpty)
    }
}
#endif
