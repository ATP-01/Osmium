// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import Darwin
import Foundation
import XCTest
@testable import Osmium

final class MediaCustomizationEngineTests: XCTestCase {
    private var env: MediaTestEnvironment!

    override func setUpWithError() throws {
        try super.setUpWithError()
        env = try MediaTestEnvironment(name: "Engine")
    }

    override func tearDownWithError() throws {
        env?.cleanup()
        env = nil
        try super.tearDownWithError()
    }

    // MARK: - 1. AddedSoundRemoval

    func testAddedSoundRemoval() async throws {
        let fm = FileManager()
        let app = MediaTargetApp(id: "com.example.messenger", name: "Messenger")
        let containerURL = env.tempRoot.appendingPathComponent("AppContainer-Added", isDirectory: true)
        try fm.createDirectory(at: containerURL, withIntermediateDirectories: true)

        let repository = SoundRepository(
            storageDirectory: env.storageDirectory,
            deviceID: "test-device-001",
            journalStore: env.journalStore,
            blobStore: env.blobStore,
            containerResolver: { _ in
                MediaAuthorizedRoot(url: containerURL, scopeIdentifier: app.id)
            }
        )

        // Import 48 kHz stereo WAV and create a new named override (transcoded to 44.1 kHz mono WAV).
        let imported = try MediaSampleFactory.makeToneWAV(
            frequency: 523.25,
            duration: 0.25,
            sampleRate: 48_000,
            channels: 2,
            amplitude: 0.5
        )
        let soundName = "custom_ding.wav"
        let createReceipt = try await repository.createNamedSound(
            name: soundName,
            importedData: imported,
            sourceExtension: "wav",
            app: app
        )
        XCTAssertTrue(createReceipt.verified)
        XCTAssertEqual(createReceipt.affectedPaths, ["Library/Sounds/\(soundName)"])

        let soundURL = containerURL.appendingPathComponent("Library/Sounds/\(soundName)")
        let bakURL = containerURL.appendingPathComponent("Library/Sounds/\(soundName).bak")
        XCTAssertTrue(fm.fileExists(atPath: soundURL.path))
        XCTAssertTrue(fm.fileExists(atPath: bakURL.path))

        let createdData = try Data(contentsOf: soundURL)
        let inspected = try SoundCodec().inspect(createdData, fileExtension: "wav")
        XCTAssertEqual(inspected.sampleRate, 44_100, accuracy: 1.0)
        XCTAssertEqual(inspected.channels, 1)
        XCTAssertGreaterThan(inspected.peakAmplitude, 0.1)

        // Verify Osmium journal recorded the creation cleanly.
        let createJournalID = try XCTUnwrap(createReceipt.transactionIDs.first)
        let createJournal = try await env.journalStore.journal(id: createJournalID)
        XCTAssertEqual(createJournal?.phase, .completed)
        XCTAssertEqual(createJournal?.beforeExisted, false)
        XCTAssertEqual(createJournal?.afterExisted, true)
        XCTAssertEqual(createJournal?.afterHash, MediaDigest.sha256Hex(createdData))

        // Scan and select the newly added sound.
        let scan = try await repository.scan(app: app)
        XCTAssertEqual(scan.files.count, 1)
        let entry = try XCTUnwrap(scan.files.first)
        let selection = try await repository.select(entry: entry, app: app)
        XCTAssertTrue(selection.canRestore)
        XCTAssertTrue(selection.isAddedOverride)

        // Remove the added sound (restore returns container to absent state).
        let removeReceipt = try await repository.removeAddedSound(selection: selection, app: app)
        XCTAssertTrue(removeReceipt.verified)
        XCTAssertFalse(fm.fileExists(atPath: soundURL.path))
        XCTAssertFalse(fm.fileExists(atPath: bakURL.path))

        let removeJournalID = try XCTUnwrap(removeReceipt.transactionIDs.first)
        let removeJournal = try await env.journalStore.journal(id: removeJournalID)
        XCTAssertEqual(removeJournal?.phase, .completed)
        XCTAssertEqual(removeJournal?.beforeExisted, true)
        XCTAssertEqual(removeJournal?.afterExisted, false)

        // Verify ledger fallback: create again, remove sibling .bak externally, still removes cleanly.
        _ = try await repository.createNamedSound(
            name: soundName,
            importedData: imported,
            sourceExtension: "wav",
            app: app
        )
        try fm.removeItem(at: bakURL)
        let rescan = try await repository.scan(app: app)
        let ledgerSelection = try await repository.select(entry: try XCTUnwrap(rescan.files.first), app: app)
        XCTAssertTrue(ledgerSelection.canRestore)
        XCTAssertTrue(ledgerSelection.isAddedOverride)
        _ = try await repository.restoreSound(selection: ledgerSelection, app: app)
        XCTAssertFalse(fm.fileExists(atPath: soundURL.path))
    }

