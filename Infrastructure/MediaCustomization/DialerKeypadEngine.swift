// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX DialerThemerManager.swift (GPL-3.0-only,
// originally ported from Erosion / jailbreakdotparty / lunginspector, GPL-3.0).
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// UI-free engine for Phone dialer keypad artwork (`Library/Caches/TelephonyUI-10`)
/// with original backup, Osmium journaled writes, rollback, and neighbour-safe restore.
public actor DialerKeypadEngine: DialerKeypadEngineProtocol {
    public typealias WriteHook = @Sendable (String, Int) throws -> Void

    public static let telephonyRelativeFolder = "Library/Caches/TelephonyUI-10"
    public static let phoneBundleIdentifier = "com.apple.mobilephone"
    private static let maxImageBytes = 8 * 1_048_576

    private struct OriginalRecord: Codable {
        let filename: String
        let existed: Bool
        let data: Data?
        let sha256: String?
    }

    private struct BackupManifest: Codable {
        let version: Int
        let prefix: String
        let records: [OriginalRecord]
    }

    private struct PlannedWrite {
        let filename: String
        let relativePath: String
        let url: URL
        let beforeExisted: Bool
        let beforeData: Data?
        let afterExisted: Bool
        let afterData: Data?
    }

    private let backupDirectory: URL
    private let journalRecorder: MediaJournalRecorder
    private let beforeWrite: WriteHook?

    private var backupURL: URL {
        backupDirectory.appendingPathComponent("DialerOriginals.plist")
    }

    public var hasBackup: Bool {
        FileManager().fileExists(atPath: backupURL.path)
    }

    public init(
        backupDirectory: URL,
        journalStore: any JournalStoreProtocol,
        blobStore: (any BlobStoreProtocol)? = nil,
        beforeWrite: WriteHook? = nil
    ) {
        self.backupDirectory = backupDirectory.standardizedFileURL
        self.journalRecorder = MediaJournalRecorder(journalStore: journalStore, blobStore: blobStore)
        self.beforeWrite = beforeWrite
    }

    public func filePrefix(in phoneContainer: MediaAuthorizedRoot) throws -> String {
        let dir = try resolvedTelephonyDirectory(in: phoneContainer, createIfMissing: false)
        let fm = FileManager()
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return "other"
        }
        let sorted = urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for url in sorted where url.pathExtension.lowercased() == "png" {
            let parts = url.lastPathComponent.split(separator: "-").map(String.init)
            if parts.count >= 3, let first = parts.first, !first.isEmpty {
                return first
            }
        }
        return "other"
    }

    public func loadKeys(
        in phoneContainer: MediaAuthorizedRoot,
        appearance: DialerAppearanceStyle = .light,
        size: DialerKeySize = .defaultSize,
        customSize: CGSize? = nil
    ) async throws -> [DialerKeyItem] {
        let dir = try resolvedTelephonyDirectory(in: phoneContainer, createIfMissing: false)
        let prefix = try filePrefix(in: phoneContainer)
        var items: [DialerKeyItem] = []

        for key in DialerKeyID.allCases {
            let url = dir.appendingPathComponent(key.accentedFileName(prefix: prefix, appearance: appearance))
            if let data = try? readRegularFile(at: url), !data.isEmpty {
                let processed = try Self.resizePNG(
                    data,
                    size: size,
                    custom: customSize,
                    circle: false
                )
                items.append(DialerKeyItem(keyID: key, imageData: processed, originalImageData: data))
            } else {
                items.append(DialerKeyItem(keyID: key))
            }
        }
        return items
    }

    public func importThemeDirectory(
        _ directoryURL: URL,
        appearance: DialerAppearanceStyle = .light
    ) async throws -> [DialerKeyItem] {
        let fm = FileManager()
        let root = directoryURL.standardizedFileURL
        let telephonyNames: Set<String> = ["TelephonyUI-8", "TelephonyUI-9", "TelephonyUI-10"]

        func findTelephonyFolder(in directory: URL, depth: Int) -> URL? {
            guard depth <= 4 else { return nil }
            let kids = (try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            if let match = kids.first(where: { telephonyNames.contains($0.lastPathComponent) }) {
                return match
            }
            for kid in kids {
                let values = try? kid.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
                if let nested = findTelephonyFolder(in: kid, depth: depth + 1) {
                    return nested
                }
            }
            return nil
        }

        var themeRoot = root
        let top = try fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        if let match = top.first(where: { telephonyNames.contains($0.lastPathComponent) }) {
            themeRoot = match
        } else if let nested = findTelephonyFolder(in: root, depth: 0) {
            themeRoot = nested
        } else if top.count == 1,
                  (try? top[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            themeRoot = top[0]
        }

        let appearanceWanted = appearance.token
        let files = try fm.contentsOfDirectory(
            at: themeRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )

        var keyMap: [DialerKeyID: Data] = [:]
        for file in files where file.pathExtension.lowercased() == "png" {
            let split = file.lastPathComponent.split(separator: "-").map(String.init)
            guard split.count >= 2 else { continue }
            let keyNum = split[1]
            let apprName: String = {
                if split.indices.contains(3) {
                    let candidate = split[3].split(separator: ".")[0]
                    if candidate == appearanceWanted { return split[3] }
                }
                if split.indices.contains(2) {
                    let candidate = split[2].split(separator: ".")[0]
                    if candidate == appearanceWanted { return split[2] }
                }
                return ""
            }()
            guard !apprName.isEmpty else { continue }
            guard let id = DialerKeyID.allCases.first(where: {
                $0.fileNames(prefix: "x").contains { $0.contains(keyNum) && $0.contains(apprName) }
            }) else {
                continue
            }
            let data = try readRegularFile(at: file)
            _ = try Self.validatePNG(data)
            keyMap[id] = data
        }

        guard !keyMap.isEmpty else {
            throw MediaCustomizationError.keypadInvalidImages
        }

        return DialerKeyID.allCases.map { key in
            if let data = keyMap[key] {
                return DialerKeyItem(keyID: key, imageData: data, originalImageData: data)
            }
            return DialerKeyItem(keyID: key)
        }
    }

    @discardableResult
    public func apply(
        keys: [DialerKeyItem],
        in phoneContainer: MediaAuthorizedRoot,
        size: DialerKeySize = .defaultSize,
        customSize: CGSize? = nil,
        circleMask: Bool = false
    ) async throws -> DialerCommitReport {
        let activeKeys = keys.filter { !$0.imageData.isEmpty }
        guard !activeKeys.isEmpty else {
            throw MediaCustomizationError.dialerNoKeysSelected
        }

        let dir = try resolvedTelephonyDirectory(in: phoneContainer, createIfMissing: true)
        let prefix = try filePrefix(in: phoneContainer)

        var plans: [PlannedWrite] = []
        for item in activeKeys {
            let rendered = try Self.resizePNG(
                item.imageData,
                size: size,
                custom: customSize,
                circle: circleMask
            )
            for filename in item.keyID.fileNames(prefix: prefix) {
                let targetURL = try safeChildURL(filename, in: dir)
                let beforeData = try readOptionalRegularFile(at: targetURL)
                plans.append(
                    PlannedWrite(
                        filename: filename,
                        relativePath: Self.telephonyRelativeFolder + "/" + filename,
                        url: targetURL,
                        beforeExisted: beforeData != nil,
                        beforeData: beforeData,
                        afterExisted: true,
                        afterData: rendered
                    )
                )
            }
        }

        try preserveOriginals(prefix: prefix, plans: plans)
        let receipt = try await executePlans(plans, scope: phoneContainer.scopeIdentifier)

        return DialerCommitReport(
            updatedKeys: activeKeys.map(\.keyID),
            fileCount: plans.count,
            prefix: prefix,
            receipt: receipt
        )
    }

    @discardableResult
    public func restore(in phoneContainer: MediaAuthorizedRoot) async throws -> DialerCommitReport {
        guard let manifest = try loadBackup() else {
            throw MediaCustomizationError.keypadNoBackup
        }
        let dir = try resolvedTelephonyDirectory(in: phoneContainer, createIfMissing: false)

        var plans: [PlannedWrite] = []
        for record in manifest.records {
            let targetURL = try safeChildURL(record.filename, in: dir)
            let currentData = try readOptionalRegularFile(at: targetURL)
            if record.existed {
                guard let originalData = record.data else {
                    throw MediaCustomizationError.keypadBackupFailed(record.filename)
                }
                if currentData != originalData {
                    plans.append(
                        PlannedWrite(
                            filename: record.filename,
                            relativePath: Self.telephonyRelativeFolder + "/" + record.filename,
                            url: targetURL,
                            beforeExisted: currentData != nil,
                            beforeData: currentData,
                            afterExisted: true,
                            afterData: originalData
                        )
                    )
                }
            } else if currentData != nil {
                plans.append(
                    PlannedWrite(
                        filename: record.filename,
                        relativePath: Self.telephonyRelativeFolder + "/" + record.filename,
                        url: targetURL,
                        beforeExisted: true,
                        beforeData: currentData,
                        afterExisted: false,
                        afterData: nil
                    )
                )
            }
        }

        let receipt = try await executePlans(plans, scope: phoneContainer.scopeIdentifier)
        return DialerCommitReport(
            updatedKeys: DialerKeyID.allCases,
            fileCount: plans.count,
            prefix: manifest.prefix,
            receipt: receipt
        )
    }

    // MARK: - Resizing & Masking (Pure CoreGraphics)

    public static func resizePNG(
        _ data: Data,
        size: DialerKeySize,
        custom: CGSize? = nil,
        circle: Bool = false
    ) throws -> Data {
        let image = try validatePNG(data)
        let isDefault = (size == .defaultSize)
        var width = isDefault ? CGFloat(image.width) : (custom?.width ?? size.dimension)
        var height = isDefault ? CGFloat(image.height) : (custom?.height ?? size.dimension)
        width = min(max(width, DialerKeySizeLimits.min), DialerKeySizeLimits.max)
        height = min(max(height, DialerKeySizeLimits.min), DialerKeySizeLimits.max)

        let targetW = max(1, Int(width.rounded()))
        let targetH = max(1, Int(height.rounded()))

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: targetW,
                  height: targetH,
                  bitsPerComponent: 8,
                  bytesPerRow: targetW * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            throw MediaCustomizationError.invalidImage("Unable to allocate graphics context for dialer key.")
        }

        ctx.interpolationQuality = .high
        let bounds = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        ctx.clear(bounds)

        if circle {
            ctx.addEllipse(in: bounds)
            ctx.clip()
            let fillScale = max(CGFloat(targetW) / CGFloat(image.width), CGFloat(targetH) / CGFloat(image.height))
            let drawW = CGFloat(image.width) * fillScale
            let drawH = CGFloat(image.height) * fillScale
            ctx.draw(
                image,
                in: CGRect(
                    x: (CGFloat(targetW) - drawW) / 2,
                    y: (CGFloat(targetH) - drawH) / 2,
                    width: drawW,
                    height: drawH
                )
            )
        } else {
            ctx.draw(image, in: bounds)
        }

        guard let result = ctx.makeImage() else {
            throw MediaCustomizationError.invalidImage("Failed to render dialer key image.")
        }

        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            output,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw MediaCustomizationError.invalidImage("Unable to create PNG encoder for dialer key.")
        }
        CGImageDestinationAddImage(dest, result, nil)
        guard CGImageDestinationFinalize(dest), output.length <= maxImageBytes else {
            throw MediaCustomizationError.invalidImage("Failed to encode dialer key PNG.")
        }
        return output as Data
    }

    private static func validatePNG(_ data: Data) throws -> CGImage {
        guard !data.isEmpty,
              data.count <= maxImageBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width > 0,
              image.height > 0
        else {
            throw MediaCustomizationError.invalidImage("Invalid dialer key image data.")
        }
        return image
    }

    // MARK: - Journaled Execution & Backup

    private func executePlans(_ plans: [PlannedWrite], scope: String) async throws -> MediaTransactionReceipt {
        let taskID = UUID()
        guard !plans.isEmpty else {
            return MediaTransactionReceipt(taskID: taskID, transactionIDs: [], affectedPaths: [], verified: true)
        }

        let specs = plans.map { plan in
            MediaJournalItemSpec(
                assetID: "media-dialer-keypad:\(scope):\(plan.relativePath)",
                relativePath: plan.relativePath,
                beforeExisted: plan.beforeExisted,
                beforeData: plan.beforeData,
                afterExisted: plan.afterExisted,
                afterData: plan.afterData
            )
        }
        var journals = try await journalRecorder.prepareBatch(taskID: taskID, items: specs)
        var attemptedIndices: [Int] = []

        do {
            for (index, plan) in plans.enumerated() {
                try await journalRecorder.transition(&journals[index], to: .writing)
                attemptedIndices.append(index)
                try beforeWrite?(plan.filename, index)

                if plan.afterExisted, let data = plan.afterData {
                    try writeAtomically(data, to: plan.url)
                } else {
                    try removeFileIfPresent(at: plan.url)
                }

                try await journalRecorder.transition(&journals[index], to: .verifying)
                let reread = try readOptionalRegularFile(at: plan.url)
                if plan.afterExisted {
                    guard reread == plan.afterData else {
                        throw MediaCustomizationError.verificationFailed(
                            path: plan.relativePath,
                            detail: "Dialer key bytes mismatch after write."
                        )
                    }
                } else {
                    guard reread == nil else {
                        throw MediaCustomizationError.verificationFailed(
                            path: plan.relativePath,
                            detail: "Dialer key file still exists after removal."
                        )
                    }
                }
                try await journalRecorder.transition(&journals[index], to: .completed)
            }
        } catch {
            await journalRecorder.markRollingBackBestEffort(
                &journals,
                indices: attemptedIndices,
                errorMessage: error.localizedDescription
            )
            var failedIndices: [Int] = []
            for index in attemptedIndices.reversed() {
                let plan = plans[index]
                do {
                    if plan.beforeExisted, let before = plan.beforeData {
                        try writeAtomically(before, to: plan.url)
                        guard try readOptionalRegularFile(at: plan.url) == before else {
                            failedIndices.append(index)
                            continue
                        }
                    } else {
                        try removeFileIfPresent(at: plan.url)
                        if try readOptionalRegularFile(at: plan.url) != nil {
                            failedIndices.append(index)
                        }
                    }
                } catch {
                    failedIndices.append(index)
                }
            }
            let cleanIndices = Array(journals.indices).filter { !failedIndices.contains($0) }
            await journalRecorder.markFailedBestEffort(
                &journals,
                indices: cleanIndices,
                errorMessage: error.localizedDescription
            )
            await journalRecorder.markFailedBestEffort(
                &journals,
                indices: failedIndices,
                errorMessage: "Rollback failed after: \(error.localizedDescription)",
                needsManualResolution: true
            )
            if !failedIndices.isEmpty {
                let paths = failedIndices.map { plans[$0].relativePath }.joined(separator: ", ")
                throw MediaCustomizationError.rollbackFailed(
                    path: paths,
                    cause: error.localizedDescription,
                    rollbackError: "Unable to restore previous dialer key files."
                )
            }
            throw error
        }

        return MediaTransactionReceipt(
            taskID: taskID,
            transactionIDs: journals.map(\.id),
            affectedPaths: plans.map(\.relativePath),
            verified: true
        )
    }

    private func preserveOriginals(prefix: String, plans: [PlannedWrite]) throws {
        var existingByFilename: [String: OriginalRecord] = [:]
        if let existing = try loadBackup() {
            for record in existing.records {
                existingByFilename[record.filename] = record
            }
        }

        for plan in plans where existingByFilename[plan.filename] == nil {
            existingByFilename[plan.filename] = OriginalRecord(
                filename: plan.filename,
                existed: plan.beforeExisted,
                data: plan.beforeData,
                sha256: plan.beforeData.map { MediaDigest.sha256Hex($0) }
            )
        }

        let manifest = BackupManifest(
            version: 1,
            prefix: prefix,
            records: existingByFilename.values.sorted { $0.filename < $1.filename }
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let encoded = try encoder.encode(manifest)
        let fm = FileManager()
        try fm.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        try encoded.write(to: backupURL, options: .atomic)
        let reread = try Data(contentsOf: backupURL, options: .uncached)
        guard reread == encoded else {
            throw MediaCustomizationError.keypadBackupFailed("Dialer backup verification failed.")
        }
    }

    private func loadBackup() throws -> BackupManifest? {
        guard hasBackup else { return nil }
        let data = try Data(contentsOf: backupURL, options: .uncached)
        let manifest = try PropertyListDecoder().decode(BackupManifest.self, from: data)
        guard manifest.version == 1 else {
            throw MediaCustomizationError.keypadBackupFailed("Unsupported dialer backup version.")
        }
        for record in manifest.records where record.existed {
            guard let bytes = record.data,
                  let expectedHash = record.sha256,
                  MediaDigest.sha256Hex(bytes) == expectedHash
            else {
                throw MediaCustomizationError.keypadBackupFailed(record.filename)
            }
        }
        return manifest
    }

    private func resolvedTelephonyDirectory(
        in phoneContainer: MediaAuthorizedRoot,
        createIfMissing: Bool
    ) throws -> URL {
        let root = phoneContainer.url.standardizedFileURL
        let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
            throw MediaCustomizationError.invalidPath(root.path)
        }

        let fm = FileManager()
        var current = root
        for part in ["Library", "Caches", "TelephonyUI-10"] {
            current.appendPathComponent(part, isDirectory: true)
            var info = stat()
            if lstat(current.path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFDIR else {
                    throw MediaCustomizationError.invalidPath(current.path)
                }
            } else if errno == ENOENT {
                guard createIfMissing else {
                    throw MediaCustomizationError.keypadUnavailable(current.path)
                }
                try fm.createDirectory(at: current, withIntermediateDirectories: false)
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        return current
    }

    private func safeChildURL(_ filename: String, in directory: URL) throws -> URL {
        guard !filename.isEmpty,
              !filename.contains("/"),
              !filename.contains("\\"),
              !filename.contains("\0"),
              filename != ".",
              filename != ".."
        else {
            throw MediaCustomizationError.invalidFileName(filename)
        }
        let url = directory.appendingPathComponent(filename, isDirectory: false)
        var info = stat()
        if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
            throw MediaCustomizationError.invalidPath(url.path)
        }
        return url
    }

    private func readOptionalRegularFile(at url: URL) throws -> Data? {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw MediaCustomizationError.invalidPath(url.path)
        }
        return try Data(contentsOf: url, options: .uncached)
    }

    private func readRegularFile(at url: URL) throws -> Data {
        guard let data = try readOptionalRegularFile(at: url) else {
            throw MediaCustomizationError.fileNotFound(url.lastPathComponent)
        }
        return data
    }

    private func writeAtomically(_ data: Data, to destination: URL) throws {
        let fm = FileManager()
        let parent = destination.deletingLastPathComponent()
        let temp = parent.appendingPathComponent(".Osmium-\(UUID().uuidString)")
        do {
            guard fm.createFile(atPath: temp.path, contents: nil) else {
                throw MediaCustomizationError.ioFailed("Unable to create temp file for \(destination.lastPathComponent).")
            }
            let handle = try FileHandle(forWritingTo: temp)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            let result: Int32 = temp.withUnsafeFileSystemRepresentation { src in
                destination.withUnsafeFileSystemRepresentation { dst in
                    guard let src, let dst else { return -1 }
                    return Darwin.rename(src, dst)
                }
            }
            guard result == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    private func removeFileIfPresent(at url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw MediaCustomizationError.invalidPath(url.path)
        }
        try FileManager().removeItem(at: url)
    }
}
