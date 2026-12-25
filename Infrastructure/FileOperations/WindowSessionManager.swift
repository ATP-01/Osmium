import Foundation

/// Pure state model faithful to `WQWindowList` (`WQWindows.m`):
/// manages up to 12 windows (`WindowSessionConstants.maxWindows`), each with 4 tab stacks,
/// tracks MRU order (`recentlyUsed`), and serializes to/from `savedForm`.
public struct WindowListModel: Sendable, Hashable {
    public private(set) var windows: [WindowRecord]
    public private(set) var currentIndex: Int
    private var recentOrder: [String] // most recently used window IDs first

    public var currentWindow: WindowRecord {
        windows[currentIndex]
    }

    public var recentlyUsed: [WindowRecord] {
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        return recentOrder.compactMap { byID[$0] }
    }

    public init(savedState: WindowSessionSavedState? = nil) {
        var loaded: [WindowRecord] = []
        var seen = Set<String>()

        if let savedState {
            for record in savedState.windows {
                if loaded.count == WindowSessionConstants.maxWindows { break }
                let id = (!record.id.isEmpty && !seen.contains(record.id)) ? record.id : UUID().uuidString
                seen.insert(id)
                let sanitizedStacks = record.tabStacks.map { Self.sanitizeEntries($0) }
                loaded.append(
                    WindowRecord(
                        id: id,
                        selectedTab: record.selectedTab,
                        tabStacks: sanitizedStacks
                    )
                )
            }
        }

        if loaded.isEmpty {
            loaded.append(WindowRecord())
        }

        self.windows = loaded
        let requestedIndex = savedState?.currentIndex ?? 0
        self.currentIndex = (0..<loaded.count).contains(requestedIndex) ? requestedIndex : 0

        let frontID = loaded[self.currentIndex].id
        var recent = [frontID]
        for w in loaded where w.id != frontID {
            recent.append(w.id)
        }
        self.recentOrder = recent
    }

    public init(savedForm: [String: Any]?) {
        guard let savedForm,
              let rawWindows = savedForm["windows"] as? [[String: Any]] else {
            self.init(savedState: nil)
            return
        }

        var records: [WindowRecord] = []
        var seen = Set<String>()
        for raw in rawWindows {
            if records.count == WindowSessionConstants.maxWindows { break }
            let rawID = raw["id"] as? String
            let id = (rawID != nil && !rawID!.isEmpty && !seen.contains(rawID!)) ? rawID! : UUID().uuidString
            seen.insert(id)

            var stacks = Array(repeating: [WindowTabEntry](), count: WindowSessionConstants.tabCount)
            stacks[0] = Self.parseSavedEntries(raw["folders"])
            if let otherTabs = raw["tabs"] as? [Any] {
                for tab in 1..<WindowSessionConstants.tabCount where (tab - 1) < otherTabs.count {
                    stacks[tab] = Self.parseSavedEntries(otherTabs[tab - 1])
                }
            }
            let tab = (raw["tab"] as? Int) ?? 0
            records.append(WindowRecord(id: id, selectedTab: tab, tabStacks: stacks))
        }
        let current = (savedForm["current"] as? Int) ?? 0
        self.init(savedState: WindowSessionSavedState(windows: records, currentIndex: current))
    }

    public var savedState: WindowSessionSavedState {
        WindowSessionSavedState(windows: windows, currentIndex: currentIndex)
    }

    /// Exports the exact dictionary schema of `-[WQWindowList savedForm]`.
    public func savedFormDictionary() -> [String: Any] {
        let encodedWindows: [[String: Any]] = windows.map { window in
            var extraTabs: [[[String: Any]]] = []
            for tab in 1..<WindowSessionConstants.tabCount {
                extraTabs.append(Self.encodeEntries(window.entries(forTab: tab)))
            }
            return [
                "id": window.id,
                "folders": Self.encodeEntries(window.entries(forTab: 0)),
                "tab": window.selectedTab,
                "tabs": extraTabs
            ]
        }
        return [
            "windows": encodedWindows,
            "current": currentIndex
        ]
    }

    public func window(withID id: String) -> WindowRecord? {
        windows.first { $0.id == id }
    }

    @discardableResult
    public mutating func addWindow(folders: [WindowTabEntry] = []) -> WindowRecord? {
        guard windows.count < WindowSessionConstants.maxWindows else { return nil }
        let record = WindowRecord(folders: Self.sanitizeEntries(folders))
        let insertIndex = currentIndex + 1
        windows.insert(record, at: insertIndex)
        selectWindow(id: record.id)
        return record
    }

