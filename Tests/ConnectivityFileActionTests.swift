import Foundation
import XCTest
@testable import Osmium

final class ConnectivityFileActionTests: XCTestCase {
    private var tempRoot: URL!
    private var documentsRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumFileActionTests-\(UUID().uuidString)", isDirectory: true)
        documentsRoot = tempRoot.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documentsRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        documentsRoot = nil
        try super.tearDownWithError()
    }

    @MainActor
    func testCopyRenameAndDeleteUseDispatcherAndIndependentReread() async throws {
        let source = documentsRoot.appendingPathComponent("source.txt")
        let destination = documentsRoot.appendingPathComponent("Destination", isDirectory: true)
        try Data("payload".utf8).write(to: source)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let model = makeModel(policy: IntentAuthorizationPolicy(
            allowReadFiles: true,
            allowChangeFiles: true,
            allowDeleting: true
        ))

        model.selectedFileAction = .copy
        model.actionPrimaryPath = source.path
        model.actionSecondaryPath = destination.path
        await model.runSelectedFileAction()
        let copied = destination.appendingPathComponent("source.txt")
        XCTAssertNil(model.actionError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))

        model.selectedFileAction = .rename
        model.actionPrimaryPath = copied.path
        model.actionName = "renamed.txt"
        await model.runSelectedFileAction()
        let renamed = destination.appendingPathComponent("renamed.txt")
        XCTAssertNil(model.actionError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copied.path))

        model.selectedFileAction = .delete
        model.actionPrimaryPath = renamed.path
        await model.runSelectedFileAction()
        XCTAssertNil(model.actionError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
    }

    @MainActor
    func testNewFolderSaveMoveAndGetReturnRealResults() async throws {
        let source = documentsRoot.appendingPathComponent("source.txt")
        try Data("payload".utf8).write(to: source)
        let model = makeModel(policy: IntentAuthorizationPolicy(
            allowReadFiles: true,
            allowChangeFiles: true,
            allowDeleting: true
        ))

        model.selectedFileAction = .newFolder
        model.actionPrimaryPath = documentsRoot.path
        model.actionName = "Nested"
        await model.runSelectedFileAction()
        let nested = documentsRoot.appendingPathComponent("Nested", isDirectory: true)
        XCTAssertNil(model.actionError)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: nested.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)

        model.selectedFileAction = .save
        model.actionPrimaryPath = source.path
        model.actionSecondaryPath = nested.path
        model.actionName = "Saved.txt"
        model.replaceExisting = false
        await model.runSelectedFileAction()
        let saved = nested.appendingPathComponent("Saved.txt")
        XCTAssertNil(model.actionError)
        XCTAssertEqual(try Data(contentsOf: saved), Data("payload".utf8))

        model.selectedFileAction = .move
        model.actionPrimaryPath = saved.path
        model.actionSecondaryPath = documentsRoot.path
        await model.runSelectedFileAction()
        let moved = documentsRoot.appendingPathComponent("Saved.txt")
        XCTAssertNil(model.actionError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))

        model.selectedFileAction = .get
        model.actionPrimaryPath = moved.path
        await model.runSelectedFileAction()
        XCTAssertNil(model.actionError)
        XCTAssertNotNil(model.actionMessage)
    }

    @MainActor
    func testDeletePermissionRefusalKeepsTarget() async throws {
        let source = documentsRoot.appendingPathComponent("source.txt")
        try Data("payload".utf8).write(to: source)
        let model = makeModel(policy: IntentAuthorizationPolicy(
            allowReadFiles: true,
            allowChangeFiles: true,
            allowDeleting: false
        ))
        model.selectedFileAction = .delete
        model.actionPrimaryPath = source.path

        await model.runSelectedFileAction()

        XCTAssertEqual(model.actionError, IntentDispatchError.deleteNotAllowed.localizedDescription)
        XCTAssertNil(model.actionMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    @MainActor
    func testAttachmentImportSealsAndDeduplicatesRealFile() async throws {
        let source = documentsRoot.appendingPathComponent("Config.json")
        try Data(#"{"value":1}"#.utf8).write(to: source)
        let inbox = try ImportInbox(
            container: tempRoot.appendingPathComponent("Shared", isDirectory: true),
            namespace: "tests",
            kind: .configMigration
        )
        let model = makeModel(inboxes: [inbox])

        await model.importAttachment(from: source)
        XCTAssertNil(model.inboxError)
        XCTAssertNotNil(model.inboxMessage)
        XCTAssertEqual(model.entries.count, 1)

        await model.importAttachment(from: source)
        XCTAssertNil(model.inboxError)
        XCTAssertNotNil(model.inboxMessage)
        XCTAssertEqual(model.entries.count, 1)
        XCTAssertEqual(try inbox.entries().count, 1)
    }

    func testForbiddenContainerCheckResolvesSymlinks() throws {
        // A symlink outside the home container pointing into it (outside
        // Documents) is forbidden, including for a not-yet-existing
        // destination under the symlinked parent.
        let home = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let library = home.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let link = tempRoot.appendingPathComponent("escape", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: library)

        XCTAssertTrue(IntentPathValidator.isForbiddenPrivateContainerPath(
            link.appendingPathComponent("secret.txt").path,
            appHomeDirectory: home.path
        ))
        XCTAssertTrue(IntentPathValidator.isForbiddenPrivateContainerPath(
            link.appendingPathComponent("new-folder/file.txt").path,
            appHomeDirectory: home.path
        ))
        let documents = home.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let docsLink = tempRoot.appendingPathComponent("docs-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: docsLink, withDestinationURL: documents)
        XCTAssertFalse(IntentPathValidator.isForbiddenPrivateContainerPath(
            docsLink.appendingPathComponent("file.txt").path,
            appHomeDirectory: home.path
        ))
    }

    @MainActor
    private func makeModel(
        policy: IntentAuthorizationPolicy = .defaultRestricted,
        inboxes: [ImportInbox] = []
    ) -> ShortcutsShareViewModel {
        let store = InMemoryIntentPolicyStore(policy: policy)
        let fileBackend = LocalIntentFileBackend(
            temporaryDirectory: tempRoot.appendingPathComponent("Exports", isDirectory: true)
        )
        return ShortcutsShareViewModel(
            policyStore: store,
            dispatcher: IntentDispatcher(
                policyStore: store,
                fileBackend: fileBackend,
                appHomeDirectory: tempRoot.path
            ),
            inboxes: inboxes,
            documentsRootURL: documentsRoot
        )
    }
}
