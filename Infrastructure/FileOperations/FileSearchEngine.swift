import Darwin
import Foundation
import os

/// Thread-safe cooperative cancellation token matching `WQScanCancellation`.
public final class FileSearchCancellationToken: Sendable {
    private let cancelledState = OSAllocatedUnfairLock(initialState: false)

    public init() {}

    public var isCancelled: Bool {
        cancelledState.withLock { $0 }
    }

    public func cancel() {
        cancelledState.withLock { $0 = true }
    }
}

/// Recursive directory search & largest-files scanner faithful to `WQFolderSearchViewController.startSearch`.
/// Walks directories entry-by-entry via POSIX `opendir`/`readdir` so cancellation and search limits
/// take effect immediately without buffering entire directory listings in memory.
public final class FileSearchEngine: FileSearchEngineProtocol, Sendable {
    public init() {}

    public func search(
        rootPath: String,
        options: FileSearchOptions,
        onProgress: (@Sendable (FileSearchProgress) -> Void)? = nil
    ) async throws -> FileSearchResult {
        try await search(
            rootPath: rootPath,
            options: options,
            cancellationToken: nil,
            onProgress: onProgress
        )
    }

    public func search(
        rootPath rawRootPath: String,
        options: FileSearchOptions,
        cancellationToken: FileSearchCancellationToken?,
        onProgress: (@Sendable (FileSearchProgress) -> Void)? = nil
    ) async throws -> FileSearchResult {
        let rootPath = POSIXFileHelpers.canonicalVarPath(rawRootPath)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(rootPath) else {
            throw FileOperationError.invalidPath(rawRootPath)
        }
        guard let rootStat = POSIXFileHelpers.lstatItem(at: rootPath),
              POSIXFileHelpers.isDirectory(rootStat.st_mode) else {
            throw FileOperationError.itemNotFound(rootPath)
        }

        return await Task.detached(priority: .userInitiated) {
            self.executeSearchSync(
                rootPath: rootPath,
                options: options,
                cancellationToken: cancellationToken,
                onProgress: onProgress
            )
        }.value
    }