    @discardableResult
    public mutating func addWindowCopying(_ source: WindowRecord) -> WindowRecord? {
        guard windows.count < WindowSessionConstants.maxWindows else { return nil }
        let copy = WindowRecord(
            id: UUID().uuidString,
            selectedTab: source.selectedTab,
            tabStacks: source.tabStacks.map { Self.sanitizeEntries($0) }
        )
        let insertIndex = currentIndex + 1
        windows.insert(copy, at: insertIndex)
        selectWindow(id: copy.id)
        return copy
    }

    @discardableResult
    public mutating func selectWindow(id: String) -> Bool {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return false }
        currentIndex = idx
        recentOrder.removeAll { $0 == id }
        recentOrder.insert(id, at: 0)
        return true
    }

    @discardableResult
    public mutating func closeWindow(id: String) -> WindowRecord {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else {
            return currentWindow
        }
        let wasFront = (windows[currentIndex].id == id)
        let previousFrontID = windows[currentIndex].id
        windows.remove(at: idx)
        recentOrder.removeAll { $0 == id }

        if windows.isEmpty {
            let empty = WindowRecord()
            windows.append(empty)
            recentOrder = [empty.id]
            currentIndex = 0
            return empty
        }

        let nextID = wasFront ? (recentOrder.first ?? windows[0].id) : previousFrontID
        selectWindow(id: nextID)
        return currentWindow
    }

    public mutating func updateStack(_ entries: [WindowTabEntry], forTab tab: Int, inWindowID id: String) -> Bool {
        guard (0..<WindowSessionConstants.tabCount).contains(tab),
              let idx = windows.firstIndex(where: { $0.id == id }) else {
            return false
        }
        windows[idx].setEntries(Self.sanitizeEntries(entries), forTab: tab)
        return true
    }

    public mutating func selectTab(_ tab: Int, inWindowID id: String) -> Bool {
        guard (0..<WindowSessionConstants.tabCount).contains(tab),
              let idx = windows.firstIndex(where: { $0.id == id }) else {
            return false
        }
        windows[idx].selectedTab = tab
        return true
    }

    /// Faithful to `WQWindowFoldersExisting`: retains entries up to the first missing folder; tools always stay.
    public static func pruneMissingFolders(
        in entries: [WindowTabEntry],
        exists: (String) -> Bool
    ) -> [WindowTabEntry] {
        var kept: [WindowTabEntry] = []
        for entry in entries {
            switch entry {
            case .tool:
                kept.append(entry)
            case .folder(let path, _, _, _):
                guard exists(path) else { return kept }
                kept.append(entry)
            }
        }
        return kept
    }

    private static func sanitizeEntries(_ entries: [WindowTabEntry]) -> [WindowTabEntry] {
        entries.compactMap { entry in
            switch entry {
            case .tool:
                return entry
            case .folder(let path, let title, let readOnly, let titleKey):
                guard path.hasPrefix("/") else { return nil }
                let resolvedTitle = title.isEmpty
                    ? (POSIXFileHelpers.lastPathComponent(of: path).isEmpty ? "/" : POSIXFileHelpers.lastPathComponent(of: path))
                    : title
                let validKey = titleKey.flatMap { WindowSessionConstants.builtInTitleKeys.contains($0) ? $0 : nil }
                return .folder(path: path, title: resolvedTitle, readOnly: readOnly, titleKey: validKey)
            }
        }
    }

    private static func parseSavedEntries(_ raw: Any?) -> [WindowTabEntry] {
        guard let array = raw as? [Any] else { return [] }
        var result: [WindowTabEntry] = []
        for item in array {
            guard let dict = item as? [String: Any] else { continue }
            if let screenName = dict["screen"] as? String,
               let screen = WindowToolScreen(rawValue: screenName) {
                result.append(.tool(screen: screen))
                continue
            }
            guard let path = dict["path"] as? String, path.hasPrefix("/") else { continue }
            let rawTitle = dict["title"] as? String
            let title = (rawTitle != nil && !rawTitle!.isEmpty)
                ? rawTitle!
                : (POSIXFileHelpers.lastPathComponent(of: path).isEmpty ? "/" : POSIXFileHelpers.lastPathComponent(of: path))
            let readOnly = (dict["readOnly"] as? Bool) ?? false
            let rawKey = dict["titleKey"] as? String
            let titleKey = rawKey.flatMap { WindowSessionConstants.builtInTitleKeys.contains($0) ? $0 : nil }
            result.append(.folder(path: path, title: title, readOnly: readOnly, titleKey: titleKey))
        }
        return result
    }

    private static func encodeEntries(_ entries: [WindowTabEntry]) -> [[String: Any]] {
        entries.map { entry in
            switch entry {
            case .tool(let screen):
                return ["screen": screen.rawValue]
            case .folder(let path, let title, let readOnly, let titleKey):
                var dict: [String: Any] = [
                    "path": path,
                    "title": title,
                    "readOnly": readOnly
                ]
                if let titleKey {
                    dict["titleKey"] = titleKey
                }
                return dict
            }
        }
    }
}

