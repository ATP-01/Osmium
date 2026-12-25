import Darwin
import Foundation

// MARK: - Pie / Ring Slice Calculator (WQUsageSupport.h)

public enum UsageSliceCalculator {
    public static let maxSlices = 8

    /// Direct port of `WQUsageSliceCount`:
    /// Up to 7 items taking >= 2% of total get individual slices; if none reaches 2%, top 7 are shown;
    /// if exactly 1 non-zero item remains, it is promoted to an 8th individual slice instead of an "Other" of 1.
    public static func sliceCount(forSortedDescendingSizes sizes: [UInt64]) -> Int {
        let total = sizes.reduce(0.0) { $0 + Double($1) }
        let used = sizes.reduce(0) { $0 + ($1 > 0 ? 1 : 0) }
        let most = min(used, maxSlices - 1)
        var slices = 0
        while slices < most && Double(sizes[slices]) >= total * 0.02 {
            slices += 1
        }
        if slices == 0 {
            slices = most
        }
        if used == slices + 1 {
            slices += 1
        }
        return slices
    }

    /// Direct port of `WQUsageSliceAt`: returns the slice index at normalized clockwise turn `0...1`, or `nil`.
    public static func sliceIndex(forSizes sizes: [UInt64], atTurn turn: Double) -> Int? {
        let total = sizes.reduce(0.0) { $0 + Double($1) }
        guard total > 0, turn >= 0, turn <= 1 else { return nil }
        var passed = 0.0
        for (idx, size) in sizes.enumerated() {
            passed += Double(size) / total
            if size > 0 && turn <= passed {
                return idx
            }
        }
        for idx in stride(from: sizes.count - 1, through: 0, by: -1) where sizes[idx] > 0 {
            return idx
        }
        return nil
    }

    public static func buildSlices(
        from sortedChildren: [UsageItemEntry],
        useAllocatedBytes: Bool = true
    ) -> [UsageSlice] {
        let sizes = sortedChildren.map { useAllocatedBytes ? $0.allocatedBytes : $0.logicalBytes }
        let total = sizes.reduce(UInt64(0), &+)
        guard total > 0 else { return [] }

        let individualCount = sliceCount(forSortedDescendingSizes: sizes)
        var slices: [UsageSlice] = []
        slices.reserveCapacity(min(individualCount + 1, maxSlices))

        for i in 0..<individualCount {
            let item = sortedChildren[i]
            let bytes = sizes[i]
            if bytes == 0 { continue }
            slices.append(UsageSlice(
                id: item.path,
                label: item.name,
                path: item.path,
                bytes: bytes,
                fraction: Double(bytes) / Double(total),
                isOther: false,
                itemIndices: [i]
            ))
        }

        if individualCount < sortedChildren.count {
            var otherBytes: UInt64 = 0
            var otherIndices: [Int] = []
            for i in individualCount..<sortedChildren.count {
                if sizes[i] > 0 {
                    otherBytes &+= sizes[i]
                    otherIndices.append(i)
                }
            }
            if otherBytes > 0 {
                slices.append(UsageSlice(
                    id: "other",
                    label: "Other",
                    path: nil,
                    bytes: otherBytes,
                    fraction: Double(otherBytes) / Double(total),
                    isOther: true,
                    itemIndices: otherIndices
                ))
            }
        }

        return slices
    }
}

// MARK: - Storage Usage Analyzer (WQUsageSupport.h + Hard-Link Dedup)

/// Analyzes directory storage usage with:
/// - Cross-tree hard-link deduplication by `(st_dev, st_ino)` (each physical inode counted once)
/// - No symlink traversal (prevents loops and out-of-root inflation)
/// - Separate logical (`st_size`) and allocated (`st_blocks * 512`) byte reporting
/// - Top largest files tracking (default top 100)
/// - Pie/ring slice calculation via `UsageSliceCalculator`
/// - Cooperative cancellation returning partial stats
public final class UsageAnalyzer: Sendable {
    public init() {}

