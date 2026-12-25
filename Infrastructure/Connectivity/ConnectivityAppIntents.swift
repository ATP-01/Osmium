// SPDX-License-Identifier: GPL-3.0-or-later
// AppIntents bridge reusing Osmium's IntentDispatcher engine (no UI / no WidgetBundle @main).
// Adapted from WQ Files (WQShortcuts.swift) and Facet (BadgeIntents.swift / FacetWidgets.swift).

import Foundation
#if canImport(AppIntents)
import AppIntents

/// Process-wide runtime registry connecting AppIntents to an `IntentDispatcher`.
public final class ConnectivityIntentRuntime: @unchecked Sendable {
    public static let shared = ConnectivityIntentRuntime()

    private let lock = NSLock()
    private var dispatcher: IntentDispatcher

    public init(dispatcher: IntentDispatcher = IntentDispatcher()) {
        self.dispatcher = dispatcher
    }

    public func currentDispatcher() -> IntentDispatcher {
        lock.lock()
        defer { lock.unlock() }
        return dispatcher
    }

    public func installDispatcher(_ dispatcher: IntentDispatcher) {
        lock.lock()
        self.dispatcher = dispatcher
        lock.unlock()
    }
}

public struct OsmiumIntentFailure: Error, CustomLocalizedStringResourceConvertible {
    public let message: String
    public init(message: String) { self.message = message }
    public var localizedStringResource: LocalizedStringResource { "\(message)" }
}

private func dispatchViaRuntime(_ action: IntentAction) async throws -> IntentDispatchResult {
    do {
        return try await ConnectivityIntentRuntime.shared.currentDispatcher().dispatch(action: action)
    } catch {
        throw OsmiumIntentFailure(message: error.localizedDescription)
    }
}

// MARK: - Badge App Entity (Facet BadgeIntents)

public struct OsmiumBadgeAppEntity: AppEntity {
    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "App")
    public static let defaultQuery = OsmiumBadgeAppEntityQuery()

    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(displayName)", subtitle: "\(id)")
    }
}

public struct OsmiumBadgeAppEntityQuery: EntityStringQuery {
    public init() {}

    private func loadAll() async -> [OsmiumBadgeAppEntity] {
        let items = (try? await ConnectivityIntentRuntime.shared.currentDispatcher().listBadgeApps()) ?? []
        return items.map { OsmiumBadgeAppEntity(id: $0.id, displayName: $0.displayName) }
    }

    public func entities(for identifiers: [String]) async throws -> [OsmiumBadgeAppEntity] {
        let all = await loadAll()
        let map = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return identifiers.map { id in
            map[id] ?? OsmiumBadgeAppEntity(id: id, displayName: id.split(separator: ".").last.map(String.init) ?? id)
        }
    }

    public func entities(matching string: String) async throws -> [OsmiumBadgeAppEntity] {
        let all = await loadAll()
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.displayName.localizedCaseInsensitiveContains(query)
                || $0.id.localizedCaseInsensitiveContains(query)
        }
    }

    public func suggestedEntities() async throws -> [OsmiumBadgeAppEntity] {
        await loadAll()
    }
}

// MARK: - File Shortcut Intents (WQShortcuts)

public struct OsmiumListFolderIntent: AppIntent {
    public static let title: LocalizedStringResource = "List Folder"
    public static let description = IntentDescription("Lists item paths inside a folder.", categoryName: "Files")
    public static let openAppWhenRun = false

    @Parameter(title: "Folder")
    public var folder: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        let result = try await dispatchViaRuntime(.listFolder(path: folder))
        return .result(value: result.paths)
    }
}

public struct OsmiumGetFileIntent: AppIntent {
    public static let title: LocalizedStringResource = "Get File"
    public static let description = IntentDescription("Exports a file for the next Shortcuts action.", categoryName: "Files")
    public static let openAppWhenRun = false

    @Parameter(title: "File")
    public var path: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let result = try await dispatchViaRuntime(.getFile(path: path))
        let url = URL(fileURLWithPath: result.path ?? "")
        return .result(value: IntentFile(fileURL: url, filename: url.lastPathComponent))
    }
}

public struct OsmiumSaveFileIntent: AppIntent {
    public static let title: LocalizedStringResource = "Save File"
    public static let description = IntentDescription("Saves a file into a folder. Replace Existing is off by default.", categoryName: "Files")
    public static let openAppWhenRun = false

    @Parameter(title: "File")
    public var file: IntentFile