    // MARK: - 2. OriginalSoundRestore

    func testOriginalSoundRestore() async throws {
        let fm = FileManager()
        let app = MediaTargetApp(id: "com.example.mail", name: "Mail")
        let containerURL = env.tempRoot.appendingPathComponent("AppContainer-Original", isDirectory: true)
        let soundsDir = containerURL.appendingPathComponent("Library/Sounds", isDirectory: true)
        try fm.createDirectory(at: soundsDir, withIntermediateDirectories: true)

        let originalWAV = try MediaSampleFactory.makeToneWAV(
            frequency: 440,
            duration: 0.30,
            sampleRate: 44_100,
            channels: 1,
            amplitude: 0.35
        )
        let originalHash = MediaDigest.sha256Hex(originalWAV)
        let soundURL = soundsDir.appendingPathComponent("alert.wav")
        try originalWAV.write(to: soundURL)

        let repository = SoundRepository(
            storageDirectory: env.storageDirectory,
            deviceID: "test-device-001",
            journalStore: env.journalStore,
            blobStore: env.blobStore,
            containerResolver: { _ in
                MediaAuthorizedRoot(url: containerURL, scopeIdentifier: app.id)
            }
        )

        let scan = try await repository.scan(app: app)
        let entry = try XCTUnwrap(scan.files.first)
        let initialSelection = try await repository.select(entry: entry, app: app)
        XCTAssertFalse(initialSelection.canRestore)
        XCTAssertFalse(initialSelection.isAddedOverride)

        // Pre-existing original sound must refuse removeAddedSound.
        do {
            _ = try await repository.removeAddedSound(selection: initialSelection, app: app)
            XCTFail("Expected notAnAddedSound error for original sound")
        } catch let error as MediaCustomizationError {
            XCTAssertEqual(error, .notAnAddedSound(entry.path))
        }

        // Replace with 22.05 kHz 880 Hz WAV; engine transcodes to match original's 44.1 kHz mono PCM.
        let replacementSource = try MediaSampleFactory.makeToneWAV(
            frequency: 880,
            duration: 0.20,
            sampleRate: 22_050,
            channels: 1,
            amplitude: 0.6
        )
        let replaceReceipt = try await repository.replaceSound(
            selection: initialSelection,
            importedData: replacementSource,
            sourceExtension: "wav",
            app: app
        )
        XCTAssertTrue(replaceReceipt.verified)

        let replacedBytes = try Data(contentsOf: soundURL)
        let replacedHash = MediaDigest.sha256Hex(replacedBytes)
        XCTAssertNotEqual(replacedHash, originalHash)

        let replacedInfo = try SoundCodec().inspect(replacedBytes, fileExtension: "wav")
        XCTAssertEqual(replacedInfo.sampleRate, 44_100, accuracy: 1.0)
        XCTAssertEqual(replacedInfo.channels, 1)

        let replaceJournal = try await env.journalStore.journal(id: try XCTUnwrap(replaceReceipt.transactionIDs.first))
        XCTAssertEqual(replaceJournal?.phase, .completed)
        XCTAssertEqual(replaceJournal?.beforeHash, originalHash)
        XCTAssertEqual(replaceJournal?.afterHash, replacedHash)

        // Re-select and restore original bytes.
        let modifiedScan = try await repository.scan(app: app)
        let modifiedSelection = try await repository.select(entry: try XCTUnwrap(modifiedScan.files.first), app: app)
        XCTAssertTrue(modifiedSelection.canRestore)
        XCTAssertFalse(modifiedSelection.isAddedOverride)

        let restoreReceipt = try await repository.restoreSound(selection: modifiedSelection, app: app)
        XCTAssertTrue(restoreReceipt.verified)

        let restoredBytes = try Data(contentsOf: soundURL)
        XCTAssertEqual(restoredBytes, originalWAV)
        XCTAssertEqual(MediaDigest.sha256Hex(restoredBytes), originalHash)

        let restoreJournal = try await env.journalStore.journal(id: try XCTUnwrap(restoreReceipt.transactionIDs.first))
        XCTAssertEqual(restoreJournal?.phase, .completed)
        XCTAssertEqual(restoreJournal?.beforeHash, replacedHash)
        XCTAssertEqual(restoreJournal?.afterHash, originalHash)
    }

