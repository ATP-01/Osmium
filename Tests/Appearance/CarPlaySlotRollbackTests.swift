// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest
@testable import Osmium

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

final class CarPlaySlotRollbackTests: XCTestCase {
    private var env: AppearanceTestEnv!

    override func setUpWithError() throws {
        try super.setUpWithError()
        env = try AppearanceTestEnv(name: "SlotRollback")
    }

    override func tearDownWithError() throws {
        env?.cleanup()
        env = nil
        try super.tearDownWithError()
    }

    func testSlotRollbackOnMidBatchFailureRestoresAllEarlierSlots() async throws {
        let slotNames = [
            "CARWallpaperBlue-Dark.cpbitmap",
            "CARWallpaperBlue-Light.cpbitmap",
            "CARWallpaperRed-Dark.cpbitmap"
        ]
        var originals: [String: Data] = [:]
        for (idx, name) in slotNames.enumerated() {
            let buf = try CPBitmapTemplate.makeBuffer(
                width: 48 + idx * 16,
                height: 32,
                metadata: ["slotIndex": idx],
                fillBytePattern: (UInt8(10 + idx * 20), 0x30, 0x50, 0xFF)
            )
            originals[name] = buf
            try buf.write(to: env.carPlayCacheDir.appendingPathComponent(name), options: .atomic)
        }

        let newPhotoPNG = try AppearanceTestEnv.makeSolidPNG(width: 96, height: 64, r: 220, g: 40, b: 80)

        let engine = CarPlaySlotEngine(
            authorizer: env.authorizer,
            storageDirectory: env.carPlayStorageDir,
            persistence: env.persistence,
            useSystemCodec: false,
            beforeSlotWriteHook: { fileName, index in
                // Interrupt on the 3rd slot after slots 0 and 1 have already been written & verified on disk.
                if index == 2 {
                    throw AppearanceError.ioFailed("Simulated interruption before writing \(fileName)")
                }
            }
        )

        do {
            _ = try await engine.apply(imageData: newPhotoPNG, to: .all, order: .bgra)
            XCTFail("Expected mid-batch failure on slot 2")
        } catch let error as AppearanceError {
            guard case .ioFailed(let detail) = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
            XCTAssertTrue(detail.contains("CARWallpaperRed-Dark.cpbitmap"))
        }

        // EVERY slot (0, 1, and 2) must hold its exact original bytes after reverse rollback.
        for name in slotNames {
            let diskData = try Data(contentsOf: env.carPlayCacheDir.appendingPathComponent(name), options: .uncached)
            XCTAssertEqual(diskData, originals[name], "Slot \(name) was not rolled back to exact original bytes")
        }

        // All Osmium journals for the interrupted batch must be cleanly finalized as .failed (no incomplete .writing).
        let incomplete = try await env.journalStore.incompleteJournals()
        XCTAssertTrue(incomplete.isEmpty)
        let allJournals = try await env.journalStore.allJournals()
        XCTAssertEqual(allJournals.count, 3)
        XCTAssertTrue(allJournals.allSatisfy { $0.phase == .failed && !$0.needsManualResolution })
    }

    func testSlotRollbackDoesNotClobberExternalModificationAndBlocksJournal() async throws {
        let slot0 = "CARWallpaperAlpha-Dark.cpbitmap"
        let slot1 = "CARWallpaperBeta-Dark.cpbitmap"

        let orig0 = try CPBitmapTemplate.makeBuffer(width: 32, height: 32, fillBytePattern: (0x11, 0x22, 0x33, 0xFF))
        let orig1 = try CPBitmapTemplate.makeBuffer(width: 32, height: 32, fillBytePattern: (0x44, 0x55, 0x66, 0xFF))
        let externalEdit0 = try CPBitmapTemplate.makeBuffer(width: 32, height: 32, fillBytePattern: (0xFE, 0xDC, 0xBA, 0xFF))

        let slot0URL = env.carPlayCacheDir.appendingPathComponent(slot0)
        let slot1URL = env.carPlayCacheDir.appendingPathComponent(slot1)
        try orig0.write(to: slot0URL, options: .atomic)
        try orig1.write(to: slot1URL, options: .atomic)

        let photoPNG = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 10, g: 200, b: 120)

        let engine = CarPlaySlotEngine(
            authorizer: env.authorizer,
            storageDirectory: env.carPlayStorageDir,
            persistence: env.persistence,
            useSystemCodec: false,
            beforeSlotWriteHook: { _, index in
                if index == 1 {
                    // Simulate another process externally modifying slot 0 before slot 1 fails!
                    try externalEdit0.write(to: slot0URL, options: .atomic)
                    throw AppearanceError.ioFailed("Simulated interruption at slot 1")
                }
            }
        )

        do {
            _ = try await engine.apply(imageData: photoPNG, to: .all, order: .bgra)
            XCTFail("Expected slotRollbackFailed due to external modification on slot 0")
        } catch let error as AppearanceError {
            guard case .slotRollbackFailed(let failedSlot, _, _) = error else {
                XCTFail("Expected slotRollbackFailed, got \(error)")
                return
            }
            XCTAssertEqual(failedSlot, slot0)
        }