    private func executeSearchSync(
        rootPath: String,
        options: FileSearchOptions,
        cancellationToken: FileSearchCancellationToken?,
        onProgress: (@Sendable (FileSearchProgress) -> Void)?
    ) -> FileSearchResult {
        func isCancelled() -> Bool {
            Task.isCancelled || (cancellationToken?.isCancelled ?? false)
        }

        let isLargestMode: Bool
        let query: String
        let largestTopCount: Int
        switch options.mode {
        case .nameContains(let q):
            isLargestMode = false
            query = q
            largestTopCount = 0
        case .largestFiles(let topCount):
            isLargestMode = true
            query = ""
            largestTopCount = max(1, topCount)
        }

        // Exact limit scaling from WQFolderSearchViewController.startSearch
        let limit = max(0, options.resultLimit)
        let entryLimit: Int
        if limit == 0 {
            entryLimit = Int.max
        } else if isLargestMode {
            entryLimit = max(300_000, limit * 300)
        } else {
            entryLimit = max(100_000, limit * 100)
        }
        let matchLimit = (isLargestMode || limit == 0) ? Int.max : limit

        var pending = [rootPath]
        var matches: [FileSearchMatch] = []
        var visited = 0
        var unreadable = false
        var reachedLimit = false
        var lastProgressAt: TimeInterval = 0
        let fm = FileManager()

        while let folder = pending.popLast(), !isCancelled(), !reachedLimit {
            guard let dir = folder.withCString({ Darwin.opendir($0) }) else {
                unreadable = true
                continue
            }
            defer { Darwin.closedir(dir) }

            while let entry = Darwin.readdir(dir) {
                if isCancelled() { break }
                if visited >= entryLimit || matches.count >= matchLimit {
                    reachedLimit = true
                    break
                }

                let namlen = Int(entry.pointee.d_namlen)
                let name: String = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: namlen + 1) { cstr in
                        fm.string(withFileSystemRepresentation: cstr, length: namlen)
                    }
                }
                if name == "." || name == ".." { continue }
                if !options.includeHidden && name.hasPrefix(".") { continue }

                visited += 1

                let now = Date().timeIntervalSinceReferenceDate
                if let onProgress, options.progressThrottleInterval <= 0 || (now - lastProgressAt >= options.progressThrottleInterval) {
                    lastProgressAt = now
                    onProgress(FileSearchProgress(visitedCount: visited, matchedCount: matches.count, currentDirectory: folder))
                }

                let childPath = POSIXFileHelpers.appendingComponent(name, to: folder)
                var st = stat()
                // Unqualified: `Darwin.stat` resolves to `struct stat`, not `stat(2)`.
                let statRC: Int32 = childPath.withCString { cPath in
                    options.followSymlinks ? stat(cPath, &st) : Darwin.lstat(cPath, &st)
                }
                guard statRC == 0 else {
                    unreadable = true
                    continue
                }

                let isDir = POSIXFileHelpers.isDirectory(st.st_mode)
                let isReg = POSIXFileHelpers.isRegularFile(st.st_mode)
                if isDir {
                    pending.append(childPath)
                }

                let matched: Bool
                if isLargestMode {
                    matched = isReg
                } else {
                    matched = (isDir || isReg) && (query.isEmpty || name.localizedStandardContains(query))
                }
                guard matched else { continue }

                matches.append(
                    FileSearchMatch(
                        path: childPath,
                        name: name,
                        isDirectory: isDir,
                        isRegularFile: isReg,
                        fileSize: UInt64(max(0, st.st_size)),
                        diskSize: POSIXFileHelpers.allocatedSize(from: st),
                        modifiedAt: POSIXFileHelpers.date(from: st.st_mtimespec),
                        createdAt: POSIXFileHelpers.date(from: st.st_birthtimespec),
                        identity: POSIXFileHelpers.identity(from: st)
                    )
                )

                // Keep memory bounded in largest-files mode (matches main.m trim at top * 20)
                if isLargestMode && matches.count >= largestTopCount * 20 {
                    matches.sort { a, b in
                        if a.diskSize != b.diskSize { return a.diskSize > b.diskSize }
                        return a.fileSize > b.fileSize
                    }
                    matches.removeSubrange(largestTopCount..<matches.count)
                }
            }
        }

        let cancelled = isCancelled()

        if isLargestMode {
            matches.sort { a, b in
                if a.diskSize != b.diskSize { return a.diskSize > b.diskSize }
                if a.fileSize != b.fileSize { return a.fileSize > b.fileSize }
                let byName = a.name.localizedStandardCompare(b.name)
                if byName != .orderedSame { return byName == .orderedAscending }
                return a.path.localizedStandardCompare(b.path) == .orderedAscending
            }
            if matches.count > largestTopCount {
                matches.removeSubrange(largestTopCount..<matches.count)
            }
        } else {
            matches.sort { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory && !b.isDirectory }
                let byName = a.name.localizedStandardCompare(b.name)
                if byName != .orderedSame { return byName == .orderedAscending }
                return a.path.localizedStandardCompare(b.path) == .orderedAscending
            }
        }

        return FileSearchResult(
            matches: matches,
            visitedCount: visited,
            wasCancelled: cancelled,
            reachedLimit: reachedLimit && !cancelled,
            hadUnreadableItems: unreadable
        )
    }
}

// MARK: - Generation-Bound Scan Task Tracker (`WQScanTask.m`)