    // MARK: - 2b. SoundCodec Limits & CallTone Silence/Restore

    func testSoundCodecValidationAndCallToneSilenceRestore() async throws {
        let codec = SoundCodec()

        // Reject empty and corrupt audio.
        XCTAssertThrowsError(try codec.inspect(Data(), fileExtension: "wav"))
        XCTAssertThrowsError(try codec.inspect(Data("not-audio".utf8), fileExtension: "wav"))

        // Reject > 29.99s audio (30.5s sample at 8 kHz is small in memory).
        let tooLong = try MediaSampleFactory.makeToneWAV(
            frequency: 440,
            duration: 30.5,
            sampleRate: 8_000,
            channels: 1,
            amplitude: 0.2
        )
        do {
            _ = try codec.inspect(tooLong, fileExtension: "wav")
            XCTFail("Expected audioLimitsExceeded for > 29.99s audio")
        } catch let error as MediaCustomizationError {
            guard case .audioLimitsExceeded = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }

        // Reject unsupported conversion (wav -> mp3).
        let shortWAV = try MediaSampleFactory.makeToneWAV(duration: 0.15)
        do {
            _ = try codec.transcodeNamedReplacement(shortWAV, sourceExtension: "wav", targetExtension: "mp3")
            XCTFail("Expected unsupportedAudioConversion for wav -> mp3")
        } catch let error as MediaCustomizationError {
            guard case .unsupportedAudioConversion = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }

        // Call disclosure tones silence & restore with real CAF + M4A files.
        let fm = FileManager()
        let callToneDir = env.tempRoot.appendingPathComponent("CallServices/Greetings/default", isDirectory: true)
        try fm.createDirectory(at: callToneDir, withIntermediateDirectories: true)

        let startM4A = try MediaSampleFactory.makeToneM4A(frequency: 660, duration: 0.25, amplitude: 0.45)
        let stopCAF = try MediaSampleFactory.makeToneCAF(frequency: 440, duration: 0.25, amplitude: 0.45)
        let startURL = callToneDir.appendingPathComponent("StartDisclosureWithTone.m4a")
        let stopURL = callToneDir.appendingPathComponent("StopDisclosure.caf")
        try startM4A.write(to: startURL)
        try stopCAF.write(to: stopURL)

        let authorizedRoot = MediaAuthorizedRoot(url: callToneDir, scopeIdentifier: "call-tones")
        let repo = SoundRepository(
            storageDirectory: env.storageDirectory,
            deviceID: "test-device-001",
            journalStore: env.journalStore,
            blobStore: env.blobStore
        )

        let beforeInspect = try await repo.inspectCallTones(in: authorizedRoot)
        XCTAssertEqual(beforeInspect.state, .original)

        let silenceReceipt = try await repo.silenceCallTones(in: authorizedRoot, lockAfterSilence: false)
        XCTAssertTrue(silenceReceipt.verified)
        XCTAssertEqual(Set(silenceReceipt.affectedPaths), ["StartDisclosureWithTone.m4a", "StopDisclosure.caf"])

        // PCM CAF zeroing preserves exact byte length and zeroes amplitude.
        let silencedCAF = try Data(contentsOf: stopURL)
        XCTAssertEqual(silencedCAF.count, stopCAF.count)
        XCTAssertTrue(try codec.isSilent(silencedCAF, fileExtension: "caf"))
        XCTAssertTrue(try codec.isSilent(try Data(contentsOf: startURL), fileExtension: "m4a"))

        let silencedInspect = try await repo.inspectCallTones(in: authorizedRoot)
        XCTAssertEqual(silencedInspect.state, .silenced)
        XCTAssertTrue(silencedInspect.hasBackup)

        let restoreReceipt = try await repo.restoreCallTones(in: authorizedRoot)
        XCTAssertTrue(restoreReceipt.verified)
        XCTAssertEqual(try Data(contentsOf: startURL), startM4A)
        XCTAssertEqual(try Data(contentsOf: stopURL), stopCAF)

        let restoredInspect = try await repo.inspectCallTones(in: authorizedRoot)
        XCTAssertEqual(restoredInspect.state, .original)
    }