        // External modification on slot 0 MUST be preserved (never clobbered by rollback).
        XCTAssertEqual(try Data(contentsOf: slot0URL, options: .uncached), externalEdit0)
        // Slot 1 never changed from original.
        XCTAssertEqual(try Data(contentsOf: slot1URL, options: .uncached), orig1)

        // Slot 0's journal must be flagged for manual resolution.
        let blocked = try await env.journalStore.blockedJournals()
        XCTAssertEqual(blocked.count, 1)
        XCTAssertEqual(blocked.first?.relativePath, slot0)
        XCTAssertEqual(blocked.first?.recoveryDiagnosis, .externalModification)
    }

    func testRenderPreviewDoesNotMutateDiskAndDarkOnlyApplyVerifiesGeometry() async throws {
        let darkName = "CARWallpaperCanvas-Dark.cpbitmap"
        let lightName = "CARWallpaperCanvas-Light.cpbitmap"
        let origDark = try CPBitmapTemplate.makeBuffer(width: 64, height: 48, fillBytePattern: (0x05, 0x05, 0x05, 0xFF))
        let origLight = try CPBitmapTemplate.makeBuffer(width: 64, height: 48, fillBytePattern: (0xF0, 0xF0, 0xF0, 0xFF))

        let darkURL = env.carPlayCacheDir.appendingPathComponent(darkName)
        let lightURL = env.carPlayCacheDir.appendingPathComponent(lightName)
        try origDark.write(to: darkURL, options: .atomic)
        try origLight.write(to: lightURL, options: .atomic)

        let photoPNG = try AppearanceTestEnv.makeSolidPNG(width: 128, height: 96, r: 30, g: 140, b: 250)
        let engine = CarPlaySlotEngine(
            authorizer: env.authorizer,
            storageDirectory: env.carPlayStorageDir,
            persistence: env.persistence,
            useSystemCodec: false
        )

        // Preview-only call must return valid PNG bytes without touching disk or journals.
        let previewPNG = try await engine.renderPreviewPNG(imageData: photoPNG, for: darkName, order: .rgba)
        XCTAssertTrue(previewPNG.starts(with: Data([0x89, 0x50, 0x4E, 0x47])))
        XCTAssertEqual(try Data(contentsOf: darkURL), origDark)
        XCTAssertEqual(try Data(contentsOf: lightURL), origLight)
        let journalsBeforeApply = try await env.journalStore.allJournals()
        XCTAssertTrue(journalsBeforeApply.isEmpty)

        // Apply to .darkOnly -> only dark slot updates; light slot stays byte-for-byte original.
        let receipt = try await engine.apply(imageData: photoPNG, to: .darkOnly, order: .rgba)
        XCTAssertEqual(receipt.appliedSlots.count, 1)
        XCTAssertEqual(receipt.appliedSlots[0].fileName, darkName)
        XCTAssertEqual(receipt.appliedSlots[0].width, 64)
        XCTAssertEqual(receipt.appliedSlots[0].height, 48)

        let updatedDark = try Data(contentsOf: darkURL, options: .uncached)
        XCTAssertNotEqual(updatedDark, origDark)
        XCTAssertTrue(CPBitmapTemplate.hasCPBitmapSignature(updatedDark))
        XCTAssertEqual(CPBitmapTemplate.pixelSize(updatedDark), CGSize(width: 64, height: 48))
        XCTAssertEqual(try Data(contentsOf: lightURL, options: .uncached), origLight)

        let slots = try await engine.listSlots()
        let darkSlot = try XCTUnwrap(slots.first { $0.fileName == darkName })
        let lightSlot = try XCTUnwrap(slots.first { $0.fileName == lightName })
        XCTAssertTrue(darkSlot.hasBackup)
        XCTAssertFalse(lightSlot.hasBackup)
    }

    /// 0.3.3: never-used CarPlay (cache folder absent) is a normal
    /// empty state, not an error.
    func testListSlotsMissingCacheFolderReturnsEmpty() async throws {
        try FileManager.default.removeItem(at: env.carPlayCacheDir)
        let engine = CarPlaySlotEngine(
            authorizer: env.authorizer,
            storageDirectory: env.carPlayStorageDir,
            persistence: env.persistence,
            useSystemCodec: false
        )
        let slots = try await engine.listSlots()
        XCTAssertTrue(slots.isEmpty)

        // Only listing treats absence as empty; reading a slot
        // still fails honestly instead of faking success.
        do {
            _ = try await engine.renderPreviewPNG(
                imageData: Data([0x89, 0x50, 0x4E, 0x47]),
                // Must be a pattern-valid slot name
                // (CARWallpaper<Name>-(Dark|Light).cpbitmap): an
                // invalid name correctly throws unsafePath before
                // the cache lookup ever happens (CI run2).
                for: "CARWallpaperCanvas-Dark.cpbitmap")
            XCTFail("Preview of a missing cache must throw")
        } catch AppearanceError.carPlayCacheNotFound {
            // expected
        }
    }
}
