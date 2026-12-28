import Foundation
import XCTest
@testable import Osmium

final class GestaltRestoreOriginalTests: XCTestCase {
    private func snapshot(
        originals: [String: OriginalPlistEntry],
        cachedOptionsOriginal: CachedOptionsOriginal? = nil,
        wapiOriginal: WAPIOriginal? = nil
    ) -> GestaltDocumentSnapshot {
        GestaltDocumentSnapshot(
            data: Data(), source: .device, name: "test",
            generation: GestaltCacheGeneration(
                cacheUUID: nil, cacheVersion: nil, cacheDataByteCount: nil),
            originals: originals,
            cachedOptionsOriginal: cachedOptionsOriginal,
            wapiOriginal: wapiOriginal)
    }

    private func assertMissingBaseline(
        _ expression: @autoclosure () throws -> GestaltDocument,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            guard case SystemTweaksError.missingOriginalBaseline = error else {
                return XCTFail(
                    "expected missingOriginalBaseline, got \(error)",
                    file: file, line: line)
            }
        }
    }

    func testRegionRestoreCoversLegacyKey() throws {
        let doc = try GestaltDocument(root: ["CacheExtra": [
            GestaltKeys.regionInfo: "LL/A",
            GestaltKeys.legacyRegionInfo: "LL/A",
            GestaltKeys.regionCode: "LL",
        ]])
        let patch = CapabilityPatch(restoreOriginalKeys: [
            GestaltKeys.regionInfo, GestaltKeys.legacyRegionInfo,
            GestaltKeys.regionCode,
        ])
        let edited = try doc.applying(patch: patch, snapshot: snapshot(originals: [
            GestaltKeys.regionInfo: try OriginalPlistEntry(rawValue: "CH/A"),
            GestaltKeys.legacyRegionInfo: try OriginalPlistEntry(rawValue: "CH/A"),
            GestaltKeys.regionCode: try OriginalPlistEntry(rawValue: "CH"),
        ]))
        XCTAssertEqual(edited.extra[GestaltKeys.regionInfo] as? String, "CH/A")
        XCTAssertEqual(edited.extra[GestaltKeys.legacyRegionInfo] as? String, "CH/A")
        XCTAssertEqual(edited.extra[GestaltKeys.regionCode] as? String, "CH")
    }

    func testDynamicIslandRestoreKeepsUnrelatedArtwork() throws {
        // Patch path (Dynamic Island layout restore-original):
        // subtype only, unrelated artwork edits survive. The
        // explicit by-key repository restore is whole-dict —
        // see testRepositoryRestoreArtworkWholeDictAbsentCases.
        let doc = try GestaltDocument(root: ["CacheExtra": [
            GestaltKeys.artwork: [
                GestaltKeys.artworkDeviceSubType: 2556,
                GestaltKeys.artworkProductDescription: "Edited Name",
            ],
            GestaltKeys.dynamicIslandCapability: true,
        ]])
        let patch = CapabilityPatch(restoreOriginalKeys: [
            GestaltKeys.artwork, GestaltKeys.dynamicIslandCapability,
        ])
        let edited = try doc.applying(patch: patch, snapshot: snapshot(originals: [
            GestaltKeys.artwork: try OriginalPlistEntry(rawValue: [
                GestaltKeys.artworkDeviceSubType: 2436,
                GestaltKeys.artworkProductDescription: "Original Name",
            ]),
            GestaltKeys.dynamicIslandCapability:
                try OriginalPlistEntry(rawValue: false),
        ]))
        let artwork = try XCTUnwrap(
            edited.extra[GestaltKeys.artwork] as? [String: Any])
        XCTAssertEqual(
            (artwork[GestaltKeys.artworkDeviceSubType] as? NSNumber)?.intValue,
            2436)
        XCTAssertEqual(
            artwork[GestaltKeys.artworkProductDescription] as? String,
            "Edited Name")
        XCTAssertEqual(
            edited.extra[GestaltKeys.dynamicIslandCapability] as? Bool, false)
    }

    func testRestoreKeysWithoutBaselineThrowInsteadOfKeepingCurrent() throws {
        let doc = try GestaltDocument(root: ["CacheExtra": [
            GestaltKeys.regionInfo: "LL/A",
            GestaltKeys.regionCode: "LL",
        ]])
        // No baseline at all: the current value is not the original.
        assertMissingBaseline(try doc.applying(
            patch: CapabilityPatch(restoreOriginalKeys: [GestaltKeys.regionCode]),
            snapshot: snapshot(originals: [:])))
        // Partial (legacy) baseline: the pinned key restores, the
        // unpinned present key still throws instead of skipping.
        assertMissingBaseline(try doc.applying(
            patch: CapabilityPatch(restoreOriginalKeys: [
                GestaltKeys.regionInfo, GestaltKeys.regionCode,
            ]),
            snapshot: snapshot(originals: [
                GestaltKeys.regionCode:
                    try OriginalPlistEntry(rawValue: "CH"),
            ])))
    }

    func testRestoreKeysMissingBaselineAbsentKeyAllowed() throws {
        // Migration allowance: legacyRegionInfo was never pinned
        // and is currently absent, so restoring it to absent is
        // honest; the pinned keys restore normally.
        let doc = try GestaltDocument(root: ["CacheExtra": [
            GestaltKeys.regionInfo: "LL/A",
            GestaltKeys.regionCode: "LL",
        ]])
        let edited = try doc.applying(
            patch: CapabilityPatch(restoreOriginalKeys: [
                GestaltKeys.regionInfo, GestaltKeys.legacyRegionInfo,
                GestaltKeys.regionCode,
            ]),
            snapshot: snapshot(originals: [
                GestaltKeys.regionInfo:
                    try OriginalPlistEntry(rawValue: "CH/A"),
                GestaltKeys.regionCode:
                    try OriginalPlistEntry(rawValue: "CH"),
            ]))
        XCTAssertEqual(edited.extra[GestaltKeys.regionInfo] as? String, "CH/A")
        XCTAssertNil(edited.extra[GestaltKeys.legacyRegionInfo])
        XCTAssertEqual(edited.extra[GestaltKeys.regionCode] as? String, "CH")
    }

    func testCapabilityDisableWithoutBaselineThrows() throws {
        let aod = try XCTUnwrap(CapabilityDescriptor.descriptor(id: "aod"))
        var extra: [String: Any] = [:]
        for key in aod.keys { extra[key] = 1 }
        let doc = try GestaltDocument(root: ["CacheExtra": extra])
        assertMissingBaseline(try doc.applying(
            patch: CapabilityPatch(capabilityChoices: ["aod": .disable]),
            snapshot: snapshot(originals: [:])))
        // Same choice with the keys absent and no baseline is the
        // migration allowance: disable restores to absent (no-op).
        let untouched = try GestaltDocument(root: ["CacheExtra": [:]])
        let edited = try untouched.applying(
            patch: CapabilityPatch(capabilityChoices: ["aod": .disable]),
            snapshot: snapshot(originals: [:]))
        XCTAssertTrue(edited.extra.isEmpty)
    }

    func testDynamicIslandDisableWithoutArtworkBaselineThrows() throws {
        let doc = try GestaltDocument(root: ["CacheExtra": [
            GestaltKeys.artwork: [GestaltKeys.artworkDeviceSubType: 2556],
            GestaltKeys.dynamicIslandCapability: true,
        ]])
        // Capability baseline exists, artwork baseline does not:
        // the layout half of the restore cannot be fabricated.
        assertMissingBaseline(try doc.applying(
            patch: CapabilityPatch(
                capabilityChoices: ["dynamicIsland": .disable]),
            snapshot: snapshot(originals: [
                GestaltKeys.dynamicIslandCapability:
                    try OriginalPlistEntry(rawValue: false),
            ])))
    }

    func testDynamicIslandRestoreRebuildsMissingArtwork() throws {
        let doc = try GestaltDocument(root: ["CacheExtra": [
            GestaltKeys.dynamicIslandCapability: true,
        ]])
        let edited = try doc.applying(
            patch: CapabilityPatch(restoreOriginalKeys: [
                GestaltKeys.artwork, GestaltKeys.dynamicIslandCapability,
            ]),
            snapshot: snapshot(originals: [
                GestaltKeys.artwork: try OriginalPlistEntry(rawValue: [
                    GestaltKeys.artworkDeviceSubType: 2436,
                    GestaltKeys.artworkProductDescription: "Original Name",
                ]),
                GestaltKeys.dynamicIslandCapability:
                    try OriginalPlistEntry(rawValue: false),
            ]))
        let artwork = try XCTUnwrap(
            edited.extra[GestaltKeys.artwork] as? [String: Any])
        XCTAssertEqual(
            (artwork[GestaltKeys.artworkDeviceSubType] as? NSNumber)?.intValue,
            2436)
        XCTAssertEqual(
            artwork[GestaltKeys.artworkProductDescription] as? String,
            "Original Name")
    }

    func testDynamicIslandRestoreMalformedArtworkThrows() throws {
        let doc = try GestaltDocument(root: ["CacheExtra": [
            GestaltKeys.artwork: "not-a-dictionary",
            GestaltKeys.dynamicIslandCapability: true,
        ]])
        XCTAssertThrowsError(try doc.applying(
            patch: CapabilityPatch(restoreOriginalKeys: [GestaltKeys.artwork]),
            snapshot: snapshot(originals: [
                GestaltKeys.artwork: try OriginalPlistEntry(rawValue: [
                    GestaltKeys.artworkDeviceSubType: 2436,
                ]),
            ]))) { error in
            guard case SystemTweaksError.invalidPlist = error else {
                return XCTFail("expected invalidPlist, got \(error)")
            }
        }
    }

    /// Document matching the verified 720-slot cache layout,
    /// FaceTime audio enabled (green-tea off, not-green-tea on)
    /// and WAPI on.
    private func cacheDocument() throws -> GestaltDocument {
        let layout = MobileGestaltCacheLayout.originalProfile
        var data = Data(repeating: 0, count: layout.byteCount)
        data[layout.notGreenTeaOffset] = 1
        data[layout.wapiOffset!] = 1
        for index in [layout.greenTeaIndex, layout.notGreenTeaIndex,
                      layout.wapiIndex!] {
            data[layout.validityOffset(for: index)] = 1
        }
        return try GestaltDocument(root: [
            "CacheExtra": [:],
            "CacheUUID": layout.uuid,
            "CacheVersion": "test-build",
            "CacheData": data,
        ])
    }

    func testCacheRestoreWithoutBaselineThrows() throws {
        let doc = try cacheDocument()
        assertMissingBaseline(try doc.applying(
            patch: CapabilityPatch(cacheOptionChoice: .restoreOriginal),
            snapshot: snapshot(originals: [:])))
        assertMissingBaseline(try doc.applying(
            patch: CapabilityPatch(wapiChoice: .restoreOriginal),
            snapshot: snapshot(originals: [:])))
    }

    func testCacheRestoreWithBaselineRestores() throws {
        let doc = try cacheDocument()
        let layout = MobileGestaltCacheLayout.originalProfile
        let edited = try doc.applying(
            patch: CapabilityPatch(
                cacheOptionChoice: .restoreOriginal,
                wapiChoice: .restoreOriginal),
            snapshot: snapshot(
                originals: [:],
                cachedOptionsOriginal: CachedOptionsOriginal(
                    productType: "", build: "test-build",
                    layoutUUID: layout.uuid, flags: .restricted),
                wapiOriginal: WAPIOriginal(
                    layoutUUID: layout.uuid, enabled: false)))
        XCTAssertEqual(
            try DeviceCacheOptions.flags(in: edited), .restricted)
        XCTAssertEqual(try DeviceCacheOptions.wapi(in: edited), false)
    }

    // MARK: - Repository: group pinning, migration, ledger rollback

    private struct RepositoryFixture {
        let root: URL
        let deviceURL: URL
        let storage: URL
        let repository: GestaltRepository
    }

    private func makeRepository(
        extra: [String: Any],
        ledger: [String: Any]? = nil,
        writeOverride: (@Sendable (URL, Data?) throws -> Void)? = nil
    ) throws -> RepositoryFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-gestalt-\(UUID().uuidString)")
        let storage = root.appendingPathComponent("storage", isDirectory: true)
        try FileManager.default.createDirectory(
            at: storage, withIntermediateDirectories: true)
        let deviceURL = root.appendingPathComponent("MobileGestalt.plist")
        let doc = try GestaltDocument(root: [
            "CacheExtra": extra,
            "CacheUUID": "11111111-2222-3333-4444-555555555555",
            "CacheVersion": "test-build",
            "CacheData": Data(repeating: 0, count: 16),
        ])
        try doc.encoded().write(to: deviceURL)
        if let ledger {
            let data = try PropertyListSerialization.data(
                fromPropertyList: ledger, format: .binary, options: 0)
            try data.write(
                to: storage.appendingPathComponent("OriginalValues.plist"))
        }
        let context = try SystemTweaksTransactionContext.makeDefault(
            rootDirectory: root.appendingPathComponent("state", isDirectory: true))
        let repository = GestaltRepository(
            deviceURL: deviceURL,
            storageDirectory: storage,
            deviceID: "test-device",
            executor: AuthorizedFileTransactionExecutor(
                context: context, lease: .direct,
                writeOverride: writeOverride))
        return RepositoryFixture(
            root: root, deviceURL: deviceURL,
            storage: storage, repository: repository)
    }

    private var regionExtra: [String: Any] {
        [
            GestaltKeys.regionInfo: "CH/A",
            GestaltKeys.legacyRegionInfo: "CH/A",
            GestaltKeys.regionCode: "CH",
        ]
    }

    func testFirstRegionEditPinsFullGroupBaseline() async throws {
        let fixture = try makeRepository(extra: regionExtra)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let loaded = try await fixture.repository.loadDevice()
        // Code-only edit: sales keys do not change, but their
        // baselines must pin alongside the code's.
        let edited = try await fixture.repository.applyPatch(
            CapabilityPatch(region: .codeOnly("LL")), expected: loaded)
        XCTAssertEqual(
            edited.originals[GestaltKeys.regionInfo],
            try OriginalPlistEntry(rawValue: "CH/A"))
        XCTAssertEqual(
            edited.originals[GestaltKeys.legacyRegionInfo],
            try OriginalPlistEntry(rawValue: "CH/A"))
        XCTAssertEqual(
            edited.originals[GestaltKeys.regionCode],
            try OriginalPlistEntry(rawValue: "CH"))
        let restored = try await fixture.repository.restoreOriginalKeys(
            [GestaltKeys.regionInfo, GestaltKeys.legacyRegionInfo,
             GestaltKeys.regionCode],
            expected: edited)
        let restoredDoc = try GestaltDocument(data: restored.data)
        XCTAssertEqual(
            restoredDoc.extra[GestaltKeys.regionCode] as? String, "CH")
    }

    func testPartialLegacyBaselineIsNotFabricatedAndRestoreThrows() async throws {
        // Legacy ledger: only the region code was pinned (the
        // sales keys hold edited values with no baseline).
        var extra = regionExtra
        extra[GestaltKeys.regionInfo] = "LL/A"
        extra[GestaltKeys.legacyRegionInfo] = "LL/A"
        extra[GestaltKeys.regionCode] = "LL"
        let fixture = try makeRepository(extra: extra, ledger: [
            "version": 1,
            "cacheHistoryRecovered": true,
            "deviceID": "test-device",
            "identity": [String: String](),
            "values": [
                GestaltKeys.regionCode: ["exists": true, "value": "CH"],
            ],
        ])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let loaded = try await fixture.repository.loadDevice()
        do {
            _ = try await fixture.repository.restoreOriginalKeys(
                [GestaltKeys.regionInfo], expected: loaded)
            XCTFail("restore without baseline must throw")
        } catch SystemTweaksError.missingOriginalBaseline {
            // Expected.
        }
        // A further region edit must not pin the edited sales
        // values as "originals" now.
        let edited = try await fixture.repository.applyPatch(
            CapabilityPatch(region: .codeOnly("JP")), expected: loaded)
        XCTAssertNil(edited.originals[GestaltKeys.regionInfo])
        XCTAssertNil(edited.originals[GestaltKeys.legacyRegionInfo])
        XCTAssertEqual(
            edited.originals[GestaltKeys.regionCode],
            try OriginalPlistEntry(rawValue: "CH"))
    }

    func testArtworkOnlyBaselineDoesNotTaintCapabilityPinning() async throws {
        // Legacy ledger: only artwork was pinned (a model-name
        // edit, which never touches the capability). The first
        // Dynamic Island edit must pin the capability's current
        // pre-edit value instead of leaving restore to throw —
        // both when the edit flips it and when it was already
        // true and does not change.
        for capability in [nil, true] as [Bool?] {
            var extra: [String: Any] = [
                GestaltKeys.artwork: [
                    GestaltKeys.artworkDeviceSubType: 2436,
                    GestaltKeys.artworkProductDescription: "Edited Name",
                ],
            ]
            if let capability {
                extra[GestaltKeys.dynamicIslandCapability] = capability
            }
            let fixture = try makeRepository(extra: extra, ledger: [
                "version": 1,
                "cacheHistoryRecovered": true,
                "deviceID": "test-device",
                "identity": [String: String](),
                "values": [
                    GestaltKeys.artwork: [
                        "exists": true,
                        "value": [
                            GestaltKeys.artworkDeviceSubType: 2436,
                            GestaltKeys.artworkProductDescription:
                                "Original Name",
                        ],
                    ],
                ],
            ])
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let loaded = try await fixture.repository.loadDevice()
            let edited = try await fixture.repository.applyPatch(
                CapabilityPatch(dynamicIslandSubtype: .iPhone14Pro),
                expected: loaded)
            XCTAssertEqual(
                edited.originals[GestaltKeys.dynamicIslandCapability],
                try OriginalPlistEntry(rawValue: capability))
            XCTAssertEqual(
                edited.originals[GestaltKeys.artwork],
                try OriginalPlistEntry(rawValue: [
                    GestaltKeys.artworkDeviceSubType: 2436,
                    GestaltKeys.artworkProductDescription: "Original Name",
                ]))
            // And the pair now restores by key: the whole
            // recorded artwork dict back (subtype and name),
            // capability back to its pinned pre-edit value.
            let restored = try await fixture.repository
                .restoreOriginalKeys(
                    [GestaltKeys.artwork,
                     GestaltKeys.dynamicIslandCapability],
                    expected: edited)
            let restoredDoc = try GestaltDocument(data: restored.data)
            let artwork = try XCTUnwrap(
                restoredDoc.extra[GestaltKeys.artwork]
                    as? [String: Any])
            XCTAssertEqual(
                (artwork[GestaltKeys.artworkDeviceSubType]
                    as? NSNumber)?.intValue,
                2436)
            XCTAssertEqual(
                artwork[GestaltKeys.artworkProductDescription]
                    as? String,
                "Original Name")
            XCTAssertEqual(
                restoredDoc.extra[GestaltKeys.dynamicIslandCapability]
                    as? Bool,
                capability)
        }
    }

    func testRepositoryRestoreArtworkWholeDictAbsentCases()
        async throws
    {
        // Explicit by-key repository restore is whole-dict:
        // the history toggle for the artwork row shows the
        // recorded dict (or its absence) as the restore
        // value, so restoring it must land exactly that —
        // unlike the patch Dynamic Island path, which is
        // subtype-only and preserves unrelated artwork
        // edits (testDynamicIslandRestoreKeepsUnrelatedArtwork).
        func restore(
            extra: [String: Any],
            artworkLedger: [String: Any]?
        ) async throws -> GestaltDocument {
            var values: [String: Any] = [
                GestaltKeys.dynamicIslandCapability: [
                    "exists": true, "value": false,
                ],
            ]
            if let artworkLedger {
                values[GestaltKeys.artwork] = artworkLedger
            }
            let fixture = try self.makeRepository(
                extra: extra,
                ledger: [
                    "version": 1,
                    "cacheHistoryRecovered": true,
                    "deviceID": "test-device",
                    "identity": [String: String](),
                    "values": values,
                ])
            defer {
                try? FileManager.default.removeItem(
                    at: fixture.root)
            }
            let loaded = try await fixture.repository
                .loadDevice()
            let restored = try await fixture.repository
                .restoreOriginalKeys(
                    [GestaltKeys.artwork,
                     GestaltKeys.dynamicIslandCapability],
                    expected: loaded)
            return try GestaltDocument(data: restored.data)
        }
        func artwork(
            _ doc: GestaltDocument
        ) -> [String: Any]? {
            doc.extra[GestaltKeys.artwork] as? [String: Any]
        }
        let editedArtwork: [String: Any] = [
            GestaltKeys.artworkDeviceSubType: 2556,
            GestaltKeys.artworkProductDescription:
                "Edited Name",
        ]

        // Recorded absent: the whole dict goes, edited
        // name included — that is the recorded value the
        // by-key toggle promised to restore.
        var doc = try await restore(
            extra: [
                GestaltKeys.artwork: editedArtwork,
                GestaltKeys.dynamicIslandCapability: true,
            ],
            artworkLedger: ["exists": false])
        XCTAssertNil(doc.extra[GestaltKeys.artwork])
        XCTAssertEqual(
            doc.extra[GestaltKeys.dynamicIslandCapability]
                as? Bool,
            false)

        // Recorded dict: subtype and name both return to
        // the recorded values, edited ones gone.
        doc = try await restore(
            extra: [
                GestaltKeys.artwork: editedArtwork,
                GestaltKeys.dynamicIslandCapability: true,
            ],
            artworkLedger: [
                "exists": true,
                "value": [
                    GestaltKeys.artworkDeviceSubType: 2436,
                    GestaltKeys.artworkProductDescription:
                        "Original Name",
                ],
            ])
        XCTAssertEqual(
            (artwork(doc)?[GestaltKeys.artworkDeviceSubType]
                as? NSNumber)?.intValue,
            2436)
        XCTAssertEqual(
            artwork(doc)?[
                GestaltKeys.artworkProductDescription]
                as? String,
            "Original Name")

        // Recorded absent and subtype was the only field:
        // the dict itself goes.
        doc = try await restore(
            extra: [
                GestaltKeys.artwork: [
                    GestaltKeys.artworkDeviceSubType: 2556,
                ],
                GestaltKeys.dynamicIslandCapability: true,
            ],
            artworkLedger: ["exists": false])
        XCTAssertNil(doc.extra[GestaltKeys.artwork])

        // Recorded dict without a subtype: exactly that
        // dict — subtype gone, recorded name back.
        doc = try await restore(
            extra: [
                GestaltKeys.artwork: editedArtwork,
                GestaltKeys.dynamicIslandCapability: true,
            ],
            artworkLedger: [
                "exists": true,
                "value": [
                    GestaltKeys.artworkProductDescription:
                        "Original Name",
                ],
            ])
        XCTAssertNil(
            artwork(doc)?[GestaltKeys.artworkDeviceSubType])
        XCTAssertEqual(
            artwork(doc)?[
                GestaltKeys.artworkProductDescription]
                as? String,
            "Original Name")

        // Currently absent, recorded dict present: rebuilt
        // whole.
        doc = try await restore(
            extra: [
                GestaltKeys.dynamicIslandCapability: true,
            ],
            artworkLedger: [
                "exists": true,
                "value": [
                    GestaltKeys.artworkDeviceSubType: 2436,
                    GestaltKeys.artworkProductDescription:
                        "Original Name",
                ],
            ])
        XCTAssertEqual(
            (artwork(doc)?[GestaltKeys.artworkDeviceSubType]
                as? NSNumber)?.intValue,
            2436)
        XCTAssertEqual(
            artwork(doc)?[
                GestaltKeys.artworkProductDescription]
                as? String,
            "Original Name")

        // No artwork baseline and currently absent:
        // migration allowance, restores to absent while
        // the pinned capability restores normally.
        doc = try await restore(
            extra: [
                GestaltKeys.dynamicIslandCapability: true,
            ],
            artworkLedger: nil)
        XCTAssertNil(doc.extra[GestaltKeys.artwork])
        XCTAssertEqual(
            doc.extra[GestaltKeys.dynamicIslandCapability]
                as? Bool,
            false)
    }

    func testCommittedDataReturnsReceiptVerifiedOutputOnByteDivergence()
        throws
    {
        // An external writer re-serializes the committed
        // values to different bytes (here: XML for binary)
        // between the executor's hash verification and the
        // repository's final reread. The snapshot must carry
        // the receipt-verified output, or the caller's
        // receipt-hash check fake-fails a state that
        // semantically matches the edit.
        let edited = try GestaltDocument(root: ["CacheExtra": [
            GestaltKeys.regionCode: "LL",
            GestaltKeys.dynamicIslandCapability: true,
        ]])
        let output = try edited.encoded()
        let reread = try PropertyListSerialization.data(
            fromPropertyList: edited.root, format: .xml, options: 0)
        XCTAssertNotEqual(reread, output)
        XCTAssertTrue(
            try GestaltDocument(data: reread).matches(edited))
        func receipt(hash: String?) -> WriteReceipt {
            WriteReceipt(
                taskID: UUID(), transactionID: UUID(),
                backupVersionID: UUID(), committedVersionID: UUID(),
                verifiedExisted: true, verifiedHash: hash,
                verifiedBytes: Int64(output.count))
        }
        let verified = receipt(
            hash: TextDiffEngine.sha256Hex(output))
        let committed = GestaltRepository.committedData(
            output: output, receipt: verified,
            rereadData: reread, edited: edited)
        XCTAssertEqual(committed, output)
        XCTAssertEqual(
            committed.map { TextDiffEngine.sha256Hex($0) },
            verified.verifiedHash)
        // Receipt-verified output also stands when the
        // reread is missing entirely (lease dropped).
        XCTAssertEqual(
            GestaltRepository.committedData(
                output: output, receipt: verified,
                rereadData: nil, edited: edited),
            output)
        // A receipt that does not verify the output falls
        // back to a semantically matching reread, and to
        // nothing when the reread disagrees or is absent.
        let unverified = receipt(hash: "not-the-output-hash")
        XCTAssertEqual(
            GestaltRepository.committedData(
                output: output, receipt: unverified,
                rereadData: reread, edited: edited),
            reread)
        let diverged = try GestaltDocument(root: ["CacheExtra": [
            GestaltKeys.regionCode: "CH",
        ]]).encoded()
        XCTAssertNil(GestaltRepository.committedData(
            output: output, receipt: unverified,
            rereadData: diverged, edited: edited))
        XCTAssertNil(GestaltRepository.committedData(
            output: output, receipt: unverified,
            rereadData: nil, edited: edited))
    }

    func testLedgerRollsBackWhenExecutorCommitFails() async throws {
        // First write (the commit) fails; the executor's verified
        // rollback write succeeds. The ledger created for the
        // failed edit must not survive it.
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-gestalt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let fixture = try makeRepository(
            extra: regionExtra,
            writeOverride: { url, data in
                if !FileManager.default.fileExists(atPath: marker.path) {
                    _ = FileManager.default.createFile(
                        atPath: marker.path, contents: nil)
                    throw SystemTweaksError.ioFailed("injected write failure")
                }
                if let data {
                    try data.write(to: url)
                } else {
                    try? FileManager.default.removeItem(at: url)
                }
            })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let loaded = try await fixture.repository.loadDevice()
        let deviceBefore = try Data(contentsOf: fixture.deviceURL)
        do {
            _ = try await fixture.repository.applyPatch(
                CapabilityPatch(region: .codeOnly("LL")), expected: loaded)
            XCTFail("injected write failure must throw")
        } catch {
            // Expected.
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.storage
                .appendingPathComponent("OriginalValues.plist").path),
            "ledger for a failed commit must roll back to absent")
        XCTAssertEqual(
            try Data(contentsOf: fixture.deviceURL), deviceBefore)
    }

    func testOldEncodedPatchDecodesWithoutRestoreKeys() throws {
        let patch = CapabilityPatch()
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: JSONEncoder().encode(patch)) as? [String: Any])
        json.removeValue(forKey: "restoreOriginalKeys")
        let data = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(
            CapabilityPatch.self, from: data)
        XCTAssertTrue(decoded.restoreOriginalKeys.isEmpty)
    }
}