    // MARK: - 3. ArtworkRollback

    func testArtworkRollback() async throws {
        let fm = FileManager()
        let app = LaunchArtworkApp(id: "com.example.artwork", name: "ArtworkDemo")
        let containerURL = env.tempRoot.appendingPathComponent("AppContainer-Artwork", isDirectory: true)
        let snapshotsDir = containerURL
            .appendingPathComponent("Library/SplashBoard/Snapshots/\(app.id) - {DEFAULT GROUP}", isDirectory: true)
        try fm.createDirectory(at: snapshotsDir, withIntermediateDirectories: true)

        let slot0Original = try MediaSampleFactory.makeSolidPNG(width: 120, height: 200, r: 0.9, g: 0.1, b: 0.1)
        let slot1Original = try MediaSampleFactory.makeSolidPNG(width: 200, height: 120, r: 0.1, g: 0.2, b: 0.9)
        let slot0URL = snapshotsDir.appendingPathComponent("slot-0.png")
        let slot1URL = snapshotsDir.appendingPathComponent("slot-1.png")
        try slot0Original.write(to: slot0URL)
        try slot1Original.write(to: slot1URL)

        let replacementPhoto = try MediaSampleFactory.makeSolidPNG(width: 300, height: 300, r: 0.1, g: 0.85, b: 0.2)

        // Inject deterministic failure on slot index 1 (after slot 0 has already been written to disk).
        let failingEngine = LaunchArtworkEngine(
            storageDirectory: env.storageDirectory,
            deviceID: "test-device-001",
            journalStore: env.journalStore,
            blobStore: env.blobStore,
            containerResolver: { _ in
                MediaAuthorizedRoot(url: containerURL, scopeIdentifier: app.id)
            },
            beforeSlotWrite: { name, index in
                if index == 1 {
                    throw MediaCustomizationError.ioFailed("Injected write failure on \(name)")
                }
            }
        )

        do {
            _ = try await failingEngine.apply(photoData: replacementPhoto, to: app)
            XCTFail("Expected injected slot-1 failure")
        } catch let error as MediaCustomizationError {
            guard case .ioFailed = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }

        // Slot 0 (written before slot 1 failed) MUST be rolled back to exact original bytes.
        XCTAssertEqual(try Data(contentsOf: slot0URL), slot0Original)
        XCTAssertEqual(try Data(contentsOf: slot1URL), slot1Original)

        let journals = try await env.journalStore.allJournals()
        XCTAssertEqual(journals.count, 2)
        XCTAssertTrue(journals.allSatisfy { $0.phase == .failed && !$0.needsManualResolution })

        // Now verify full multi-slot apply + dimension fidelity + restore without fault injection.
        let cleanEngine = LaunchArtworkEngine(
            storageDirectory: env.storageDirectory,
            deviceID: "test-device-001",
            journalStore: env.journalStore,
            blobStore: env.blobStore,
            containerResolver: { _ in
                MediaAuthorizedRoot(url: containerURL, scopeIdentifier: app.id)
            }
        )

        let applyResult = try await cleanEngine.apply(photoData: replacementPhoto, to: app)
        XCTAssertEqual(applyResult.updatedSlotCount, 2)
        XCTAssertTrue(applyResult.receipt.verified)

        let newSlot0 = try Data(contentsOf: slot0URL)
        let newSlot1 = try Data(contentsOf: slot1URL)
        XCTAssertNotEqual(newSlot0, slot0Original)
        XCTAssertNotEqual(newSlot1, slot1Original)

        let dims0 = try LaunchArtworkImages.dimensions(newSlot0)
        let dims1 = try LaunchArtworkImages.dimensions(newSlot1)
        XCTAssertEqual(dims0.width, 120)
        XCTAssertEqual(dims0.height, 200)
        XCTAssertEqual(dims1.width, 200)
        XCTAssertEqual(dims1.height, 120)

        let state = try await cleanEngine.inspect(app: app)
        XCTAssertEqual(state.count, 2)
        XCTAssertTrue(state.canRestore)

        let restoreResult = try await cleanEngine.restore(app: app)
        XCTAssertEqual(restoreResult.updatedSlotCount, 2)
        XCTAssertEqual(try Data(contentsOf: slot0URL), slot0Original)
        XCTAssertEqual(try Data(contentsOf: slot1URL), slot1Original)
    }

