import Foundation

public enum WindowSessionConstants {
    public static let maxWindows = 12
    public static let tabCount = 4
    public static let maxLiveWindows = 3
    public static let builtInTitleKeys: Set<String> = [
        "App Data",
        "App Groups",
        "Extension Data",
        "Internal Daemons",
        "App Bundles",
        "System Data",
        "App Backups",
        "File Backups",
        "Backups"
    ]
}

public enum WindowToolScreen: String, Codable, Sendable, Hashable, CaseIterable {
    case apps
    case clean
    case backups

    public static func defaultScreen(forTab tab: Int) -> WindowToolScreen? {
        switch tab {
        case 1: return .apps
        case 2: return .clean
        case 3: return .backups
        default: return nil
        }
    }
}

public enum WindowTabEntry: Codable, Sendable, Hashable {
    case folder(path: String, title: String, readOnly: Bool, titleKey: String?)
    case tool(screen: WindowToolScreen)

    public var isTool: Bool {
        if case .tool = self { return true }
        return false
    }

    public var folderPath: String? {
        if case .folder(let path, _, _, _) = self { return path }
        return nil
    }
}

public struct WindowRecord: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public var selectedTab: Int
    public var tabStacks: [[WindowTabEntry]]

    public init(
        id: String = UUID().uuidString,
        selectedTab: Int = 0,
        folders: [WindowTabEntry] = [],
        tabStacks: [[WindowTabEntry]]? = nil
    ) {
        self.id = id
        self.selectedTab = (0..<WindowSessionConstants.tabCount).contains(selectedTab) ? selectedTab : 0
        if let tabStacks {
            var normalized = Array(repeating: [WindowTabEntry](), count: WindowSessionConstants.tabCount)
            for idx in 0..<min(tabStacks.count, WindowSessionConstants.tabCount) {
                normalized[idx] = tabStacks[idx]
            }
            self.tabStacks = normalized
        } else {
            var stacks = Array(repeating: [WindowTabEntry](), count: WindowSessionConstants.tabCount)
            stacks[0] = folders
            self.tabStacks = stacks
        }
    }

    public var folders: [WindowTabEntry] {
        get { tabStacks[0] }
        set { tabStacks[0] = newValue }
    }

    public func entries(forTab tab: Int) -> [WindowTabEntry] {
        guard (0..<WindowSessionConstants.tabCount).contains(tab) else { return [] }
        return tabStacks[tab]
    }

    public mutating func setEntries(_ entries: [WindowTabEntry], forTab tab: Int) {
        guard (0..<WindowSessionConstants.tabCount).contains(tab) else { return }
        tabStacks[tab] = entries
    }

    public var frontEntry: WindowTabEntry? {
        if let top = tabStacks[selectedTab].last {
            return top
        }
        if let defaultTool = WindowToolScreen.defaultScreen(forTab: selectedTab) {
            return .tool(screen: defaultTool)
        }
        return nil
    }
}

public struct WindowSessionSavedState: Codable, Sendable, Hashable {
    public let windows: [WindowRecord]
    public let currentIndex: Int

    public init(windows: [WindowRecord], currentIndex: Int) {
        self.windows = windows
        self.currentIndex = currentIndex
    }
}

public struct WindowLiveState: Sendable, Hashable {
    public let windowID: String
    public var loadedAt: Date
    public var hasUnsavedChanges: Bool
    public var hydratedStacks: [[WindowTabEntry]]

    public init(
        windowID: String,
        loadedAt: Date = Date(),
        hasUnsavedChanges: Bool = false,
        hydratedStacks: [[WindowTabEntry]]
    ) {
        self.windowID = windowID
        self.loadedAt = loadedAt
        self.hasUnsavedChanges = hasUnsavedChanges
        self.hydratedStacks = hydratedStacks
    }
}

public enum WindowEvictionReason: String, Codable, Sendable, Hashable {
    case lruTrim
    case memoryWarning
    case closed
}

public struct WindowEvictionReport: Sendable, Hashable {
    public let evictedWindowIDs: [String]
    public let preservedUnsavedWindowIDs: [String]
    public let liveWindowIDs: [String]
    public let reason: WindowEvictionReason

    public init(
        evictedWindowIDs: [String],
        preservedUnsavedWindowIDs: [String],
        liveWindowIDs: [String],
        reason: WindowEvictionReason
    ) {
        self.evictedWindowIDs = evictedWindowIDs
        self.preservedUnsavedWindowIDs = preservedUnsavedWindowIDs
        self.liveWindowIDs = liveWindowIDs
        self.reason = reason
    }
}

public protocol WindowSessionProtocol: Sendable {
    func allWindows() async -> [WindowRecord]
    func currentWindow() async -> WindowRecord
    func recentlyUsedWindows() async -> [WindowRecord]
    func liveWindowIDs() async -> Set<String>
    func addWindow(folders: [WindowTabEntry]) async throws -> WindowRecord
    func duplicateCurrentWindow() async throws -> WindowRecord
    func selectWindow(id: String) async throws -> WindowEvictionReport
    func closeWindow(id: String, force: Bool) async throws -> WindowRecord
    func closeOtherWindows() async throws -> Int
    func setUnsavedChanges(_ hasUnsaved: Bool, forWindowID id: String) async
    func updateStack(_ entries: [WindowTabEntry], forTab tab: Int, inWindowID id: String) async throws
    func selectTab(_ tab: Int, inWindowID id: String) async throws
    func handleMemoryWarning() async -> WindowEvictionReport
    func savedState() async -> WindowSessionSavedState
}
