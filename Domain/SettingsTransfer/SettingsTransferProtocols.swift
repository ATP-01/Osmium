// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public protocol ThemeRepositoryProtocol: Sendable {
    func listThemes() async throws -> [ThemePackage]
    func activeThemeID() async throws -> String
    func activeTheme() async throws -> ThemePackage?
    func setActiveTheme(id: String) async throws
    func parseAndValidate(data: Data) throws -> ThemePackage
    func installTheme(data: Data, activate: Bool) async throws -> ThemeInstallReceipt
    func installTheme(from url: URL, activate: Bool) async throws -> ThemeInstallReceipt
    func exportTheme(id: String, overrideName: String?) async throws -> Data
    func exportThemePackage(_ theme: ThemePackage, overrideName: String?) throws -> Data
    func deleteTheme(id: String) async throws -> ThemeRestoreReceipt
    func restorePreviousInstallation(receipt: ThemeInstallReceipt) async throws -> ThemeRestoreReceipt
    func restoreDefaultTheme() async throws -> ThemeRestoreReceipt
    func verifyInstalledTheme(id: String) async throws -> ThemeResourceDigest
}

public protocol ConfigMigrationProtocol: Sendable {
    func inspectStore() async throws -> ConfigStoreInspection
    func previewImport(
        data: Data,
        sourceHint: UpstreamToolSource?,
        options: ConfigImportOptions
    ) async throws -> ConfigImportPreview
    func migrate(
        data: Data,
        sourceHint: UpstreamToolSource?,
        migrationID: String?,
        options: ConfigImportOptions
    ) async throws -> ConfigMigrationReceipt
    func resumeInterruptedMigrationIfNeeded() async throws -> ConfigMigrationReceipt?
    func exportConfig(
        format: ConfigExportFormat,
        options: ConfigExportOptions
    ) async throws -> ConfigExportPackage
    func currentSnapshot() async throws -> OsmiumConfigState
}
