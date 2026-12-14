import Foundation
import Testing
@testable import CinemacLogic

@Suite struct DisplayNameOverrideTests {
    let vendor: UInt32 = 0x5E3
    let product: UInt32 = 0x2701
    let scale: [Data] = [Data([0, 0, 0x0E, 0x60, 0, 0, 0x08, 0x10, 0, 0, 0, 9, 0, 0x20, 0, 0])]

    /// A file another app wrote: HiDPI sizes, an icon and a BetterDisplay key.
    var populated: [String: Any] {
        ["DisplayVendorID": 1507, "DisplayProductID": 9985, "scale-resolutions": scale,
         "display-resolution-preview-icon": "/Library/Displays/icon.icns", "BDOverride": true]
    }

    func written(_ change: DisplayNameOverride.FileChange) throws -> [String: Any] {
        guard case .write(let data) = change else { Issue.record("expected a write, got \(change)"); return [:] }
        return try DisplayNameOverride.parse(data)
    }

    // MARK: Path

    @Test func pathIsLowercaseHexWithoutPadding() {
        #expect(DisplayNameOverride.path(vendor: vendor, product: product)
            == "/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-5e3/DisplayProductID-2701")
        #expect(DisplayNameOverride.path(vendor: 0x10AC, product: 0x00AB).hasSuffix("DisplayVendorID-10ac/DisplayProductID-ab"))
    }

    // MARK: Merge

    @Test func setKeepsEveryOtherKey() throws {
        let plist = try written(DisplayNameOverride.change(to: "Внешний 27B1", existing: populated, vendor: vendor, product: product))
        #expect(plist["DisplayProductName"] as? String == "Внешний 27B1")
        #expect(plist["scale-resolutions"] as? [Data] == scale)
        #expect(plist["display-resolution-preview-icon"] as? String == "/Library/Displays/icon.icns")
        #expect(plist["BDOverride"] as? Bool == true)
        #expect(plist["DisplayVendorID"] as? Int == 1507)
    }

    @Test func setReplacesAnOldName() throws {
        var existing = populated
        existing["DisplayProductName"] = "Old"
        let plist = try written(DisplayNameOverride.change(to: "New", existing: existing, vendor: vendor, product: product))
        #expect(plist["DisplayProductName"] as? String == "New")
        #expect(plist.count == existing.count)
    }

    @Test func setWithoutFileCreatesIdentityKeys() throws {
        let plist = try written(DisplayNameOverride.change(to: "Desk", existing: nil, vendor: vendor, product: product))
        #expect(plist["DisplayVendorID"] as? Int == 0x5E3)
        #expect(plist["DisplayProductID"] as? Int == 0x2701)
        #expect(Set(plist.keys) == ["DisplayVendorID", "DisplayProductID", "DisplayProductName"])
    }

    @Test func sameNameChangesNothing() throws {
        var existing = populated
        existing["DisplayProductName"] = "Desk"
        #expect(try DisplayNameOverride.change(to: "Desk", existing: existing, vendor: vendor, product: product) == .none)
    }

    // MARK: Reset

    @Test func resetRemovesOnlyTheName() throws {
        var existing = populated
        existing["DisplayProductName"] = "Desk"
        let plist = try written(DisplayNameOverride.change(to: nil, existing: existing, vendor: vendor, product: product))
        #expect(plist["DisplayProductName"] == nil)
        #expect(Set(plist.keys) == Set(populated.keys))
    }

    @Test func resetDeletesAFileLeftWithIdentityOnly() throws {
        let existing: [String: Any] = ["DisplayVendorID": 1507, "DisplayProductID": 9985, "DisplayProductName": "Desk"]
        #expect(try DisplayNameOverride.change(to: nil, existing: existing, vendor: vendor, product: product) == .delete)
        #expect(try DisplayNameOverride.change(to: nil, existing: ["DisplayProductName": "Desk"],
                                               vendor: vendor, product: product) == .delete)
    }

    @Test func resetWithoutNameOrFileChangesNothing() throws {
        #expect(try DisplayNameOverride.change(to: nil, existing: nil, vendor: vendor, product: product) == .none)
        #expect(try DisplayNameOverride.change(to: nil, existing: populated, vendor: vendor, product: product) == .none)
    }

    // MARK: Validation

    @Test func trimsAndAllowsUnicode() {
        #expect(DisplayNameOverride.validate("  Внешний 27B1 🖥️ ") == .success("Внешний 27B1 🖥️"))
    }

    @Test func emptyMeansReset() {
        #expect(DisplayNameOverride.validate("") == .success(nil))
        #expect(DisplayNameOverride.validate(" \n\t ") == .success(nil))
    }

    @Test func lengthLimitCountsCharacters() {
        #expect(DisplayNameOverride.validate(String(repeating: "Я", count: 64)) == .success(String(repeating: "Я", count: 64)))
        #expect(DisplayNameOverride.validate(String(repeating: "Я", count: 65)) == .failure(.tooLong(65)))
    }

    @Test func rejectsControlCharacters() {
        for bad in ["a\tb", "a\nb", "a\u{0}b", "a\u{1B}b", "a\u{85}b", "a\u{2028}b"] {
            #expect(DisplayNameOverride.validate(bad) == .failure(.controlCharacters), "\(bad.debugDescription)")
        }
    }
}
