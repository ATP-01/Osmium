// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest
@testable import Osmium

final class ThemeRepositoryTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumThemeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try super.tearDownWithError()
    }

    // MARK: - ThemeRoundTrip

    func testThemeRoundTrip() async throws {
        let primaryRepo = LocalThemeRepository(
            rootDirectory: tempRoot.appendingPathComponent("repo-primary", isDirectory: true)
        )

        // Seed a built-in theme (Midnight from WQ Files schema)
        let builtInMidnightData = Self.makeMidnightThemeData()
        let builtInMidnight = try await primaryRepo.registerBuiltInTheme(
            identifier: "midnight",
            data: builtInMidnightData
        )
        XCTAssertTrue(builtInMidnight.builtIn)
        XCTAssertEqual(builtInMidnight.identifier, "midnight")
        XCTAssertEqual(builtInMidnight.digest.algorithm, "sha256")
        XCTAssertEqual(builtInMidnight.digest.rawPayloadSHA256.count, 64)
        XCTAssertEqual(builtInMidnight.digest.sectionDigests.count, 3)

        // Built-in themes cannot be deleted directly
        do {
            _ = try await primaryRepo.deleteTheme(id: "midnight")
            XCTFail("Expected builtInThemeProtected error")
        } catch let error as ThemePackageError {
            XCTAssertEqual(error, .builtInThemeProtected("midnight"))
        }

        // Install a vivid custom theme with dark + light + glows + tiles + RGBA colors
        let spectrumData = Self.makeSpectrumThemeData()
        let installReceipt = try await primaryRepo.installTheme(data: spectrumData, activate: true)
        XCTAssertEqual(installReceipt.theme.identifier, "spectrum")
        XCTAssertEqual(installReceipt.theme.name, "Spectrum")
        XCTAssertEqual(installReceipt.theme.author, "WQ Files")
        XCTAssertTrue(installReceipt.theme.vividCards)
        XCTAssertEqual(installReceipt.previousActiveThemeID, ThemeSelection.defaultID)
        XCTAssertNil(installReceipt.replacedPreviousIdentifier)

        let activeID = try await primaryRepo.activeThemeID()
        XCTAssertEqual(activeID, "spectrum")

        let activeTheme = try await primaryRepo.activeTheme()
        XCTAssertEqual(activeTheme?.identifier, "spectrum")
        XCTAssertEqual(activeTheme?.appearance(dark: true).baseTop.hexString, "#080E20")
        XCTAssertEqual(activeTheme?.appearance(dark: true).glows.first?.hexString, "#2353C338")
        XCTAssertEqual(activeTheme?.tileColors(for: "BLUE")?.top.hexString, "#1594FF")

        // Verify installed theme digest against disk bytes
        let verifiedDigest = try await primaryRepo.verifyInstalledTheme(id: "spectrum")
        XCTAssertEqual(verifiedDigest, installReceipt.theme.digest)

        // Export to .wqtheme bytes and re-import via file URL into a fresh temporary repository
        let exportedBytes = try await primaryRepo.exportTheme(id: "spectrum", overrideName: nil)
        let exportFileURL = tempRoot.appendingPathComponent(ThemeNaming.exportFileName(for: "Spectrum"))
        try exportedBytes.write(to: exportFileURL, options: .atomic)

        let secondaryRepo = LocalThemeRepository(
            rootDirectory: tempRoot.appendingPathComponent("repo-secondary", isDirectory: true)
        )
        let reimportReceipt = try await secondaryRepo.installTheme(from: exportFileURL, activate: true)
        XCTAssertEqual(reimportReceipt.theme.name, installReceipt.theme.name)
        XCTAssertEqual(reimportReceipt.theme.author, installReceipt.theme.author)
        XCTAssertEqual(reimportReceipt.theme.cardStyle, installReceipt.theme.cardStyle)
        XCTAssertEqual(reimportReceipt.theme.dark, installReceipt.theme.dark)
        XCTAssertEqual(reimportReceipt.theme.light, installReceipt.theme.light)
        XCTAssertEqual(reimportReceipt.theme.tiles, installReceipt.theme.tiles)
        XCTAssertEqual(
            reimportReceipt.theme.digest.canonicalJSONSHA256,
            installReceipt.theme.digest.canonicalJSONSHA256
        )

        // Verify naming collision, reserved-ID protection, and Unicode script preservation
        XCTAssertEqual(ThemeNaming.identifier(for: "Default"), "default-theme")
        XCTAssertEqual(ThemeNaming.identifier(for: "color"), "color-theme")
        XCTAssertEqual(ThemeNaming.identifier(for: "!!!"), "theme")
        XCTAssertNotEqual(ThemeNaming.identifier(for: "夜 1"), ThemeNaming.identifier(for: "海 1"))
        XCTAssertEqual(ThemeNaming.identifier(for: "Café Noir"), "café-noir")

        let blueOne = try await primaryRepo.installTheme(data: Self.makeSimpleThemeData(name: "Blue Sky", accent: "#112233"), activate: false)
        let blueTwo = try await primaryRepo.installTheme(data: Self.makeSimpleThemeData(name: "Blue-Sky", accent: "#445566"), activate: false)
        XCTAssertEqual(blueOne.theme.identifier, "blue-sky")
        XCTAssertEqual(blueTwo.theme.identifier, "blue-sky-2")

        // Installing same display name replaces in place and captures backup for restore
        let replacementData = Self.makeSimpleThemeData(name: "Spectrum", accent: "#FF00AA")
        let replaceReceipt = try await primaryRepo.installTheme(data: replacementData, activate: true)
        XCTAssertEqual(replaceReceipt.theme.identifier, "spectrum")
        XCTAssertEqual(replaceReceipt.replacedPreviousIdentifier, "spectrum")
        XCTAssertEqual(replaceReceipt.theme.dark.accent?.hexString, "#FF00AA")

        // Restore previous installation brings back original Spectrum bytes and digest
        let restoreReceipt = try await primaryRepo.restorePreviousInstallation(receipt: replaceReceipt)
        XCTAssertEqual(restoreReceipt.activeThemeID, "spectrum")
        XCTAssertEqual(restoreReceipt.restoredTheme?.dark.accent?.hexString, "#82C8FF")
        XCTAssertEqual(restoreReceipt.restoredTheme?.digest.rawPayloadSHA256, installReceipt.theme.digest.rawPayloadSHA256)

        // Override built-in Midnight with an imported theme of same name, then delete imported -> falls back to built-in
        let customMidnightData = Self.makeSimpleThemeData(name: "Midnight", accent: "#AABBCC")
        let overrideReceipt = try await primaryRepo.installTheme(data: customMidnightData, activate: true)
        XCTAssertEqual(overrideReceipt.theme.identifier, "midnight")
        XCTAssertFalse(overrideReceipt.theme.builtIn)

        let deleteOverrideReceipt = try await primaryRepo.deleteTheme(id: "midnight")
        XCTAssertTrue(deleteOverrideReceipt.fellBackToBuiltIn)
        XCTAssertEqual(deleteOverrideReceipt.activeThemeID, "midnight")
        XCTAssertEqual(deleteOverrideReceipt.restoredTheme?.builtIn, true)
        XCTAssertEqual(deleteOverrideReceipt.restoredTheme?.dark.accent?.hexString, "#5AA9FF")

        // Deleting an active purely-imported theme restores active theme to default
        try await primaryRepo.setActiveTheme(id: "spectrum")
        let deleteSpectrumReceipt = try await primaryRepo.deleteTheme(id: "spectrum")
        XCTAssertFalse(deleteSpectrumReceipt.fellBackToBuiltIn)
        XCTAssertEqual(deleteSpectrumReceipt.activeThemeID, ThemeSelection.defaultID)
        let activeAfterDelete = try await primaryRepo.activeThemeID()
        XCTAssertEqual(activeAfterDelete, ThemeSelection.defaultID)
    }

    // MARK: - MalformedTheme

    func testMalformedTheme() async throws {
        let repo = LocalThemeRepository(
            rootDirectory: tempRoot.appendingPathComponent("repo-malformed", isDirectory: true)
        )

        // Establish a valid baseline installed & active theme first
        let validReceipt = try await repo.installTheme(data: Self.makeSpectrumThemeData(), activate: true)
        let baselineDigest = validReceipt.theme.digest

        // 1. Oversized payload (> 64 KB) rejected both in memory and from file URL
        let oversizedData = Data(repeating: 0x20, count: ThemePackageParser.maxByteLimit + 1)
        do {
            _ = try await repo.installTheme(data: oversizedData, activate: true)
            XCTFail("Expected payloadTooLarge error")
        } catch let error as ThemePackageError {
            XCTAssertEqual(error, .payloadTooLarge(bytes: ThemePackageParser.maxByteLimit + 1, limit: ThemePackageParser.maxByteLimit))
        }

        let oversizedURL = tempRoot.appendingPathComponent("huge.wqtheme")
        try oversizedData.write(to: oversizedURL, options: .atomic)
        do {
            _ = try await repo.installTheme(from: oversizedURL, activate: true)
            XCTFail("Expected payloadTooLarge error from file")
        } catch let error as ThemePackageError {
            XCTAssertEqual(error, .payloadTooLarge(bytes: ThemePackageParser.maxByteLimit + 1, limit: ThemePackageParser.maxByteLimit))
        }

        // 2. Malformed JSON, non-object root, invalid names, missing appearance, bad colors, bad glows, bad tiles
        let malformedCases: [(String, Data)] = [
            ("empty", Data()),
            ("not-json", Data("not json".utf8)),
            ("root-array", Data("[1, 2, 3]".utf8)),
            ("missing-name", Data(##"{"dark":{"background":"#000000"}}"##.utf8)),
            ("blank-name", Data(##"{"name":"   ","dark":{"background":"#000000"}}"##.utf8)),
            ("long-name", Data("{\"name\":\"\(String(repeating: "A", count: 41))\",\"dark\":{\"background\":\"#000000\"}}".utf8)),
            ("no-appearance", Data(#"{"name":"NoColors"}"#.utf8)),
            ("null-dark", Data(##"{"name":"NullDark","dark":null,"light":{"background":"#FFFFFF"}}"##.utf8)),
            ("empty-bg", Data(#"{"name":"EmptyBG","dark":{"background":[]}}"#.utf8)),
            ("three-bg-stops", Data(##"{"name":"ThreeBG","dark":{"background":["#000000","#111111","#222222"]}}"##.utf8)),
            ("bad-hex-short", Data(##"{"name":"BadHex","dark":{"background":"#12345"}}"##.utf8)),
            ("bad-hex-prefix", Data(#"{"name":"NoHash","dark":{"background":"123456"}}"#.utf8)),
            ("bad-hex-chars", Data(##"{"name":"BadChars","dark":{"background":"#GGGGGG"}}"##.utf8)),
            ("bad-hex-7", Data(##"{"name":"SevenHex","dark":{"background":"#1234567"}}"##.utf8)),
            ("too-many-glows", Data(##"{"name":"Glow5","dark":{"background":"#000000","glows":["#111111","#222222","#333333","#444444","#555555"]}}"##.utf8)),
            ("null-accent", Data(##"{"name":"NullAccent","dark":{"background":"#000000","accent":null}}"##.utf8)),
            ("tiles-not-object", Data(##"{"name":"BadTiles","dark":{"background":"#000000"},"tiles":["#112233"]}"##.utf8)),
            ("tile-bad-color", Data(##"{"name":"BadTileColor","dark":{"background":"#000000"},"tiles":{"blue":"#ZZZZZZ"}}"##.utf8))
        ]

        for (label, payload) in malformedCases {
            do {
                _ = try await repo.installTheme(data: payload, activate: true)
                XCTFail("Expected malformed theme case '\(label)' to throw")
            } catch is ThemePackageError {
                // Expected typed ThemePackageError
            }
        }

        // Verify all failed installs left the previously active theme and disk bytes completely untouched
        let activeAfterFailures = try await repo.activeThemeID()
        XCTAssertEqual(activeAfterFailures, "spectrum")
        let stillValidDigest = try await repo.verifyInstalledTheme(id: "spectrum")
        XCTAssertEqual(stillValidDigest, baselineDigest)

        // 3. On-disk tampering is caught by verifyInstalledTheme
        let installedURL = URL(fileURLWithPath: validReceipt.installedFilePath)
        try Data(##"{"name":"Spectrum","dark":{"background":"#000000"}}"##.utf8).write(to: installedURL, options: .atomic)
        do {
            _ = try await repo.verifyInstalledTheme(id: "spectrum")
            XCTFail("Expected invalidResourceDigest after tampering on disk")
        } catch let error as ThemePackageError {
            if case .invalidResourceDigest = error {
                // Expected
            } else {
                XCTFail("Unexpected ThemePackageError: \(error)")
            }
        }
    }

    // MARK: - Fixtures

    private static func makeMidnightThemeData() -> Data {
        Data("""
        {
          "name": "Midnight",
          "author": "WQ Files",
          "dark": {
            "background": ["#05070F", "#0B1226"],
            "glows": ["#2F6BFF9E", "#00C2FF66", "#7A5CFF55", "#00E0B03A"],
            "accent": "#5AA9FF",
            "card": "#1A2A5C33",
            "plain": "#05070F"
          },
          "light": {
            "background": ["#EEF3FF", "#DCE6FF"],
            "glows": ["#7FA8FF80", "#7FE0FF60"],
            "accent": "#2F6BFF"
          },
          "tiles": {
            "blue": ["#6FB6FF", "#2F6BFF"],
            "mint": "#0FA88C"
          }
        }
        """.utf8)
    }

    private static func makeSpectrumThemeData() -> Data {
        Data("""
        {
          "name": "Spectrum",
          "author": "WQ Files",
          "cardStyle": "vivid",
          "dark": {
            "background": ["#080E20", "#060912"],
            "glows": ["#2353C338", "#6424B730", "#008D9526"],
            "accent": "#82C8FF",
            "card": "#16233E66",
            "plain": "#080C17"
          },
          "light": {
            "background": ["#F5F8FF", "#EAF0FF"],
            "glows": ["#5BCBFF32", "#9572FF30", "#40EEC322"],
            "accent": "#194BC6",
            "plain": "#F5F8FF"
          },
          "tiles": {
            "blue": ["#1594FF", "#1838BB"],
            "violet": ["#B55CFF", "#5420B0"],
            "all": ["#859CCA", "#32446A"]
          }
        }
        """.utf8)
    }

    func testSeedBuiltInThemesRegistersAccentThemesIdempotently() async throws {
        let repo = LocalThemeRepository(
            rootDirectory: tempRoot.appendingPathComponent("repo-seed", isDirectory: true)
        )
        try await repo.seedBuiltInThemes()
        try await repo.seedBuiltInThemes()

        let themes = try await repo.listThemes()
        XCTAssertEqual(
            Set(themes.map(\.identifier)),
            ["osmium-graphite", "osmium-amber"]
        )
        XCTAssertTrue(themes.allSatisfy(\.builtIn))
        XCTAssertTrue(themes.allSatisfy { $0.dark.accent != nil && $0.light.accent != nil })

        try await repo.setActiveTheme(id: "osmium-graphite")
        let active = try await repo.activeTheme()
        XCTAssertEqual(active?.identifier, "osmium-graphite")
        XCTAssertEqual(active?.dark.accent?.hexString, "#2DD4BF")
    }

    private static func makeSimpleThemeData(name: String, accent: String) -> Data {
        Data("""
        {
          "name": "\(name)",
          "dark": {
            "background": "#101420",
            "accent": "\(accent)"
          }
        }
        """.utf8)
    }
}