// MARK: - WindowSessionManager (12-Window Persistence + 3-Window Live Keep-Alive / Eviction)

/// Actor implementing `WQWindowManager`'s 12-window persistence and 3-window LRU keep-alive / eviction semantics,
/// unsaved-editor retention, memory-warning trim, on-disk card snapshot management, and folder-existence pruning on rebuild.
public actor WindowSessionManager: WindowSessionProtocol {
    private let stateURL: URL
    private let cardsDirectory: URL
    private let maxLiveWindows: Int
    private let pathExists: @Sendable (String) -> Bool

    private var list: WindowListModel
    private var live: [String: WindowLiveState] = [:]
    private var cardCache: [String: Data] = [:]
    private var switchGeneration: UInt64 = 0

    // Public because public default arguments cannot reference internal helpers.
    public static func defaultPathExists(_ path: String) -> Bool {
        if let st = POSIXFileHelpers.lstatItem(at: path) {
            return POSIXFileHelpers.isDirectory(st.st_mode)
        }
        return false
    }

    public init(
        stateURL: URL,
        cardsDirectory: URL,
        maxLiveWindows: Int = WindowSessionConstants.maxLiveWindows,
        restoreWindows: Bool = true,
        pathExists: @escaping @Sendable (String) -> Bool = { WindowSessionManager.defaultPathExists($0) }
    ) {
        self.stateURL = stateURL.standardizedFileURL
        self.cardsDirectory = cardsDirectory.standardizedFileURL
        self.maxLiveWindows = max(1, maxLiveWindows)
        self.pathExists = pathExists

        let saved: WindowSessionSavedState?
        if let data = try? Data(contentsOf: stateURL, options: .uncached),
           let decoded = try? AtomicFileIO.makeDecoder().decode(WindowSessionSavedState.self, from: data) {
            saved = decoded
        } else {
            saved = nil
        }

        var initialList = WindowListModel(savedState: saved)
        if !restoreWindows {
            let front = initialList.currentWindow
            for w in initialList.windows where w.id != front.id {
                initialList.closeWindow(id: w.id)
            }
        }
        self.list = initialList

        // Hydrate the current front window as live
        let front = initialList.currentWindow
        self.live[front.id] = WindowLiveState(
            windowID: front.id,
            loadedAt: Date(),
            hasUnsavedChanges: false,
            hydratedStacks: front.tabStacks
        )
        Self.pruneOrphanedCards(validIDs: Set(initialList.windows.map(\.id)), cardsDirectory: cardsDirectory)
        Self.persistState(initialList.savedState, to: stateURL)
    }

    public init(
        storagePaths: StoragePaths,
        restoreWindows: Bool = true,
        pathExists: @escaping @Sendable (String) -> Bool = { WindowSessionManager.defaultPathExists($0) }
    ) {
        self.init(
            stateURL: storagePaths.stateDirectory.appendingPathComponent("windows.json"),
            cardsDirectory: storagePaths.stateDirectory.appendingPathComponent("WindowCards", isDirectory: true),
            restoreWindows: restoreWindows,
            pathExists: pathExists
        )
    }

    // MARK: - Queries

    public func allWindows() async -> [WindowRecord] {
        list.windows
    }

    public func currentWindow() async -> WindowRecord {
        list.currentWindow
    }

    public func recentlyUsedWindows() async -> [WindowRecord] {
        list.recentlyUsed
    }

    public func liveWindowIDs() async -> Set<String> {
        Set(live.keys)
    }

    public func liveState(forWindowID id: String) async -> WindowLiveState? {
        live[id]
    }

    public func anyUnsavedEditor() async -> Bool {
        live.values.contains { $0.hasUnsavedChanges }
    }

    public func savedState() async -> WindowSessionSavedState {
        list.savedState
    }

    public func savedFormDictionary() async -> [String: Any] {
        list.savedFormDictionary()
    }

    public func currentSwitchGeneration() async -> UInt64 {
        switchGeneration
    }

    // MARK: - Window Creation & Duplication

    public func addWindow(folders: [WindowTabEntry] = []) async throws -> WindowRecord {
        guard let created = list.addWindow(folders: folders) else {
            throw FileOperationError.windowLimitReached(WindowSessionConstants.maxWindows)
        }
        switchGeneration += 1
        live[created.id] = WindowLiveState(
            windowID: created.id,
            loadedAt: Date(),
            hasUnsavedChanges: false,
            hydratedStacks: created.tabStacks
        )
        _ = trimLiveWindows()
        Self.persistState(list.savedState, to: stateURL)
        return created
    }

    public func duplicateCurrentWindow() async throws -> WindowRecord {
        let source = list.currentWindow
        guard let copy = list.addWindowCopying(source) else {
            throw FileOperationError.windowLimitReached(WindowSessionConstants.maxWindows)
        }
        switchGeneration += 1
        live[copy.id] = WindowLiveState(
            windowID: copy.id,
            loadedAt: Date(),
            hasUnsavedChanges: false,
            hydratedStacks: copy.tabStacks
        )
        if let card = loadCardData(forWindowID: source.id) {
            storeCardData(card, forWindowID: copy.id)
        }
        _ = trimLiveWindows()
        Self.persistState(list.savedState, to: stateURL)
        return copy
    }

    // MARK: - Selection, Hydration & LRU Eviction

    @discardableResult
    public func selectWindow(id: String) async throws -> WindowEvictionReport {
        guard let record = list.window(withID: id) else {
            throw FileOperationError.itemNotFound("Window \(id)")
        }
        switchGeneration += 1

        // Rebuild evicted window on demand, pruning any folders deleted from disk meanwhile
        if live[id] == nil {
            let prunedStacks = record.tabStacks.map { stack in
                WindowListModel.pruneMissingFolders(in: stack, exists: pathExists)
            }
            for (tab, stack) in prunedStacks.enumerated() {
                _ = list.updateStack(stack, forTab: tab, inWindowID: id)
            }
            live[id] = WindowLiveState(
                windowID: id,
                loadedAt: Date(),
                hasUnsavedChanges: false,
                hydratedStacks: prunedStacks
            )
        }

        _ = list.selectWindow(id: id)
        let report = trimLiveWindows()
        Self.persistState(list.savedState, to: stateURL)
        return report
    }

    /// Keeps the `maxLiveWindows` (3) most recently used windows live plus any window with unsaved changes.
    /// Evicted windows drop their live state while retaining their persisted `WindowRecord` and on-disk card.
    @discardableResult
    public func trimLiveWindows() -> WindowEvictionReport {
        let recent = list.recentlyUsed
        let keepSet = Set(recent.prefix(maxLiveWindows).map(\.id))
        let validIDs = Set(list.windows.map(\.id))

        var evicted: [String] = []
        var preservedUnsaved: [String] = []

        for id in Array(live.keys) {
            if !validIDs.contains(id) {
                live.removeValue(forKey: id)
                evicted.append(id)
                continue
            }
            if keepSet.contains(id) {
                continue
            }
            if live[id]?.hasUnsavedChanges == true {
                preservedUnsaved.append(id)
                continue
            }
            live.removeValue(forKey: id)
            evicted.append(id)
        }

        for id in Array(cardCache.keys) where !validIDs.contains(id) {
            cardCache.removeValue(forKey: id)
        }

        return WindowEvictionReport(
            evictedWindowIDs: evicted.sorted(),
            preservedUnsavedWindowIDs: preservedUnsaved.sorted(),
            liveWindowIDs: Array(live.keys).sorted(),
            reason: .lruTrim
        )
    }

    /// Faithful to `-[WQWindowManager memoryWarning]`: evicts every live window except the front window
    /// and any window holding unsaved editor changes; also drops non-front in-memory card caches.
    public func handleMemoryWarning() async -> WindowEvictionReport {
        let frontID = list.currentWindow.id
        var evicted: [String] = []
        var preservedUnsaved: [String] = []

        for id in Array(live.keys) {
            if id == frontID { continue }
            if live[id]?.hasUnsavedChanges == true {
                preservedUnsaved.append(id)
                continue
            }
            live.removeValue(forKey: id)
            evicted.append(id)
        }

        for id in Array(cardCache.keys) where id != frontID {
            cardCache.removeValue(forKey: id)
        }

        return WindowEvictionReport(
            evictedWindowIDs: evicted.sorted(),
            preservedUnsavedWindowIDs: preservedUnsaved.sorted(),
            liveWindowIDs: Array(live.keys).sorted(),
            reason: .memoryWarning
        )
    }

    // MARK: - Closing Windows

    public func closeWindow(id: String, force: Bool = false) async throws -> WindowRecord {
        guard list.window(withID: id) != nil else {
            throw FileOperationError.itemNotFound("Window \(id)")
        }
        if !force && live[id]?.hasUnsavedChanges == true {
            throw FileOperationError.protectedPath("Window \(id) has unsaved changes.")
        }

        let wasFront = (list.currentWindow.id == id)
        let next = list.closeWindow(id: id)
        live.removeValue(forKey: id)
        removeCardData(forWindowID: id)

        if wasFront || live[next.id] == nil {
            let prunedStacks = next.tabStacks.map { stack in
                WindowListModel.pruneMissingFolders(in: stack, exists: pathExists)
            }
            for (tab, stack) in prunedStacks.enumerated() {
                _ = list.updateStack(stack, forTab: tab, inWindowID: next.id)
            }
            live[next.id] = WindowLiveState(
                windowID: next.id,
                loadedAt: Date(),
                hasUnsavedChanges: live[next.id]?.hasUnsavedChanges ?? false,
                hydratedStacks: prunedStacks
            )
            _ = trimLiveWindows()
        }

        Self.persistState(list.savedState, to: stateURL)
        return list.currentWindow
    }

    /// Closes all windows except the front window and any windows with unsaved editors.
    /// Returns the count of non-front windows kept because of unsaved changes.
    public func closeOtherWindows() async throws -> Int {
        let frontID = list.currentWindow.id
        var keptUnsaved = 0
        for window in list.windows where window.id != frontID {
            if live[window.id]?.hasUnsavedChanges == true {
                keptUnsaved += 1
                continue
            }
            _ = list.closeWindow(id: window.id)
            live.removeValue(forKey: window.id)
            removeCardData(forWindowID: window.id)
        }
        Self.persistState(list.savedState, to: stateURL)
        return keptUnsaved
    }

    // MARK: - Window Mutations & Card Snapshots

    public func setUnsavedChanges(_ hasUnsaved: Bool, forWindowID id: String) async {
        guard var state = live[id] else { return }
        state.hasUnsavedChanges = hasUnsaved
        live[id] = state
    }

    public func updateStack(_ entries: [WindowTabEntry], forTab tab: Int, inWindowID id: String) async throws {
        guard list.updateStack(entries, forTab: tab, inWindowID: id) else {
            throw FileOperationError.itemNotFound("Window \(id) tab \(tab)")
        }
        if var state = live[id], let updated = list.window(withID: id) {
            state.hydratedStacks = updated.tabStacks
            live[id] = state
        }
        Self.persistState(list.savedState, to: stateURL)
    }

    public func selectTab(_ tab: Int, inWindowID id: String) async throws {
        guard list.selectTab(tab, inWindowID: id) else {
            throw FileOperationError.itemNotFound("Window \(id) tab \(tab)")
        }
        Self.persistState(list.savedState, to: stateURL)
    }

    public func storeCardData(_ data: Data, forWindowID id: String) {
        guard list.window(withID: id) != nil else { return }
        cardCache[id] = data
        let cardURL = cardsDirectory.appendingPathComponent("\(id).card")
        try? AtomicFileIO.writeAtomically(data, to: cardURL)
    }

    public func loadCardData(forWindowID id: String) -> Data? {
        if let cached = cardCache[id] {
            return cached
        }
        let cardURL = cardsDirectory.appendingPathComponent("\(id).card")
        guard let data = try? Data(contentsOf: cardURL, options: .uncached) else { return nil }
        cardCache[id] = data
        return data
    }

    private func removeCardData(forWindowID id: String) {
        cardCache.removeValue(forKey: id)
        let cardURL = cardsDirectory.appendingPathComponent("\(id).card")
        try? FileManager().removeItem(at: cardURL)
    }

    private static func pruneOrphanedCards(validIDs: Set<String>, cardsDirectory: URL) {
        let fm = FileManager()
        guard let files = try? fm.contentsOfDirectory(atPath: cardsDirectory.path) else { return }
        let expected = Set(validIDs.map { "\($0).card" })
        for file in files where !expected.contains(file) {
            try? fm.removeItem(at: cardsDirectory.appendingPathComponent(file))
        }
    }

    private static func persistState(_ state: WindowSessionSavedState, to url: URL) {
        if let data = try? AtomicFileIO.makeEncoder().encode(state) {
            try? AtomicFileIO.writeAtomically(data, to: url)
        }
    }
}
