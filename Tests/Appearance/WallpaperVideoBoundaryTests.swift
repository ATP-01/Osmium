// SPDX-License-Identifier: GPL-3.0-only
import CoreMedia
import Foundation
import XCTest
@testable import Osmium

final class WallpaperVideoBoundaryTests: XCTestCase {
    private var env: AppearanceTestEnv!

    override func setUpWithError() throws {
        try super.setUpWithError()
        env = try AppearanceTestEnv(name: "VideoBoundary")
    }

    override func tearDownWithError() throws {
        env?.cleanup()
        env = nil
        try super.tearDownWithError()
    }

    func testVideoBoundaryEnforcesDefaultTwelveSecondAndExtendedSixtySecondLimits() throws {
        let defaultBounds = WallpaperVideoBounds(ignoreTwelveSecondLimit: false)
        let extendedBounds = WallpaperVideoBounds(ignoreTwelveSecondLimit: true)

        // Non-positive, NaN, and infinite durations must always be rejected.
        for bad in [-1.0, 0.0, Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertThrowsError(try defaultBounds.validateDuration(bad))
            XCTAssertThrowsError(try extendedBounds.validateDuration(bad))
        }

        // Exact boundary at 12.0s passes default; 12.01s fails default but passes extended.
        XCTAssertNoThrow(try defaultBounds.validateDuration(12.0))
        do {
            try defaultBounds.validateDuration(12.01)
            XCTFail("Expected duration > 12s to fail under default bounds")
        } catch let error as AppearanceError {
            guard case .videoDurationOutOfBounds(_, let limit) = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
            XCTAssertEqual(limit, 12.0, accuracy: 0.001)
        }
        XCTAssertNoThrow(try extendedBounds.validateDuration(12.01))

        // Exact boundary at 60.0s passes extended; 60.01s fails even when ignoreTwelveSecondLimit is true.
        XCTAssertNoThrow(try extendedBounds.validateDuration(60.0))
        do {
            try extendedBounds.validateDuration(60.01)
            XCTFail("Expected duration > 60s to fail under extended bounds")
        } catch let error as AppearanceError {
            guard case .videoDurationOutOfBounds(_, let limit) = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
            XCTAssertEqual(limit, 60.0, accuracy: 0.001)
        }
    }

    func testVideoBoundaryEnforcesBatchCountFrameRatePixelAndFrameCountLimits() throws {
        let bounds = WallpaperVideoBounds(ignoreTwelveSecondLimit: true)

        // Batch count: 0 rejected, 1..5 accepted, 6 rejected.
        XCTAssertThrowsError(try bounds.validateBatchCount(0))
        XCTAssertNoThrow(try bounds.validateBatchCount(1))
        XCTAssertNoThrow(try bounds.validateBatchCount(5))
        do {
            try bounds.validateBatchCount(6)
            XCTFail("Expected > 5 videos to be rejected")
        } catch let error as AppearanceError {
            XCTAssertEqual(error, .videoCountLimitExceeded(limit: 5, actual: 6))
        }

        // Frame rate clamped at 30 fps; 60s @ 120fps clamps to 30fps -> 1800 frames (<= 1860 cap).
        let budget = try bounds.validateFrameBudget(duration: 60.0, sourceFrameRate: 120.0)
        XCTAssertEqual(budget.frameRate, 30.0, accuracy: 0.001)
        XCTAssertEqual(budget.expectedFrames, 1800)
        XCTAssertLessThanOrEqual(budget.expectedFrames, WallpaperVideoBounds.maxFrameCount)

        // Pixel longest edge clamped to 2796 px while preserving aspect ratio.
        let canvas = WallpaperVideoBounds.clampedCanvasSize(for: CGSize(width: 2160, height: 3840))
        XCTAssertEqual(canvas.height, 2796)
        XCTAssertEqual(canvas.width, 1573)

        // CMTime finite positive validation.
        XCTAssertNil(WallpaperVideoEngine.finitePositiveSeconds(.invalid))
        XCTAssertNil(WallpaperVideoEngine.finitePositiveSeconds(.indefinite))
        XCTAssertNil(WallpaperVideoEngine.finitePositiveSeconds(.zero))
        XCTAssertNil(WallpaperVideoEngine.finitePositiveSeconds(CMTime(seconds: -2.0, preferredTimescale: 600)))
        XCTAssertEqual(
            WallpaperVideoEngine.finitePositiveSeconds(CMTime(seconds: 4.5, preferredTimescale: 600)) ?? 0,
            4.5,
            accuracy: 0.001
        )
    }