    @Parameter(title: "Folder")
    public var folder: String

    @Parameter(title: "Name")
    public var name: String?

    @Parameter(title: "Replace Existing", default: false)
    public var replace: Bool

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let wanted = (name?.isEmpty == false ? name! : file.filename)
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("osmium-import-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let local = staging.appendingPathComponent("file")
        try file.data.write(to: local)
        let result = try await dispatchViaRuntime(.saveFile(localFilePath: local.path, folderPath: folder, name: wanted, replace: replace))
        return .result(value: result.path ?? "")
    }
}

public struct OsmiumCopyItemIntent: AppIntent {
    public static let title: LocalizedStringResource = "Copy File or Folder"
    public static let description = IntentDescription("Copies a file or folder into another folder without overwriting.", categoryName: "Files")
    public static let openAppWhenRun = false

    @Parameter(title: "Item")
    public var path: String

    @Parameter(title: "To Folder")
    public var folder: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let result = try await dispatchViaRuntime(.copy(sourcePath: path, destinationFolder: folder))
        return .result(value: result.path ?? "")
    }
}

public struct OsmiumMoveItemIntent: AppIntent {
    public static let title: LocalizedStringResource = "Move File or Folder"
    public static let description = IntentDescription("Moves a file or folder without overwriting existing items.", categoryName: "Files")
    public static let openAppWhenRun = false

    @Parameter(title: "Item")
    public var path: String

    @Parameter(title: "To Folder")
    public var folder: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let result = try await dispatchViaRuntime(.move(sourcePath: path, destinationFolder: folder))
        return .result(value: result.path ?? "")
    }
}

public struct OsmiumRenameItemIntent: AppIntent {
    public static let title: LocalizedStringResource = "Rename File or Folder"
    public static let description = IntentDescription("Renames a file or folder.", categoryName: "Files")
    public static let openAppWhenRun = false

    @Parameter(title: "Item")
    public var path: String

    @Parameter(title: "New Name")
    public var name: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let result = try await dispatchViaRuntime(.rename(path: path, newName: name))
        return .result(value: result.path ?? "")
    }
}

public struct OsmiumNewFolderIntent: AppIntent {
    public static let title: LocalizedStringResource = "New Folder"
    public static let description = IntentDescription("Creates a new folder.", categoryName: "Files")
    public static let openAppWhenRun = false

    @Parameter(title: "Name")
    public var name: String

    @Parameter(title: "In Folder")
    public var folder: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let result = try await dispatchViaRuntime(.newFolder(folderPath: folder, name: name))
        return .result(value: result.path ?? "")
    }
}

public struct OsmiumDeleteItemIntent: AppIntent {
    public static let title: LocalizedStringResource = "Delete File or Folder"
    public static let description = IntentDescription("Deletes a file or folder when Shortcuts Change and Allow Deleting are enabled.", categoryName: "Files")
    public static let openAppWhenRun = false

    @Parameter(title: "Item")
    public var path: String

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = try await dispatchViaRuntime(.delete(path: path))
        return .result()
    }
}

// MARK: - App Maintenance Intents (WQShortcuts)

public struct OsmiumCleanAppCachesIntent: AppIntent {
    public static let title: LocalizedStringResource = "Clean App Caches"
    public static let description = IntentDescription("Clears Library/Caches and tmp for an app.", categoryName: "Apps")
    public static let openAppWhenRun = false

    @Parameter(title: "App Bundle ID")
    public var bundleID: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        let result = try await dispatchViaRuntime(.cleanAppCaches(bundleID: bundleID))
        return .result(value: Int(clamping: result.bytesFreed))
    }
}

public struct OsmiumCleanAllAppCachesIntent: AppIntent {
    public static let title: LocalizedStringResource = "Clean All App Caches"
    public static let description = IntentDescription("Clears caches for all eligible apps.", categoryName: "Apps")
    public static let openAppWhenRun = false

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        let result = try await dispatchViaRuntime(.cleanAllAppCaches)
        return .result(value: Int(clamping: result.bytesFreed))
    }
}

public struct OsmiumBackupAppIntent: AppIntent {
    public static let title: LocalizedStringResource = "Back Up App Data"
    public static let description = IntentDescription("Backs up an app's data container.", categoryName: "Apps")
    public static let openAppWhenRun = false

    @Parameter(title: "App Bundle ID")
    public var bundleID: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let result = try await dispatchViaRuntime(.backupApp(bundleID: bundleID))
        return .result(value: result.path ?? "")
    }
}

