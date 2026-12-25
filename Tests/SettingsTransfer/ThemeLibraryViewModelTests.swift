import Foundation
import XCTest
@testable import Osmium

/// Real repository behaviour with a deterministic write fault and an install gate so
/// Apply / duplicate-Apply / retry / discard can be verified against real storage.
private actor FaultInjectingThemeRepository: ThemeRepositoryProtocol {
    private let base: LocalThemeRepository
    private var failNextInstall = false
    private var installedCount = 0
    private var activeSetCount = 0

    private var shouldPauseNextInstall = false
    private var enteredCallback: (@Sendable () -> Void)?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var releasedEarly = false

    init(rootDirectory: URL) {
        self.base = LocalThemeRepository(rootDirectory: rootDirectory)
    }

    func failNextInstallWrite() { failNextInstall = true }

    func counts() -> (installs: Int, activeSets: Int) { (installedCount, activeSetCount) }

    func pauseNextInstall(onEntered: @escaping @Sendable () -> Void) {
        shouldPauseNextInstall = true
        enteredCallback = onEntered
    }

    func releasePausedInstall() {
        if let continuation = releaseContinuation {
            releaseContinuation = nil
            continuation.resume()
        } else {
            releasedEarly = true
        }
    }

    func listThemes() async throws -> [ThemePackage] { try await base.listThemes() }

    func registerBuiltInTheme(identifier: String? = nil, data: Data) async throws -> ThemePackage {
        try await base.registerBuiltInTheme(identifier: identifier, data: data)
    }


    func activeThemeID() async throws -> String { try await base.activeThemeID() }

    func activeTheme() async throws -> ThemePackage? { try await base.activeTheme() }

    func setActiveTheme(id: String) async throws {
        activeSetCount += 1
        try await base.setActiveTheme(id: id)
    }

    nonisolated func parseAndValidate(data: Data) throws -> ThemePackage {
        try ThemePackageParser.parse(data)
    }

    func installTheme(data: Data, activate: Bool) async throws -> ThemeInstallReceipt {
        if shouldPauseNextInstall {
            shouldPauseNextInstall = false
            let callback = enteredCallback
            enteredCallback = nil
            callback?()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if releasedEarly {
                    releasedEarly = false
                    continuation.resume()
                } else {
                    releaseContinuation = continuation
                }
            }
        }
        if failNextInstall {
            failNextInstall = false
            throw ThemePackageError.ioFailed("Simulated install write failure.")
        }
        installedCount += 1
        return try await base.installTheme(data: data, activate: activate)
    }

    func installTheme(from url: URL, activate: Bool) async throws -> ThemeInstallReceipt {
        installedCount += 1
        return try await base.installTheme(from: url, activate: activate)
    }

    func exportTheme(id: String, overrideName: String?) async throws -> Data {
        try await base.exportTheme(id: id, overrideName: overrideName)
    }

    nonisolated func exportThemePackage(_ theme: ThemePackage, overrideName: String?) throws -> Data {
        try ThemePackageParser.encode(theme, overrideName: overrideName)
    }

    func deleteTheme(id: String) async throws -> ThemeRestoreReceipt {
        try await base.deleteTheme(id: id)
    }

    func restorePreviousInstallation(receipt: ThemeInstallReceipt) async throws -> ThemeRestoreReceipt {
        try await base.restorePreviousInstallation(receipt: receipt)
    }

    func restoreDefaultTheme() async throws -> ThemeRestoreReceipt {
        try await base.restoreDefaultTheme()
    }

    func verifyInstalledTheme(id: String) async throws -> ThemeResourceDigest {
        try await base.verifyInstalledTheme(id: id)
    }
}

final class ThemeLibraryViewModelTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumThemeLibraryVM-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    private func makeRepository() -> FaultInjectingThemeRepository {
        FaultInjectingThemeRepository(
            rootDirectory: tempRoot.appendingPathComponent("repo-\(UUID().uuidString)", isDirectory: true)
        )
    }

    private func themeFileURL(name: String, payload: Data) throws -> URL {
        let url = tempRoot.appendingPathComponent("\(name).wqtheme")
        try payload.write(to: url, options: .atomic)
        return url
    }

    private static func spectrumData() -> Data {
        Data("""
        {
          "name": "Spectrum",
          "author": "WQ Files",
          "cardStyle": "vivid",
          "dark": {
            "background": ["#080E20", "#060912"],
            "glows": ["#2353C338"],
            "accent": "#82C8FF"
          },
          "light": {
            "background": ["#F5F8FF", "#EAF0FF"],
            "accent": "#194BC6"
          }
        }
        """.utf8)
    }

    private static func simpleData(name: String, accent: String) -> Data {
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

    // MARK: - Draft-only edits

    @MainActor
    func testEmptyLibraryIsHonestAndEveryMutationIsStagedUntilApply() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()

        // An empty library must be reported as empty, with no invented themes.
        XCTAssertTrue(model.isEmptyLibrary)
        XCTAssertEqual(model.activeThemeID, ThemeSelection.defaultID)
        XCTAssertNil(model.activeTheme)
        XCTAssertFalse(model.hasModifiedDraft)
        XCTAssertFalse(model.canApply)

        // Importing only stages an install intent.
        let url = try themeFileURL(name: "Spectrum", payload: Self.spectrumData())
        await model.prepareImport(from: url)
        XCTAssertNotNil(model.pendingInstall)
        XCTAssertTrue(model.hasModifiedDraft)
        XCTAssertTrue(model.isEmptyLibrary, "Import must not install before Apply")
        let beforeApply = await repository.counts()
        XCTAssertEqual(beforeApply.installs, 0)

        await model.apply()
        XCTAssertTrue(model.didApplySuccessfully)
        XCTAssertNil(model.applyError)
        XCTAssertFalse(model.hasModifiedDraft)
        XCTAssertEqual(model.activeThemeID, "spectrum")
        XCTAssertEqual(model.themes.map(\.identifier), ["spectrum"])

        // Install a second theme without activation.
        let secondURL = try themeFileURL(
            name: "Aurora",
            payload: Self.simpleData(name: "Aurora", accent: "#00FFAA")
        )
        await model.prepareImport(from: secondURL)
        model.setActivateOnInstall(false)
        await model.apply()
        XCTAssertNil(model.applyError)
        XCTAssertEqual(model.activeThemeID, "spectrum", "Install without activation keeps the active theme")

        // Selecting a theme is page-local until Apply.
        let countsBeforeSelection = await repository.counts()
        model.selectTheme("aurora")
        XCTAssertTrue(model.hasModifiedDraft)
        XCTAssertTrue(model.canApply)
        XCTAssertEqual(model.draftActiveIdentifier, "aurora")
        let countsAfterSelection = await repository.counts()
        XCTAssertEqual(countsBeforeSelection.activeSets, countsAfterSelection.activeSets)
        XCTAssertEqual(model.activeThemeID, "spectrum")

        await model.apply()
        XCTAssertEqual(model.activeThemeID, "aurora")
        XCTAssertFalse(model.hasModifiedDraft)
        let rereadActive = try await repository.activeThemeID()
        XCTAssertEqual(rereadActive, "aurora")
    }

    @MainActor
    func testDiscardRevertsDraftWithoutWriting() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()

        let url = try themeFileURL(name: "Spectrum", payload: Self.spectrumData())
        await model.prepareImport(from: url)
        model.setActivateOnInstall(false)
        model.stageRestoreDefault()
        XCTAssertTrue(model.canApply)

        model.discardDraft()
        XCTAssertNil(model.pendingInstall)
        XCTAssertFalse(model.hasModifiedDraft)
        XCTAssertFalse(model.canApply)
        XCTAssertTrue(model.isEmptyLibrary)

        await model.apply()
        let counts = await repository.counts()
        XCTAssertEqual(counts.installs, 0)
        XCTAssertEqual(counts.activeSets, 0)
        let activeID = try await repository.activeThemeID()
        XCTAssertEqual(activeID, ThemeSelection.defaultID)
    }

    @MainActor
    func testMalformedImportIsReportedAndNothingIsStagedOrInstalled() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()

        let badURL = try themeFileURL(
            name: "Broken",
            payload: Data(##"{"name":"Broken","dark":{"background":"#ZZZZZZ"}}"##.utf8)
        )
        await model.prepareImport(from: badURL)
        XCTAssertNil(model.pendingInstall)
        XCTAssertFalse(model.hasModifiedDraft)
        XCTAssertNotNil(model.draftError)
        XCTAssertFalse(model.canApply)

        let counts = await repository.counts()
        XCTAssertEqual(counts.installs, 0)
        XCTAssertTrue(model.isEmptyLibrary)
    }

    @MainActor
    func testBuiltInThemeCannotBeStagedForDeletion() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        _ = try await repository.registerBuiltInTheme(
            identifier: "midnight",
            data: Self.simpleData(name: "Midnight", accent: "#5AA9FF")
        )
        await model.refresh()
        XCTAssertEqual(model.themes.map(\.identifier), ["midnight"])

        model.stageDelete(identifier: "midnight")
        XCTAssertFalse(model.hasModifiedDraft)
        XCTAssertNotNil(model.draftError)
        XCTAssertFalse(model.canApply)

        // Staging must not delete anything.
        await model.apply()
        let listed = try await repository.listThemes()
        XCTAssertEqual(listed.map(\.identifier), ["midnight"])
        XCTAssertEqual(listed.first?.builtIn, true)
    }

    // MARK: - Apply, duplicate Apply, verified success

    @MainActor
    func testDuplicateApplyIsIgnoredWhileApplying() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()

        let url = try themeFileURL(name: "Spectrum", payload: Self.spectrumData())
        await model.prepareImport(from: url)
        XCTAssertTrue(model.canApply)

        let started = AsyncStream<Void>.makeStream()
        await repository.pauseNextInstall {
            started.continuation.finish()
        }

        let submission = Task { await model.apply() }
        for await _ in started.stream {}
        XCTAssertFalse(model.canApply, "A second submission must be disabled while applying")

        // The second call returns immediately without waiting for the paused first call.
        await model.apply()
        await repository.releasePausedInstall()
        await submission.value

        let counts = await repository.counts()
        XCTAssertEqual(counts.installs, 1, "Only one install may reach the repository")
        XCTAssertTrue(model.didApplySuccessfully)
        XCTAssertFalse(model.hasModifiedDraft)
    }

    @MainActor
    func testVerifiedSuccessMatchesStoredDigestAndRereadActiveTheme() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()

        let payload = Self.spectrumData()
        let url = try themeFileURL(name: "Spectrum", payload: payload)
        await model.prepareImport(from: url)
        let expectedDigest = try ThemePackageParser.parse(payload).digest

        await model.apply()

        XCTAssertTrue(model.didApplySuccessfully)
        XCTAssertNil(model.applyError)
        let receipt = try XCTUnwrap(model.applyReceipt)
        XCTAssertEqual(receipt.theme.digest.rawPayloadSHA256, expectedDigest.rawPayloadSHA256)
        XCTAssertEqual(receipt.theme.digest.canonicalJSONSHA256, expectedDigest.canonicalJSONSHA256)

        // Independent reread from storage.
        let stored = try await repository.verifyInstalledTheme(id: receipt.theme.identifier)
        XCTAssertEqual(stored, receipt.theme.digest)
        let activeID = try await repository.activeThemeID()
        XCTAssertEqual(activeID, receipt.theme.identifier)
        XCTAssertEqual(model.activeThemeID, receipt.theme.identifier)
        XCTAssertEqual(model.activeTheme?.identifier, receipt.theme.identifier)
    }

    @MainActor
    func testVerifyShowsDigestFromStorage() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()
        let url = try themeFileURL(name: "Spectrum", payload: Self.spectrumData())
        await model.prepareImport(from: url)
        await model.apply()

        await model.verifyTheme(id: "spectrum")
        XCTAssertNil(model.verifyError)
        let report = try XCTUnwrap(model.digestReport)
        XCTAssertEqual(report.identifier, "spectrum")
        XCTAssertEqual(report.digest, model.applyReceipt?.theme.digest)
    }

    @MainActor
    func testExportIsVerifiedAndReimportable() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()
        let url = try themeFileURL(name: "Spectrum", payload: Self.spectrumData())
        await model.prepareImport(from: url)
        await model.apply()

        await model.exportTheme(id: "spectrum")
        XCTAssertNil(model.exportError)
        let share = try XCTUnwrap(model.exportShare)
        let exported = try Data(contentsOf: share.url, options: .uncached)
        XCTAssertEqual(ConfigBundleCodec.sha256Hex(exported), share.sha256)
        let reparsed = try ThemePackageParser.parse(exported)
        XCTAssertEqual(reparsed.name, "Spectrum")
    }

    // MARK: - Failure retry / discard

    @MainActor
    func testInstallFailureKeepsDraftAndRetrySucceeds() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()

        let url = try themeFileURL(name: "Spectrum", payload: Self.spectrumData())
        await model.prepareImport(from: url)
        model.setActivateOnInstall(true)
        await repository.failNextInstallWrite()

        await model.apply()
        XCTAssertNotNil(model.applyError)
        XCTAssertFalse(model.didApplySuccessfully)
        XCTAssertNotNil(model.pendingInstall, "A failed import must stay available for retry")
        XCTAssertTrue(model.canApply, "Retry must remain possible")
        XCTAssertTrue(model.isEmptyLibrary, "A failed install must not add a theme")
        XCTAssertTrue(model.outcomes.contains { $0.isFailure })

        // Retry with the same draft succeeds.
        await model.apply()
        XCTAssertNil(model.applyError)
        XCTAssertTrue(model.didApplySuccessfully)
        XCTAssertNil(model.pendingInstall)
        XCTAssertEqual(model.activeThemeID, "spectrum")

        // A later failure can be discarded without writing.
        await repository.failNextInstallWrite()
        let otherURL = try themeFileURL(
            name: "Aurora",
            payload: Self.simpleData(name: "Aurora", accent: "#00FFAA")
        )
        await model.prepareImport(from: otherURL)
        await model.apply()
        XCTAssertNotNil(model.applyError)
        XCTAssertNotNil(model.pendingInstall)

        model.discardDraft()
        XCTAssertNil(model.pendingInstall)
        XCTAssertFalse(model.canApply)
        XCTAssertEqual(model.activeThemeID, "spectrum")
        let counts = await repository.counts()
        XCTAssertEqual(counts.installs, 1, "Discard must not write")
    }

    // MARK: - Restore paths

    @MainActor
    func testRestoreDefaultAndDeleteAreStagedThenRereadVerified() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()
        let url = try themeFileURL(name: "Spectrum", payload: Self.spectrumData())
        await model.prepareImport(from: url)
        await model.apply()
        XCTAssertEqual(model.activeThemeID, "spectrum")

        // Staging must not write.
        model.stageRestoreDefault()
        XCTAssertTrue(model.hasModifiedDraft)
        let activeWhileStaged = try await repository.activeThemeID()
        XCTAssertEqual(activeWhileStaged, "spectrum", "Staging a restore must not write")

        await model.apply()
        XCTAssertNil(model.applyError)
        XCTAssertTrue(model.didApplySuccessfully)
        XCTAssertEqual(model.activeThemeID, ThemeSelection.defaultID)
        let activeAfterRestore = try await repository.activeThemeID()
        XCTAssertEqual(activeAfterRestore, ThemeSelection.defaultID)

        // Deleting the imported theme must be confirmed by the reread library.
        model.stageDelete(identifier: "spectrum")
        XCTAssertTrue(model.hasModifiedDraft)
        let listedWhileStaged = try await repository.listThemes()
        XCTAssertEqual(listedWhileStaged.map(\.identifier), ["spectrum"], "Staging a delete must not write")

        await model.apply()
        XCTAssertNil(model.applyError)
        XCTAssertTrue(model.themes.isEmpty)
        XCTAssertEqual(model.activeThemeID, ThemeSelection.defaultID)
        let listed = try await repository.listThemes()
        XCTAssertTrue(listed.isEmpty)
    }

    @MainActor
    func testRestorePreviousInstallationUsesVerifiedBackup() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()

        let first = try themeFileURL(name: "Spectrum", payload: Self.spectrumData())
        await model.prepareImport(from: first)
        await model.apply()
        let originalDigest = try XCTUnwrap(model.applyReceipt?.theme.digest)

        // Installing the same display name replaces in place and captures a backup.
        let replacement = try themeFileURL(
            name: "Spectrum2",
            payload: Self.simpleData(name: "Spectrum", accent: "#FF00AA")
        )
        await model.prepareImport(from: replacement)
        await model.apply()
        XCTAssertNil(model.applyError)
        XCTAssertEqual(model.activeThemeID, "spectrum")
        XCTAssertTrue(model.canStageRestorePrevious)

        model.stageRestorePreviousInstallation()
        XCTAssertTrue(model.hasModifiedDraft)
        let restoredWhileStaged = try await repository.verifyInstalledTheme(id: "spectrum")
        XCTAssertNotEqual(
            restoredWhileStaged.rawPayloadSHA256,
            originalDigest.rawPayloadSHA256,
            "Staging a restore must not write"
        )

        await model.apply()
        XCTAssertNil(model.applyError)
        XCTAssertTrue(model.didApplySuccessfully)
        let restored = try XCTUnwrap(model.restoreReceipt?.restoredTheme)
        XCTAssertEqual(restored.digest.rawPayloadSHA256, originalDigest.rawPayloadSHA256)
        XCTAssertEqual(restored.dark.accent?.hexString, "#82C8FF")
        XCTAssertFalse(model.canStageRestorePrevious)
    }

    @MainActor
    func testRestorePreviousInstallationWithoutReceiptReportsRealReason() async throws {
        let repository = makeRepository()
        let model = ThemeLibraryViewModel(repository: repository)
        await model.refresh()

        XCTAssertFalse(model.canStageRestorePrevious)
        model.stageRestorePreviousInstallation()
        XCTAssertNotNil(model.draftError)
        XCTAssertFalse(model.hasModifiedDraft)
        let activeID = try await repository.activeThemeID()
        XCTAssertEqual(activeID, ThemeSelection.defaultID)
    }
}