    func testVideoDescriptorGenerationAndStaticDescriptorPipeline() async throws {
        // Set up PosterBoard store layout in temp authorized container.
        let collectionsDescriptorsDir = env.posterBoardDir
            .appendingPathComponent("Library/Application Support/PRBPosterExtensionDataStore/75/Extensions/com.apple.WallpaperKit.CollectionsPoster/descriptors", isDirectory: true)
        try FileManager.default.createDirectory(at: collectionsDescriptorsDir, withIntermediateDirectories: true)

        // 1. Real video -> VideoCAML descriptor generation + import + apply.
        let sampleVideoURL = env.tempRoot.appendingPathComponent("sample.mov")
        try await AppearanceTestEnv.makeSampleVideo(at: sampleVideoURL, frameCount: 6, fps: 10, width: 64, height: 64)

        let generatedVideoRoot = env.tempRoot.appendingPathComponent("GeneratedVideo", isDirectory: true)
        let videoDescriptor = try await WallpaperVideoEngine.makeVideoDescriptor(
            from: sampleVideoURL,
            autoReverses: true,
            bounds: WallpaperVideoBounds(ignoreTwelveSecondLimit: false),
            in: generatedVideoRoot
        )
        let camlURL = videoDescriptor
            .appendingPathComponent(EmbeddedVideoCAMLTemplate.wallpaperSubdir)
            .appendingPathComponent(EmbeddedVideoCAMLTemplate.backgroundCASubdir)
            .appendingPathComponent("main.caml")
        let camlText = try String(contentsOf: camlURL, encoding: .utf8)
        XCTAssertTrue(camlText.contains("CAKeyframeAnimation"))
        XCTAssertTrue(camlText.contains("autoreverses=\"1\""))
        XCTAssertTrue(camlText.contains("assets/0.jpg"))

        let engine = WallpaperPackageEngine(
            authorizer: env.authorizer,
            storageDirectory: env.wallpaperStorageDir,
            persistence: env.persistence
        )
        let importedVideoPacks = try await engine.importGeneratedDescriptorDirectory(
            at: generatedVideoRoot,
            name: "Sample Video Wallpaper"
        )
        XCTAssertEqual(importedVideoPacks.count, 1)
        let videoPackID = importedVideoPacks[0].id
        let applyVideoReceipt = try await engine.applyWallpaper(id: videoPackID)
        XCTAssertEqual(applyVideoReceipt.installedRelatives.count, 1)
        XCTAssertTrue(applyVideoReceipt.posterBoardRefreshed)

        // 2. Real static image -> static CollectionsPoster descriptor generation + import + apply.
        let staticPNG = try AppearanceTestEnv.makeSolidPNG(width: 120, height: 200, r: 80, g: 120, b: 210)
        let generatedStaticRoot = env.tempRoot.appendingPathComponent("GeneratedStatic", isDirectory: true)
        let staticDescriptor = try WallpaperVideoEngine.makeStaticDescriptor(
            from: staticPNG,
            in: generatedStaticRoot
        )
        let staticCAML = try String(
            contentsOf: staticDescriptor
                .appendingPathComponent(EmbeddedVideoCAMLTemplate.wallpaperSubdir)
                .appendingPathComponent(EmbeddedVideoCAMLTemplate.backgroundCASubdir)
                .appendingPathComponent("main.caml"),
            encoding: .utf8
        )
        XCTAssertTrue(staticCAML.contains("assets/0.jpg"))
        XCTAssertFalse(staticCAML.contains("CAKeyframeAnimation"))

        let packsAfterStatic = try await engine.importGeneratedDescriptorDirectory(
            at: generatedStaticRoot,
            name: "Sample Static Wallpaper"
        )
        XCTAssertEqual(packsAfterStatic.count, 2)
    }

    func testSafeZipArchiveRejectsUnsafePathsSymlinksCaseCollisionAndBadCRC() throws {
        let cases: [(String, [AppearanceTestEnv.ZipEntryInput])] = [
            ("traversal", [.init(path: "../escaped.txt", data: Data("bad".utf8))]),
            ("absolute", [.init(path: "/etc/passwd", data: Data("bad".utf8))]),
            ("backslash", [.init(path: "dir\\file.txt", data: Data("bad".utf8))]),
            ("symlink", [.init(path: "link", data: Data("/etc/passwd".utf8), externalAttributes: (0o120777 << 16))]),
            ("case-collision", [
                .init(path: "Pack/File.txt", data: Data("a".utf8)),
                .init(path: "Pack/file.txt", data: Data("b".utf8))
            ]),
            ("bad-crc", [.init(path: "Pack/data.bin", data: Data("hello".utf8), overrideCRC32: 0xDEADBEEF)])
        ]

        for (label, entries) in cases {
            let zipURL = env.tempRoot.appendingPathComponent("\(label).zip")
            try AppearanceTestEnv.makeZipArchive(entries: entries).write(to: zipURL, options: .atomic)
            let dest = env.tempRoot.appendingPathComponent("extract-\(label)", isDirectory: true)
            XCTAssertThrowsError(try SafeZipArchive.extract(zipURL, into: dest), "Archive '\(label)' must be rejected")
            XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path), "Rejected archive '\(label)' left files behind")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.tempRoot.appendingPathComponent("escaped.txt").path))
    }
}