    public func analyze(
        rootPath: String,
        maxLargestFiles: Int = 100,
        useAllocatedForSlices: Bool = false,
        cancellation: AppCancellationToken? = nil
    ) throws -> UsageAnalysisReport {
        let canonicalRoot = AppPathSafety.canonicalPath(rootPath)
        switch PosixStat.lstat(path: canonicalRoot) {
        case .failure(let err):
            throw AppEngineError.ioFailed("Cannot inspect \(rootPath): \(String(cString: strerror(err.posixErrno)))")
        case .success(let rootStat):
            guard rootStat.isDirectory else {
                throw AppEngineError.ioFailed("\(rootPath) is not a directory")
            }
        }

        let rootFD = canonicalRoot.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard rootFD >= 0 else {
            let code = errno
            throw AppEngineError.ioFailed("Cannot open \(rootPath): \(String(cString: strerror(code)))")
        }
        guard let stream = Darwin.fdopendir(rootFD) else {
            Darwin.close(rootFD)
            throw AppEngineError.ioFailed("Cannot read directory \(rootPath)")
        }
        defer { Darwin.closedir(stream) }
        let dirFD = Darwin.dirfd(stream)

        // Collect immediate child names sorted deterministically so hard-link attribution is repeatable.
        var childNames: [String] = []
        while let entryPtr = Darwin.readdir(stream) {
            let name = HardLinkDeduplicatingWalker.direntName(entryPtr)
            if name == "." || name == ".." || name.isEmpty { continue }
            childNames.append(name)
        }
        childNames.sort()

        var globalSeenInodes = Set<FileIdentityKey>()
        var children: [UsageItemEntry] = []
        children.reserveCapacity(childNames.count)
        var largestFiles: [HardLinkDeduplicatingWalker.FileHit] = []

        var totalLogical: UInt64 = 0
        var totalAllocated: UInt64 = 0
        var totalFiles = 0
        var totalDirectories = 0
        var totalSymlinks = 0
        var totalHardLinkDups = 0
        var totalInaccessible = 0
        var cancelled = false

        func recordFileHit(_ hit: HardLinkDeduplicatingWalker.FileHit) {
            guard maxLargestFiles > 0 else { return }
            if largestFiles.count < maxLargestFiles {
                largestFiles.append(hit)
                if largestFiles.count == maxLargestFiles {
                    largestFiles.sort(by: Self.isLargerHit)
                }
            } else if let smallest = largestFiles.last, Self.isLargerHit(hit, smallest) {
                largestFiles[largestFiles.count - 1] = hit
                largestFiles.sort(by: Self.isLargerHit)
            }
        }

        for name in childNames {
            if cancellation?.isCancelled == true {
                cancelled = true
                break
            }
            let childPath = canonicalRoot == "/" ? "/" + name : canonicalRoot + "/" + name
            switch PosixStat.fstatat(dirFD: dirFD, name: name) {
            case .failure(let err):
                if err.posixErrno != ENOENT {
                    totalInaccessible += 1
                    children.append(UsageItemEntry(
                        name: name,
                        path: childPath,
                        isDirectory: false,
                        logicalBytes: 0,
                        allocatedBytes: 0,
                        fileCount: 0,
                        directoryCount: 0,
                        symlinkCount: 0,
                        hardLinkDuplicatesSkipped: 0,
                        inaccessibleCount: 1,
                        isPartial: true
                    ))
                }

            case .success(let st):
                if st.isSymlink {
                    totalSymlinks += 1
                    children.append(UsageItemEntry(
                        name: name,
                        path: childPath,
                        isDirectory: false,
                        logicalBytes: 0,
                        allocatedBytes: 0,
                        fileCount: 0,
                        directoryCount: 0,
                        symlinkCount: 1,
                        hardLinkDuplicatesSkipped: 0,
                        inaccessibleCount: 0,
                        isPartial: false
                    ))
                } else if st.isRegular {
                    totalFiles += 1
                    let key = st.identityKey
                    if globalSeenInodes.contains(key) {
                        totalHardLinkDups += 1
                        children.append(UsageItemEntry(
                            name: name,
                            path: childPath,
                            isDirectory: false,
                            logicalBytes: 0,
                            allocatedBytes: 0,
                            fileCount: 1,
                            directoryCount: 0,
                            symlinkCount: 0,
                            hardLinkDuplicatesSkipped: 1,
                            inaccessibleCount: 0,
                            isPartial: false
                        ))
                    } else {
                        globalSeenInodes.insert(key)
                        totalLogical &+= st.logicalSize
                        totalAllocated &+= st.allocatedBytes
                        recordFileHit(HardLinkDeduplicatingWalker.FileHit(
                            path: childPath,
                            name: name,
                            logicalBytes: st.logicalSize,
                            allocatedBytes: st.allocatedBytes
                        ))
                        children.append(UsageItemEntry(
                            name: name,
                            path: childPath,
                            isDirectory: false,
                            logicalBytes: st.logicalSize,
                            allocatedBytes: st.allocatedBytes,
                            fileCount: 1,
                            directoryCount: 0,
                            symlinkCount: 0,
                            hardLinkDuplicatesSkipped: 0,
                            inaccessibleCount: 0,
                            isPartial: false
                        ))
                    }
                } else if st.isDirectory {
                    totalDirectories += 1
                    let measured = HardLinkDeduplicatingWalker.measureTree(
                        at: childPath,
                        seenIdentities: &globalSeenInodes,
                        cancellation: cancellation,
                        collectFileHit: recordFileHit
                    )
                    totalLogical &+= measured.logicalBytes
                    totalAllocated &+= measured.allocatedBytes
                    totalFiles += measured.fileCount
                    totalDirectories += measured.directoryCount
                    totalSymlinks += measured.symlinkCount
                    totalHardLinkDups += measured.hardLinkDuplicatesSkipped
                    totalInaccessible += measured.inaccessibleCount

                    children.append(UsageItemEntry(
                        name: name,
                        path: childPath,
                        isDirectory: true,
                        logicalBytes: measured.logicalBytes,
                        allocatedBytes: measured.allocatedBytes,
                        fileCount: measured.fileCount,
                        directoryCount: measured.directoryCount,
                        symlinkCount: measured.symlinkCount,
                        hardLinkDuplicatesSkipped: measured.hardLinkDuplicatesSkipped,
                        inaccessibleCount: measured.inaccessibleCount,
                        isPartial: measured.cancelled || measured.inaccessibleCount > 0
                    ))
                    if measured.cancelled {
                        cancelled = true
                        break
                    }
                }
            }
        }

        children.sort { lhs, rhs in
            let lPrimary = useAllocatedForSlices ? lhs.allocatedBytes : lhs.logicalBytes
            let rPrimary = useAllocatedForSlices ? rhs.allocatedBytes : rhs.logicalBytes
            if lPrimary != rPrimary { return lPrimary > rPrimary }
            if lhs.allocatedBytes != rhs.allocatedBytes { return lhs.allocatedBytes > rhs.allocatedBytes }
            if lhs.logicalBytes != rhs.logicalBytes { return lhs.logicalBytes > rhs.logicalBytes }
            return lhs.name < rhs.name
        }

        largestFiles.sort(by: Self.isLargerHit)
        let largestEntries = largestFiles.map { hit in
            UsageItemEntry(
                name: hit.name,
                path: hit.path,
                isDirectory: false,
                logicalBytes: hit.logicalBytes,
                allocatedBytes: hit.allocatedBytes,
                fileCount: 1,
                directoryCount: 0,
                symlinkCount: 0,
                hardLinkDuplicatesSkipped: 0,
                inaccessibleCount: 0,
                isPartial: false
            )
        }

        let slices = UsageSliceCalculator.buildSlices(
            from: children,
            useAllocatedBytes: useAllocatedForSlices
        )

        return UsageAnalysisReport(
            rootPath: canonicalRoot,
            totalLogicalBytes: totalLogical,
            totalAllocatedBytes: totalAllocated,
            totalFiles: totalFiles,
            totalDirectories: totalDirectories,
            totalSymlinks: totalSymlinks,
            hardLinkDuplicatesSkipped: totalHardLinkDups,
            inaccessibleCount: totalInaccessible,
            children: children,
            largestFiles: largestEntries,
            slices: slices,
            completed: !cancelled && totalInaccessible == 0,
            cancelled: cancelled
        )
    }

    private static func isLargerHit(
        _ lhs: HardLinkDeduplicatingWalker.FileHit,
        _ rhs: HardLinkDeduplicatingWalker.FileHit
    ) -> Bool {
        if lhs.logicalBytes != rhs.logicalBytes { return lhs.logicalBytes > rhs.logicalBytes }
        if lhs.allocatedBytes != rhs.allocatedBytes { return lhs.allocatedBytes > rhs.allocatedBytes }
        return lhs.path < rhs.path
    }
}