public struct OsmiumBackupAppGroupIntent: AppIntent {
    public static let title: LocalizedStringResource = "Back Up App Group"
    public static let description = IntentDescription("Backs up an App Group container.", categoryName: "Apps")
    public static let openAppWhenRun = false

    @Parameter(title: "App Group ID")
    public var groupID: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let result = try await dispatchViaRuntime(.backupAppGroup(groupID: groupID))
        return .result(value: result.path ?? "")
    }
}

public struct OsmiumListBackupsIntent: AppIntent {
    public static let title: LocalizedStringResource = "List App Backups"
    public static let description = IntentDescription("Lists backups newest first for an app or App Group.", categoryName: "Apps")
    public static let openAppWhenRun = false

    @Parameter(title: "App or App Group ID")
    public var identifier: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
        let result = try await dispatchViaRuntime(.listBackups(identifier: identifier))
        return .result(value: result.paths)
    }
}

public struct OsmiumRestoreBackupIntent: AppIntent {
    public static let title: LocalizedStringResource = "Restore App Backup"
    public static let description = IntentDescription("Restores a verified backup into its app or App Group.", categoryName: "Apps")
    public static let openAppWhenRun = false

    @Parameter(title: "Backup Folder")
    public var backup: String

    public init() {}

    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let result = try await dispatchViaRuntime(.restoreBackup(backupPath: backup))
        return .result(value: result.path ?? "")
    }
}

// MARK: - Badge & SpringBoard Intents (Facet BadgeIntents / Control Widgets)

public struct OsmiumClearAllBadgesIntent: AppIntent {
    public static let title: LocalizedStringResource = "Clear All App Badges"
    public static let description = IntentDescription("Clears all Home Screen notification badges.", categoryName: "Badges")
    public static let openAppWhenRun = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = try await dispatchViaRuntime(.clearAllBadges)
        return .result()
    }
}

public struct OsmiumClearAppBadgeIntent: AppIntent {
    public static let title: LocalizedStringResource = "Clear App Badge"
    public static let description = IntentDescription("Clears the notification badge for a single app.", categoryName: "Badges")
    public static let openAppWhenRun = false

    @Parameter(title: "App")
    public var app: OsmiumBadgeAppEntity

    public init() {}

    public init(app: OsmiumBadgeAppEntity) {
        self.app = app
    }

    public func perform() async throws -> some IntentResult {
        _ = try await dispatchViaRuntime(.clearAppBadge(bundleID: app.id))
        return .result()
    }
}

public struct OsmiumClearBadgesAndRespringIntent: AppIntent {
    public static let title: LocalizedStringResource = "Clear Badges & Respring"
    public static let description = IntentDescription("Clears badges and triggers a SpringBoard refresh.", categoryName: "Badges")
    public static let openAppWhenRun = true

    @Parameter(title: "App")
    public var app: OsmiumBadgeAppEntity?

    public init() {}

    public init(app: OsmiumBadgeAppEntity?) {
        self.app = app
    }

    public func perform() async throws -> some IntentResult {
        _ = try await dispatchViaRuntime(.clearBadgesAndRespring(bundleID: app?.id))
        return .result()
    }
}

public struct OsmiumRefreshSpringBoardIntent: AppIntent {
    public static let title: LocalizedStringResource = "Refresh SpringBoard"
    public static let description = IntentDescription("Requests a Home Screen refresh.", categoryName: "System")
    public static let openAppWhenRun = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = try await dispatchViaRuntime(.refreshSpringBoard)
        return .result()
    }
}

public struct OsmiumConnectivityShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OsmiumClearBadgesAndRespringIntent(),
            phrases: ["Clear badges and respring in \(.applicationName)"],
            shortTitle: "Clear Badges & Respring",
            systemImageName: "bell.slash.circle"
        )
        AppShortcut(
            intent: OsmiumClearAllBadgesIntent(),
            phrases: ["Clear all app badges in \(.applicationName)"],
            shortTitle: "Clear All App Badges",
            systemImageName: "bell.slash"
        )
        AppShortcut(
            intent: OsmiumRefreshSpringBoardIntent(),
            phrases: ["Refresh SpringBoard in \(.applicationName)"],
            shortTitle: "Refresh SpringBoard",
            systemImageName: "arrow.triangle.2.circlepath"
        )
    }
}
#endif