/// Persists generation-bound scan task state and results separately so a crash between
/// writing the result and updating the task state leaves the task resumable without losing
/// the previous completed result (`WQScanTask.m`).
public actor ScanTaskStore {
    private struct PersistedTaskState: Codable {
        let identifier: String
        let unfinished: Bool
        let userPaused: Bool
        let status: String
        let unitsVersion: Int
    }

    private struct PersistedTaskResult: Codable {
        let result: [String: String]
        let finishedAt: Date?
        let unitsVersion: Int
    }

    private let stateDirectory: URL
    private var tasks: [String: ScanTaskSnapshot] = [:]
    private var cancelHandlers: [String: @Sendable () -> Void] = [:]
    private var globallyPaused = false

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory.standardizedFileURL
    }

    public init(storagePaths: StoragePaths) {
        self.stateDirectory = storagePaths.stateDirectory
            .appendingPathComponent("ScanTasks", isDirectory: true)
    }

    public func task(named name: String) -> ScanTaskSnapshot {
        if let existing = tasks[name] {
            return existing
        }

        let loadedState = loadPersistedState(for: name)
        let loadedResult = loadPersistedResult(for: name)

        let validState = loadedState?.unitsVersion == ScanTaskSnapshot.currentUnitsVersion ? loadedState : nil
        let validResult = loadedResult?.unitsVersion == ScanTaskSnapshot.currentUnitsVersion ? loadedResult : nil

        let userPaused = validState?.userPaused ?? false
        let interrupted = (validState?.unfinished ?? false) && !userPaused
        let snapshot = ScanTaskSnapshot(
            name: name,
            identifier: validState?.identifier ?? UUID().uuidString,
            generation: 0,
            running: false,
            paused: globallyPaused,
            interrupted: interrupted,
            userPaused: userPaused,
            status: validState?.status ?? "",
            fraction: -1,
            finishedAt: validResult?.finishedAt,
            lastResult: validResult?.result,
            unitsVersion: ScanTaskSnapshot.currentUnitsVersion
        )
        tasks[name] = snapshot
        return snapshot
    }

    /// Starts or resumes a scan task, returning its generation token (or 0 if already running and `!fresh`).
    public func begin(
        name: String,
        fresh: Bool,
        onCancel: @escaping @Sendable () -> Void
    ) -> UInt64 {
        var current = task(named: name)
        if current.running && !fresh {
            return 0
        }
        cancelHandlers[name]?()
        if fresh || (!current.interrupted && !current.userPaused) {
            current.identifier = UUID().uuidString
        }
        current.generation += 1
        current.running = true
        current.interrupted = false
        current.userPaused = false
        current.status = ""
        current.fraction = -1
        tasks[name] = current
        cancelHandlers[name] = onCancel
        savePersistedState(current)
        return current.generation
    }

    public func pause(name: String) {
        var current = task(named: name)
        guard current.running else { return }
        cancelHandlers[name]?()
        cancelHandlers[name] = nil
        current.generation += 1
        current.running = false
        current.interrupted = false
        current.userPaused = true
        current.status = "Scan paused"
        current.fraction = -1
        tasks[name] = current
        savePersistedState(current)
    }

    public func setGloballyPaused(_ paused: Bool) {
        globallyPaused = paused
        for key in tasks.keys {
            tasks[key]?.paused = paused
        }
    }

    public func reportProgress(name: String, status: String, fraction: Double = -1, generation: UInt64) {
        guard var current = tasks[name], current.running, current.generation == generation else {
            return
        }
        current.status = status
        current.fraction = fraction
        tasks[name] = current
    }

    public func finish(
        name: String,
        result: [String: String],
        completed: Bool,
        note: String? = nil,
        generation: UInt64
    ) {
        guard var current = tasks[name], current.running, current.generation == generation else {
            return
        }
        let shouldReplace = completed || current.lastResult == nil
        if shouldReplace {
            current.lastResult = result
            current.finishedAt = Date()
        }
        current.running = false
        cancelHandlers[name] = nil
        current.status = completed ? "" : (note ?? "")
        tasks[name] = current

        // Persist result BEFORE task state (WQScanTask.m crash safety invariant)
        if shouldReplace, let storedResult = current.lastResult {
            savePersistedResult(
                PersistedTaskResult(
                    result: storedResult,
                    finishedAt: current.finishedAt,
                    unitsVersion: ScanTaskSnapshot.currentUnitsVersion
                ),
                for: name
            )
        }
        savePersistedState(current)
    }

    private func sanitizedFileName(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.reduce(into: "") { $0.append($1) }
    }

    private func stateFileURL(for name: String) -> URL {
        stateDirectory.appendingPathComponent("task-\(sanitizedFileName(name)).json")
    }

    private func resultFileURL(for name: String) -> URL {
        stateDirectory.appendingPathComponent("task-result-\(sanitizedFileName(name)).json")
    }

    private func loadPersistedState(for name: String) -> PersistedTaskState? {
        let url = stateFileURL(for: name)
        guard let data = try? Data(contentsOf: url, options: .uncached) else { return nil }
        return try? AtomicFileIO.makeDecoder().decode(PersistedTaskState.self, from: data)
    }

    private func loadPersistedResult(for name: String) -> PersistedTaskResult? {
        let url = resultFileURL(for: name)
        guard let data = try? Data(contentsOf: url, options: .uncached) else { return nil }
        return try? AtomicFileIO.makeDecoder().decode(PersistedTaskResult.self, from: data)
    }

    private func savePersistedState(_ snapshot: ScanTaskSnapshot) {
        let persisted = PersistedTaskState(
            identifier: snapshot.identifier,
            unfinished: snapshot.running || snapshot.interrupted || snapshot.userPaused,
            userPaused: snapshot.userPaused,
            status: snapshot.status,
            unitsVersion: ScanTaskSnapshot.currentUnitsVersion
        )
        if let data = try? AtomicFileIO.makeEncoder().encode(persisted) {
            try? AtomicFileIO.writeAtomically(data, to: stateFileURL(for: snapshot.name))
        }
    }

    private func savePersistedResult(_ persisted: PersistedTaskResult, for name: String) {
        if let data = try? AtomicFileIO.makeEncoder().encode(persisted) {
            try? AtomicFileIO.writeAtomically(data, to: resultFileURL(for: name))
        }
    }
}