    // MARK: - 4. KeypadNeighbourUnchanged

    func testKeypadNeighbourUnchanged() async throws {
        let fm = FileManager()
        let libraryURL = env.tempRoot.appendingPathComponent("SystemLibrary", isDirectory: true)
        let telephonyURL = libraryURL.appendingPathComponent("Caches/TelephonyUI-10", isDirectory: true)
        let otherCacheURL = libraryURL.appendingPathComponent("Caches/OtherCache", isDirectory: true)
        try fm.createDirectory(at: telephonyURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: otherCacheURL, withIntermediateDirectories: true)

        // Create a complete 0-9 passcode digit set in TelephonyUI-10.
        let digitFilenames: [String] = [
            "en-0-+--white.png",
            "en-1---white.png",
            "en-2-A B C--white.png",
            "en-3-D E F--white.png",
            "en-4-G H I--white.png",
            "en-5-J K L--white.png",
            "en-6-M N O--white.png",
            "en-7-P Q R S--white.png",
            "en-8-T U V--white.png",
            "en-9-W X Y Z--white.png"
        ]
        var originalDigits: [String: Data] = [:]
        for (digit, name) in digitFilenames.enumerated() {
            let png = try MediaSampleFactory.makeSolidPNG(
                width: 64,
                height: 64,
                r: CGFloat(digit) / 10.0,
                g: 0.2,
                b: 0.4
            )
            try png.write(to: telephonyURL.appendingPathComponent(name))
            originalDigits[name] = png
        }

        // Create neighbour files in the SAME directory and sibling directory that must NEVER be touched.
        let starKeyURL = telephonyURL.appendingPathComponent("en-*-*--white.png")
        let poundKeyURL = telephonyURL.appendingPathComponent("en-#---white.png")
        let customBadgeURL = telephonyURL.appendingPathComponent("custom-badge.png")
        let noteURL = telephonyURL.appendingPathComponent("neighbour-note.txt")
        let siblingCacheURL = otherCacheURL.appendingPathComponent("untouched.png")

        let starData = try MediaSampleFactory.makeSolidPNG(width: 64, height: 64, r: 0.5, g: 0.5, b: 0.5)
        let poundData = try MediaSampleFactory.makeSolidPNG(width: 64, height: 64, r: 0.3, g: 0.6, b: 0.3)
        let badgeData = try MediaSampleFactory.makeSolidPNG(width: 32, height: 32, r: 0.9, g: 0.9, b: 0.1)
        let noteData = Data("do not touch this neighbour file".utf8)
        let siblingData = try MediaSampleFactory.makeSolidPNG(width: 48, height: 48, r: 0.1, g: 0.1, b: 0.1)

        try starData.write(to: starKeyURL)
        try poundData.write(to: poundKeyURL)
        try badgeData.write(to: customBadgeURL)
        try noteData.write(to: noteURL)
        try siblingData.write(to: siblingCacheURL)

        let neighbourSnapshots: [(URL, Data, UInt64)] = try [
            (starKeyURL, starData),
            (poundKeyURL, poundData),
            (customBadgeURL, badgeData),
            (noteURL, noteData),
            (siblingCacheURL, siblingData)
        ].map { url, data in
            (url, data, try MediaSampleFactory.inode(of: url))
        }

        let engine = PasscodeKeypadEngine(
            authorizedLibraryRoot: MediaAuthorizedRoot(url: libraryURL, scopeIdentifier: "test-library"),
            backupDirectory: env.storageDirectory.appendingPathComponent("PasscodeBackups", isDirectory: true),
            journalStore: env.journalStore,
            blobStore: env.blobStore
        )

        let snapshot = try await engine.inspect()
        XCTAssertTrue(snapshot.canApply)
        XCTAssertEqual(snapshot.targetCount, 10)
        XCTAssertEqual(snapshot.setCount, 1)

        let newDigits = try (0..<10).map { digit in
            try MediaSampleFactory.makeSolidPNG(
                width: 96,
                height: 96,
                r: 0.1,
                g: CGFloat(digit) / 10.0,
                b: 0.85
            )
        }

        let applyReport = try await engine.apply(digits: newDigits)
        XCTAssertEqual(applyReport.fileCount, 10)
        XCTAssertTrue(applyReport.receipt.verified)

        // All 10 digit files were replaced and resized to native 64x64.
        for name in digitFilenames {
            let updated = try Data(contentsOf: telephonyURL.appendingPathComponent(name))
            XCTAssertNotEqual(updated, originalDigits[name])
            let dims = try LaunchArtworkImages.dimensions(updated)
            XCTAssertEqual(dims.width, 64)
            XCTAssertEqual(dims.height, 64)
        }

        // Every neighbour file has byte-for-byte identical data and identical inode.
        for (url, expectedData, expectedInode) in neighbourSnapshots {
            XCTAssertEqual(try Data(contentsOf: url), expectedData, "Neighbour bytes changed: \(url.lastPathComponent)")
            XCTAssertEqual(try MediaSampleFactory.inode(of: url), expectedInode, "Neighbour inode changed: \(url.lastPathComponent)")
        }

        // Osmium journals must reference ONLY the 10 digit files, never any neighbour.
        let journalsAfterApply = try await env.journalStore.allJournals()
        XCTAssertEqual(journalsAfterApply.count, 10)
        XCTAssertTrue(journalsAfterApply.allSatisfy { $0.phase == .completed })
        XCTAssertFalse(journalsAfterApply.contains { $0.relativePath.contains("neighbour-note") || $0.relativePath.contains("custom-badge") || $0.relativePath.contains("-*-") || $0.relativePath.contains("-#-") })

        // Restore must put back exact original digit bytes while leaving all neighbours untouched.
        let restoreReport = try await engine.restore()
        XCTAssertEqual(restoreReport.fileCount, 10)
        for name in digitFilenames {
            XCTAssertEqual(try Data(contentsOf: telephonyURL.appendingPathComponent(name)), originalDigits[name])
        }
        for (url, expectedData, expectedInode) in neighbourSnapshots {
            XCTAssertEqual(try Data(contentsOf: url), expectedData)
            XCTAssertEqual(try MediaSampleFactory.inode(of: url), expectedInode)
        }

        // Also verify DialerKeypadEngine apply & restore leave neighbour files untouched.
        let phoneContainer = env.tempRoot.appendingPathComponent("PhoneContainer", isDirectory: true)
        let dialerDir = phoneContainer.appendingPathComponent("Library/Caches/TelephonyUI-10", isDirectory: true)
        try fm.createDirectory(at: dialerDir, withIntermediateDirectories: true)
        let dialerNeighbourURL = dialerDir.appendingPathComponent("unrelated-dialer.dat")
        let dialerNeighbourData = Data("dialer-neighbour".utf8)
        try dialerNeighbourData.write(to: dialerNeighbourURL)
        let dialerOrigOne = try MediaSampleFactory.makeSolidPNG(width: 80, height: 80, r: 0.2, g: 0.2, b: 0.2)
        let dialerOneMaskURL = dialerDir.appendingPathComponent("en-1---mask.png")
        try dialerOrigOne.write(to: dialerOneMaskURL)

        let dialerEngine = DialerKeypadEngine(
            backupDirectory: env.storageDirectory.appendingPathComponent("DialerBackups", isDirectory: true),
            journalStore: env.journalStore,
            blobStore: env.blobStore
        )
        let phoneRoot = MediaAuthorizedRoot(url: phoneContainer, scopeIdentifier: DialerKeypadEngine.phoneBundleIdentifier)
        let dialerNewOne = try MediaSampleFactory.makeSolidPNG(width: 120, height: 120, r: 0.8, g: 0.3, b: 0.1)
        let dialerApply = try await dialerEngine.apply(
            keys: [DialerKeyItem(keyID: .one, imageData: dialerNewOne)],
            in: phoneRoot,
            size: .small,
            customSize: nil,
            circleMask: true
        )
        XCTAssertEqual(dialerApply.updatedKeys, [.one])
        XCTAssertEqual(try Data(contentsOf: dialerNeighbourURL), dialerNeighbourData)

        _ = try await dialerEngine.restore(in: phoneRoot)
        XCTAssertEqual(try Data(contentsOf: dialerOneMaskURL), dialerOrigOne)
        XCTAssertFalse(fm.fileExists(atPath: dialerDir.appendingPathComponent("en-1---white.png").path))
        XCTAssertEqual(try Data(contentsOf: dialerNeighbourURL), dialerNeighbourData)

        // Verify PasscodeKeypadEngine mid-write rollback via injected KeypadThemeWriteCalls.
        final class WriteCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var opens = 0
            func nextOpenIndex() -> Int {
                lock.lock(); defer { lock.unlock() }
                opens += 1
                return opens
            }
        }
        let counter = WriteCounter()
        let failingWriteCalls = KeypadThemeWriteCalls(
            open: { path, flags in
                if counter.nextOpenIndex() == 3 {
                    errno = EIO
                    return -1
                }
                return Darwin.open(path, flags)
            }
        )
        let failingPasscodeEngine = PasscodeKeypadEngine(
            authorizedLibraryRoot: MediaAuthorizedRoot(url: libraryURL, scopeIdentifier: "test-library-rollback"),
            backupDirectory: env.storageDirectory.appendingPathComponent("PasscodeBackups-Rollback", isDirectory: true),
            journalStore: env.journalStore,
            blobStore: env.blobStore,
            writeCalls: failingWriteCalls
        )
        do {
            _ = try await failingPasscodeEngine.apply(digits: newDigits)
            XCTFail("Expected keypadTransactionFailed on injected 3rd write open failure")
        } catch let error as MediaCustomizationError {
            guard case .keypadTransactionFailed(_, _, let rollbackFailures) = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
            XCTAssertTrue(rollbackFailures.isEmpty)
        }
        for name in digitFilenames {
            XCTAssertEqual(try Data(contentsOf: telephonyURL.appendingPathComponent(name)), originalDigits[name])
        }
        for (url, expectedData, expectedInode) in neighbourSnapshots {
            XCTAssertEqual(try Data(contentsOf: url), expectedData)
            XCTAssertEqual(try MediaSampleFactory.inode(of: url), expectedInode)
        }
    }

    // MARK: - 5. CaptureStop

    func testCaptureStop() async throws {
        let captureDir = env.storageDirectory.appendingPathComponent("CapturedSounds", isDirectory: true)
        let store = CaptureStore(
            storageDirectory: captureDir,
            deviceID: "test-device-001"
        )

        let initialState = await store.state()
        XCTAssertEqual(initialState, .idle)

        let sessionID = await store.startSession()
        let connectingState = await store.state()
        XCTAssertEqual(connectingState, .connecting)

        // Stream live syslog lines while session is active.
        _ = await store.ingestLiveLine(
            "[com.example.chat] Adding notification request REQ-1001",
            sessionID: sessionID
        )
        let capturingState = await store.state()
        XCTAssertEqual(capturingState, .capturing)

        let emitted = await store.ingestLiveLine(
            "Play sound for notification REQ-1001: externalToneFileURL=file:///var/mobile/Containers/Data/Application/11111111-2222-3333-4444-555555555555/Library/Sounds/ding.caf",
            sessionID: sessionID
        )
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first?.bundleID, "com.example.chat")
        XCTAssertEqual(emitted.first?.filename, "ding.caf")
        XCTAssertEqual(emitted.first?.origin, .appData)
        XCTAssertEqual(emitted.first?.relativeLocation, "Library/Sounds")

        // Stop the capture session.
        await store.stopSession()
        let stoppedState = await store.state()
        XCTAssertEqual(stoppedState, .stopped)

        // Late live callbacks arriving AFTER stop must be dropped and must not mutate store or state.
        let lateAssociate = await store.ingestLiveLine(
            "[com.example.chat] Adding notification request REQ-2002",
            sessionID: sessionID
        )
        let latePlay = await store.ingestLiveChunk(
            "Play sound for notification REQ-2002: externalToneFileURL=file:///var/mobile/Containers/Data/Application/AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE/Library/Sounds/late.wav\n",
            sessionID: sessionID
        )
        XCTAssertTrue(lateAssociate.isEmpty)
        XCTAssertTrue(latePlay.isEmpty)

        let stillStopped = await store.state()
        XCTAssertEqual(stillStopped, .stopped)

        let storedAfterStop = await store.allSounds()
        XCTAssertEqual(storedAfterStop.count, 1)
        XCTAssertEqual(storedAfterStop.first?.filename, "ding.caf")
        XCTAssertFalse(storedAfterStop.contains { $0.filename == "late.wav" })

        // Verify offline log import and export/import round-trip still function while stopped.
        let offlineLog = """
        [create, [id=REQ-3003, bundle=com.example.calendar], ok]
        Play sound for notification REQ-3003:
            soundFileURL=file:///var/mobile/Containers/Shared/AppGroup/99999999-8888-7777-6666-555555555555/Library/Sounds/chime.m4a;
        """
        let importResult = try await store.importLogText(offlineLog)
        XCTAssertEqual(importResult.parsedCount, 1)
        XCTAssertEqual(importResult.changedCount, 1)
        XCTAssertEqual(importResult.changedSounds.first?.filename, "chime.m4a")
        XCTAssertEqual(importResult.changedSounds.first?.origin, .appGroup)

        let exported = try await store.exportRecordsData()
        let freshStore = CaptureStore(
            storageDirectory: env.storageDirectory.appendingPathComponent("CapturedSounds-Imported", isDirectory: true),
            deviceID: "test-device-001"
        )
        let reimport = try await freshStore.importRecordsData(exported)
        XCTAssertEqual(reimport.changedCount, 2)
        let allReimported = await freshStore.allSounds()
        XCTAssertEqual(Set(allReimported.map(\.filename)), ["ding.caf", "chime.m4a"])
    }
}
