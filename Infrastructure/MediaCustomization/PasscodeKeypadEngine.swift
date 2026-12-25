// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet KeypadThemeStore.swift (GPL-3.0-only).
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Replaces and restores only existing TelephonyUI digit cache PNGs under a
/// caller-authorized Library root, wired to Osmium's transaction journal.
public actor PasscodeKeypadEngine: PasscodeKeypadEngineProtocol {
    public static let maxFileBytes = 2 * 1_048_576
    private static let maxTotalBytes = 32 * 1_048_576
    private static let maxManifestBytes = 48 * 1_048_576
    private static let maxTargets = 240
    private static let maxEntriesPerDirectory = 512
    private static let pngSignature = Data([137, 80, 78, 71, 13, 10, 26, 10])

    // Match only known localized digit cache names and light/dark, regular/bold variants.
    private static let namePattern = try! NSRegularExpression(
        pattern: "^([A-Za-z]{2,8}(?:[-_][A-Za-z]{2,8})*)-([0-9])-[^/\\\\]*--(white|black)(-bold)?\\.png$"
    )

    private struct ParsedName {
        let digit: Int
        let group: String
    }

    private struct Target {
        let path: String
        let digit: Int
        let group: String
        let bytes: Data
        let width: Int
        let height: Int
    }

    private struct Scan {
        let directories: [String]
        let targets: [Target]
        let setCount: Int
        let issues: [String]
    }

    private struct Change {
        let path: String
        let before: Data
        let after: Data
    }

    private struct Backup: Codable {
        let version: Int
        let records: [Original]
    }

    private struct Original: Codable {
        let path: String
        let bytes: Data
        let sha256: String
    }

    private let io: any KeypadThemeIO
    private let backupDirectory: URL
    private let journalRecorder: MediaJournalRecorder
    private let scopeIdentifier: String

    private var backupURL: URL {
        backupDirectory.appendingPathComponent("Originals.plist")
    }

    public var hasBackup: Bool {
        FileManager().fileExists(atPath: backupURL.path)
    }

    public init(
        io: any KeypadThemeIO,
        backupDirectory: URL,
        journalStore: any JournalStoreProtocol,
        blobStore: (any BlobStoreProtocol)? = nil,
        scopeIdentifier: String = "system-library"
    ) {
        self.io = io
        self.backupDirectory = backupDirectory.standardizedFileURL
        self.journalRecorder = MediaJournalRecorder(journalStore: journalStore, blobStore: blobStore)
        self.scopeIdentifier = scopeIdentifier
    }

    public init(
        authorizedLibraryRoot: MediaAuthorizedRoot,
        backupDirectory: URL,
        journalStore: any JournalStoreProtocol,
        blobStore: (any BlobStoreProtocol)? = nil,
        writeCalls: KeypadThemeWriteCalls = KeypadThemeWriteCalls()
    ) {
        let io = AuthorizedKeypadThemeIO(
            authorizedLibraryRoot: authorizedLibraryRoot,
            writeCalls: writeCalls
        )
        self.init(
            io: io,
            backupDirectory: backupDirectory,
            journalStore: journalStore,
            blobStore: blobStore,
            scopeIdentifier: authorizedLibraryRoot.scopeIdentifier
        )
    }

    public static func isKeyFilename(_ filename: String) -> Bool {
        parseName(filename) != nil
    }

    public func inspect() async throws -> PasscodeKeypadSnapshot {
        let scan = try discover()
        return PasscodeKeypadSnapshot(
            directories: scan.directories,
            targetCount: scan.targets.count,
            setCount: scan.setCount,
            hasBackup: hasBackup,
            issues: scan.issues
        )
    }

    @discardableResult
    public func apply(digits: [Data]) async throws -> PasscodeKeypadReport {
        guard digits.count == 10,
              digits.reduce(0, { $0 + $1.count }) <= 16 * 1_048_576
        else {
            throw MediaCustomizationError.keypadInvalidImages
        }
        let images = try digits.map { try Self.decodePNG($0, limit: Self.maxFileBytes) }
        let scan = try discover()
        guard !scan.targets.isEmpty, scan.issues.isEmpty else {
            throw MediaCustomizationError.keypadUnavailable(scan.issues.joined(separator: "\n"))
        }

        var total = 0
        let changes = try scan.targets.map { target -> Change in
            let image = images[target.digit]
            let output = try Self.render(image, width: target.width, height: target.height)
            total += output.count
            guard total <= Self.maxTotalBytes else {
                throw MediaCustomizationError.keypadLimitsExceeded
            }
            return Change(path: target.path, before: target.bytes, after: output)
        }

        // Persist and validate complete original backup before touching any system file.
        try preserveOriginals(scan.targets)
        return try await transact(changes, skippedPaths: [])
    }

    @discardableResult
    public func restore() async throws -> PasscodeKeypadReport {
        guard let backup = try loadBackup() else {
            throw MediaCustomizationError.keypadNoBackup
        }
        try io.prepareAccess()

        var total = 0
        var changes: [Change] = []
        var skipped: [String] = []

        for record in backup.records {
            let parent = (record.path as NSString).deletingLastPathComponent
            guard let parentNode = try io.node(at: parent) else {
                skipped.append(record.path)
                continue
            }
            guard parentNode.kind == .directory else {
                throw MediaCustomizationError.keypadUnavailable(parent)
            }
            guard try io.node(at: record.path) != nil else {
                skipped.append(record.path)
                continue
            }
            let before = try currentBytes(record.path)
            total += before.count
            guard total <= Self.maxTotalBytes else {
                throw MediaCustomizationError.keypadLimitsExceeded
            }
            changes.append(Change(path: record.path, before: before, after: record.bytes))
        }

        guard !changes.isEmpty else {
            throw MediaCustomizationError.keypadUnavailable(
                "No backed-up native key files are currently present."
            )
        }
        return try await transact(changes, skippedPaths: skipped)
    }

    // MARK: - Discovery & Validation

    private var allowedCacheDirectories: [String] {
        KeypadThemeFilesystem.cacheDirectories(under: io.libraryRootPath)
    }

    private static func parseName(_ filename: String) -> ParsedName? {
        let text = filename as NSString
        guard text.length <= 255,
              let match = namePattern.firstMatch(in: filename, range: NSRange(location: 0, length: text.length)),
              let digit = Int(text.substring(with: match.range(at: 2)))
        else {
            return nil
        }
        let bold = match.range(at: 4).location == NSNotFound ? "" : "-bold"
        let group = text.substring(with: match.range(at: 1)) + ":" + text.substring(with: match.range(at: 3)) + bold
        return ParsedName(digit: digit, group: group)
    }

    private func allowedTarget(_ path: String) -> ParsedName? {
        let canonical = KeypadThemeFilesystem.canonicalSpelling(path)
        let parent = (canonical as NSString).deletingLastPathComponent
        let filename = (canonical as NSString).lastPathComponent
        guard allowedCacheDirectories.contains(parent),
              canonical == parent + "/" + filename
        else {
            return nil
        }
        return Self.parseName(filename)
    }

    private func discover() throws -> Scan {
        try io.prepareAccess()
        var directories: [String] = []
        var targets: [Target] = []
        var issues: [String] = []
        var total = 0

        for directory in allowedCacheDirectories {
            do {
                guard let node = try io.node(at: directory) else { continue }
                guard node.kind == .directory else {
                    issues.append("\(directory): Expected cache directory (\(node.diagnosticDescription)).")
                    continue
                }
                directories.append(directory)
                let children = try io.children(of: directory, limit: Self.maxEntriesPerDirectory)
                for filename in Set(children).sorted() {
                    guard let parsed = Self.parseName(filename) else { continue }
                    let path = directory + "/" + filename
                    do {
                        let bytes = try currentBytes(path)
                        let image = try Self.decodePNG(bytes, limit: Self.maxFileBytes)
                        total += bytes.count
                        guard total <= Self.maxTotalBytes, targets.count < Self.maxTargets else {
                            throw MediaCustomizationError.keypadLimitsExceeded
                        }
                        targets.append(
                            Target(
                                path: path,
                                digit: parsed.digit,
                                group: directory + "/" + parsed.group,
                                bytes: bytes,
                                width: image.width,
                                height: image.height
                            )
                        )
                    } catch {
                        issues.append("\(path): \(error.localizedDescription)")
                        if let mediaErr = error as? MediaCustomizationError, mediaErr == .keypadLimitsExceeded {
                            throw error
                        }
                    }
                }
            } catch {
                issues.append("\(directory): \(error.localizedDescription)")
                if let mediaErr = error as? MediaCustomizationError, mediaErr == .keypadLimitsExceeded {
                    break
                }
            }
        }

        let groups = Dictionary(grouping: targets, by: \.group)
        var complete = 0
        for (group, values) in groups.sorted(by: { $0.key < $1.key }) {
            if Set(values.map(\.digit)) == Set(0...9) {
                complete += 1
            } else {
                issues.append("\(group): A complete 0-9 key set is required.")
            }
        }

        if targets.isEmpty && issues.isEmpty {
            issues.append("No native keypad PNGs were found.")
        }

        return Scan(
            directories: directories,
            targets: targets.sorted { $0.path < $1.path },
            setCount: complete,
            issues: issues
        )
    }

    private func currentBytes(_ path: String) throws -> Data {
        guard allowedTarget(path) != nil else {
            throw MediaCustomizationError.keypadUnavailable(path)
        }
        let parent = (path as NSString).deletingLastPathComponent
        guard let parentNode = try io.node(at: parent) else {
            throw MediaCustomizationError.keypadUnavailable("Parent directory does not exist: \(parent)")
        }
        guard parentNode.kind == .directory else {
            throw MediaCustomizationError.keypadUnavailable("Expected cache directory: \(parentNode.diagnosticDescription)")
        }
        guard let node = try io.node(at: path) else {
            throw MediaCustomizationError.keypadUnavailable("Path does not exist: \(path)")
        }
        guard node.kind == .regularFile, node.size >= 0, node.size <= Self.maxFileBytes else {
            throw MediaCustomizationError.keypadUnavailable("Expected regular key image: \(node.diagnosticDescription)")
        }
        let bytes = try io.read(path, limit: Self.maxFileBytes)
        guard bytes.count <= Self.maxFileBytes else {
            throw MediaCustomizationError.keypadLimitsExceeded
        }
        return bytes
    }

    // MARK: - Backup Persistence

    private func preserveOriginals(_ targets: [Target]) throws {
        var records = try loadBackup()?.records ?? []
        var existing = Dictionary(uniqueKeysWithValues: records.map { ($0.path, $0) })

        for target in targets {
            if let original = existing[target.path] {
                let image = try Self.decodePNG(original.bytes, limit: Self.maxFileBytes)
                guard image.width == target.width, image.height == target.height else {
                    throw MediaCustomizationError.keypadBackupFailed(
                        "Native image dimensions no longer match backup for \(target.path)."
                    )
                }
            } else {
                let original = Original(
                    path: target.path,
                    bytes: target.bytes,
                    sha256: MediaDigest.sha256Hex(target.bytes)
                )
                records.append(original)
                existing[target.path] = original
            }
        }

        let backup = Backup(version: 1, records: records.sorted { $0.path < $1.path })
        try validate(backup)

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let encoded = try encoder.encode(backup)
        guard encoded.count <= Self.maxManifestBytes else {
            throw MediaCustomizationError.keypadLimitsExceeded
        }

        do {
            let fm = FileManager()
            try fm.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
            try encoded.write(to: backupURL, options: .atomic)
            let file = try FileHandle(forWritingTo: backupURL)
            do {
                try file.synchronize()
                try file.close()
            } catch {
                try? file.close()
                throw error
            }
            let fd = open(backupDirectory.path, O_RDONLY | O_DIRECTORY)
            guard fd >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            defer { close(fd) }
            guard fsync(fd) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard try Self.readLocal(backupURL, limit: Self.maxManifestBytes) == encoded else {
                throw MediaCustomizationError.keypadBackupFailed(backupURL.lastPathComponent)
            }
            _ = try loadBackup()
        } catch let error as MediaCustomizationError {
            throw error
        } catch {
            throw MediaCustomizationError.keypadBackupFailed(error.localizedDescription)
        }
    }

    private func loadBackup() throws -> Backup? {
        guard hasBackup else { return nil }
        do {
            let bytes = try Self.readLocal(backupURL, limit: Self.maxManifestBytes)
            let backup = try PropertyListDecoder().decode(Backup.self, from: bytes)
            try validate(backup)
            return backup
        } catch let error as MediaCustomizationError {
            throw error
        } catch {
            throw MediaCustomizationError.keypadBackupFailed(error.localizedDescription)
        }
    }

    private func validate(_ backup: Backup) throws {
        guard backup.version == 1,
              !backup.records.isEmpty,
              backup.records.count <= Self.maxTargets,
              Set(backup.records.map(\.path)).count == backup.records.count,
              backup.records.reduce(0, { $0 + $1.bytes.count }) <= Self.maxTotalBytes
        else {
            throw MediaCustomizationError.keypadBackupFailed("manifest")
        }

        var groups: [String: [Int]] = [:]
        for record in backup.records {
            guard let parsed = allowedTarget(record.path),
                  MediaDigest.sha256Hex(record.bytes) == record.sha256
            else {
                throw MediaCustomizationError.keypadBackupFailed(record.path)
            }
            _ = try Self.decodePNG(record.bytes, limit: Self.maxFileBytes)
            let group = (record.path as NSString).deletingLastPathComponent + "/" + parsed.group
            groups[group, default: []].append(parsed.digit)
        }
        guard groups.values.allSatisfy({ Set($0) == Set(0...9) }) else {
            throw MediaCustomizationError.keypadBackupFailed("incomplete key set")
        }
    }

    // MARK: - Journaled Transaction

    private func transact(_ changes: [Change], skippedPaths: [String]) async throws -> PasscodeKeypadReport {
        // Verify all baselines before recording or mutating anything.
        for change in changes {
            guard try currentBytes(change.path) == change.before else {
                throw MediaCustomizationError.keypadChanged(change.path)
            }
        }

        let taskID = UUID()
        let specs = changes.map { change in
            let rel = relativeCachePath(change.path)
            return MediaJournalItemSpec(
                assetID: "media-passcode-keypad:\(scopeIdentifier):\(rel)",
                relativePath: rel,
                beforeExisted: true,
                beforeData: change.before,
                afterExisted: true,
                afterData: change.after
            )
        }
        var journals = try await journalRecorder.prepareBatch(taskID: taskID, items: specs)

        var attemptedIndices: [Int] = []
        var failingPath = ""

        do {
            for (index, change) in changes.enumerated() {
                failingPath = change.path
                guard try currentBytes(change.path) == change.before else {
                    throw MediaCustomizationError.keypadChanged(change.path)
                }
                if change.before != change.after {
                    try await journalRecorder.transition(&journals[index], to: .writing)
                    // Record BEFORE writeExisting because O_TRUNC mutates on open/truncate.
                    attemptedIndices.append(index)
                    try io.writeExisting(change.path, data: change.after)
                }
                try await journalRecorder.transition(&journals[index], to: .verifying)
                guard try currentBytes(change.path) == change.after else {
                    throw MediaCustomizationError.keypadVerificationFailed(change.path)
                }
                try await journalRecorder.transition(&journals[index], to: .completed)
            }
        } catch {
            await journalRecorder.markRollingBackBestEffort(
                &journals,
                indices: attemptedIndices,
                errorMessage: error.localizedDescription
            )
            var failures: [String] = []
            var failedIndices: [Int] = []
            for index in attemptedIndices.reversed() {
                let change = changes[index]
                do {
                    if try currentBytes(change.path) != change.before {
                        try io.writeExisting(change.path, data: change.before)
                    }
                    guard try currentBytes(change.path) == change.before else {
                        throw MediaCustomizationError.keypadVerificationFailed(change.path)
                    }
                } catch let rollbackError {
                    failures.append("\(change.path): \(rollbackError.localizedDescription)")
                    failedIndices.append(index)
                }
            }
            let cleanIndices = Array(journals.indices).filter { !failedIndices.contains($0) }
            await journalRecorder.markFailedBestEffort(
                &journals,
                indices: cleanIndices,
                errorMessage: error.localizedDescription,
                needsManualResolution: false
            )
            await journalRecorder.markFailedBestEffort(
                &journals,
                indices: failedIndices,
                errorMessage: "Rollback failed after: \(error.localizedDescription)",
                needsManualResolution: true
            )
            throw MediaCustomizationError.keypadTransactionFailed(
                path: failingPath,
                cause: error.localizedDescription,
                rollbackFailures: failures
            )
        }

        let directories = Array(Set(changes.map { ($0.path as NSString).deletingLastPathComponent })).sorted()
        let receipt = MediaTransactionReceipt(
            taskID: taskID,
            transactionIDs: journals.map(\.id),
            affectedPaths: changes.map { relativeCachePath($0.path) },
            skippedPaths: skippedPaths.map { relativeCachePath($0) },
            verified: true
        )
        return PasscodeKeypadReport(
            fileCount: changes.count,
            directories: directories,
            skippedPaths: skippedPaths,
            receipt: receipt
        )
    }

    private func relativeCachePath(_ fullPath: String) -> String {
        let prefix = io.libraryRootPath.hasSuffix("/") ? io.libraryRootPath : io.libraryRootPath + "/"
        if fullPath.hasPrefix(prefix) {
            return String(fullPath.dropFirst(prefix.count))
        }
        return (fullPath as NSString).lastPathComponent
    }

    // MARK: - Image Pipeline

    private static func decodePNG(_ bytes: Data, limit: Int) throws -> CGImage {
        guard bytes.count <= limit,
              bytes.starts(with: pngSignature),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let type = CGImageSourceGetType(source),
              type as String == UTType.png.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0,
              height > 0,
              width <= 1024,
              height <= 1024,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw MediaCustomizationError.keypadInvalidImages
        }
        return image
    }

    private static func render(_ image: CGImage, width: Int, height: Int) throws -> Data {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            throw MediaCustomizationError.keypadInvalidImages
        }
        context.interpolationQuality = .high
        let scale = min(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        let drawnWidth = CGFloat(image.width) * scale
        let drawnHeight = CGFloat(image.height) * scale
        context.clear(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        context.draw(
            image,
            in: CGRect(
                x: (CGFloat(width) - drawnWidth) / 2,
                y: (CGFloat(height) - drawnHeight) / 2,
                width: drawnWidth,
                height: drawnHeight
            )
        )
        guard let output = context.makeImage() else {
            throw MediaCustomizationError.keypadInvalidImages
        }
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            bytes,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw MediaCustomizationError.keypadInvalidImages
        }
        CGImageDestinationAddImage(destination, output, nil)
        guard CGImageDestinationFinalize(destination), bytes.length <= maxFileBytes else {
            throw MediaCustomizationError.keypadLimitsExceeded
        }
        return bytes as Data
    }

    private static func readLocal(_ url: URL, limit: Int) throws -> Data {
        let fm = FileManager()
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              size.intValue <= limit
        else {
            throw MediaCustomizationError.keypadLimitsExceeded
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else {
            throw MediaCustomizationError.keypadLimitsExceeded
        }
        return bytes
    }
}
