import Foundation
import XCTest
@testable import Osmium

private actor TestIntentPolicyStore: IntentPolicyStore {
    private var policy: IntentAuthorizationPolicy
    private var mismatchNextRead = false
    private(set) var updateCount = 0

    init(policy: IntentAuthorizationPolicy = .defaultRestricted) {
        self.policy = policy
    }

    func currentPolicy() -> IntentAuthorizationPolicy {
        guard mismatchNextRead else { return policy }
        mismatchNextRead = false
        var mismatched = policy
        mismatched.allowReadFiles.toggle()
        return mismatched
    }

    func updatePolicy(_ policy: IntentAuthorizationPolicy) {
        self.policy = policy
        updateCount += 1
    }

    func mismatchOnNextRead() {
        mismatchNextRead = true
    }
}

final class ShortcutsShareViewModelTests: XCTestCase {
    private var tempRoot: URL!
    private var documentsRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumShortcutsTests-\(UUID().uuidString)", isDirectory: true)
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
    func testDraftDoesNotAuthorizeDispatcherUntilApplyAndReread() async throws {
        let store = TestIntentPolicyStore()
        let dispatcher = IntentDispatcher(policyStore: store, appHomeDirectory: tempRoot.path)
        let model = ShortcutsShareViewModel(
            policyStore: store,
            dispatcher: dispatcher,
            inboxes: [],
            documentsRootURL: documentsRoot
        )
        try Data("sample".utf8).write(to: documentsRoot.appendingPathComponent("sample.txt"))

        await model.load()
        model.draftPolicy.allowReadFiles = true
        await model.runDocumentsReadCheck()
        XCTAssertEqual(model.actionError, IntentDispatchError.readNotAllowed.localizedDescription)
        XCTAssertNil(model.actionMessage)
        let updatesBeforeApply = await store.updateCount
        XCTAssertEqual(updatesBeforeApply, 0)

        await model.apply()
        XCTAssertNil(model.applyError)
        XCTAssertTrue(model.didVerifyLastApply)
        XCTAssertFalse(model.hasModifiedDraft)
        XCTAssertTrue(model.storedPolicy.allowReadFiles)

        await model.runDocumentsReadCheck()
        XCTAssertNil(model.actionError)
        XCTAssertNotNil(model.actionMessage)
        let updatesAfterApply = await store.updateCount
        XCTAssertEqual(updatesAfterApply, 1)

        model.draftPolicy.allowChangeFiles = true
        XCTAssertFalse(model.didVerifyLastApply)
        model.discardDraft()
        XCTAssertEqual(model.draftPolicy, model.storedPolicy)
    }

    @MainActor
    func testPolicyRereadMismatchRetainsDraftAndReportsFailure() async {
        let store = TestIntentPolicyStore()
        let model = ShortcutsShareViewModel(
            policyStore: store,
            dispatcher: IntentDispatcher(policyStore: store, appHomeDirectory: tempRoot.path),
            inboxes: [],
            documentsRootURL: documentsRoot
        )
        await model.load()
        model.draftPolicy.allowReadFiles = true
        await store.mismatchOnNextRead()

        await model.apply()

        XCTAssertNotNil(model.applyError)
        XCTAssertFalse(model.didVerifyLastApply)
        XCTAssertTrue(model.draftPolicy.allowReadFiles)
        XCTAssertFalse(model.storedPolicy.allowReadFiles)
        XCTAssertTrue(model.hasModifiedDraft)
        XCTAssertFalse(model.isApplying)
    }

    @MainActor
    func testDuplicateApplyUpdatesPolicyOnlyOnce() async {
        let store = TestIntentPolicyStore()
        let model = ShortcutsShareViewModel(
            policyStore: store,
            dispatcher: IntentDispatcher(policyStore: store, appHomeDirectory: tempRoot.path),
            inboxes: [],
            documentsRootURL: documentsRoot
        )
        await model.load()
        model.draftPolicy.allowReadFiles = true

        async let first: Void = model.apply()
        async let second: Void = model.apply()
        _ = await (first, second)

        let updateCount = await store.updateCount
        XCTAssertEqual(updateCount, 1)
        XCTAssertTrue(model.didVerifyLastApply)
        XCTAssertFalse(model.isApplying)
    }

    @MainActor
    func testInboxVerifyChecksRealPayloadAndRemoveRereadsEmptyInbox() async throws {
        let inbox = try ImportInbox(
            container: tempRoot.appendingPathComponent("Shared", isDirectory: true),
            namespace: "tests",
            kind: .configMigration
        )
        let entry = try inbox.enqueue(
            Data(#"{"value":1}"#.utf8),
            name: "Config.json",
            now: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let store = TestIntentPolicyStore()
        let model = ShortcutsShareViewModel(
            policyStore: store,
            dispatcher: IntentDispatcher(policyStore: store, appHomeDirectory: tempRoot.path),
            inboxes: [inbox],
            documentsRootURL: documentsRoot
        )

        await model.refreshInbox()
        let listed = try XCTUnwrap(model.entries.first)
        XCTAssertEqual(listed, entry)
        XCTAssertNil(model.inboxError)

        await model.verify(listed)
        XCTAssertNil(model.inboxError)
        XCTAssertNotNil(model.inboxMessage)
        XCTAssertFalse(try inbox.entries().isEmpty)

        await model.remove(listed)
        XCTAssertNil(model.inboxError)
        XCTAssertNotNil(model.inboxMessage)
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertTrue(try inbox.entries().isEmpty)
    }

    @MainActor
    func testInboxDigestMismatchIsFailureAndDoesNotRemoveEntry() async throws {
        let inbox = try ImportInbox(
            container: tempRoot.appendingPathComponent("Shared", isDirectory: true),
            namespace: "tests",
            kind: .configMigration
        )
        let entry = try inbox.enqueue(
            Data(#"{"value":1}"#.utf8),
            name: "Config.json",
            now: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let corrupted = Data(#"{"value":2}"#.utf8)
        let payloadURL = inbox.directory
            .appendingPathComponent(entry.id.uuidString, isDirectory: true)
            .appendingPathComponent(inbox.kind.payloadFilename)
        try corrupted.write(to: payloadURL, options: .atomic)
        let store = TestIntentPolicyStore()
        let model = ShortcutsShareViewModel(
            policyStore: store,
            dispatcher: IntentDispatcher(policyStore: store, appHomeDirectory: tempRoot.path),
            inboxes: [inbox],
            documentsRootURL: documentsRoot
        )
        await model.refreshInbox()

        await model.verify(entry)

        let expected = ImportInboxError.integrityMismatch(
            expected: entry.sha256,
            actual: ImportInbox.sha256Hex(corrupted)
        )
        XCTAssertEqual(model.inboxError, expected.localizedDescription)
        XCTAssertNil(model.inboxMessage)
        XCTAssertFalse(try inbox.entries().isEmpty)
    }

    @MainActor
    func testMissingSharedContainerIsReported() async {
        let store = TestIntentPolicyStore()
        let model = ShortcutsShareViewModel(
            policyStore: store,
            dispatcher: IntentDispatcher(policyStore: store, appHomeDirectory: tempRoot.path),
            inboxes: [],
            documentsRootURL: documentsRoot
        )

        let refreshed = await model.refreshInbox()

        XCTAssertFalse(refreshed)
        XCTAssertEqual(model.inboxError, ImportInboxError.noAccessibleContainer.localizedDescription)
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertFalse(model.isInboxAvailable)
    }

    @MainActor
    func testDeadBackendPolicyTogglesAreClearedOnLoad() async {
        var policy = IntentAuthorizationPolicy.defaultRestricted
        policy.allowBadgeControl = true
        policy.allowSpringBoardRefresh = true
        let store = TestIntentPolicyStore(policy: policy)
        let model = ShortcutsShareViewModel(
            policyStore: store,
            dispatcher: IntentDispatcher(policyStore: store, appHomeDirectory: tempRoot.path),
            inboxes: [],
            documentsRootURL: documentsRoot
        )

        await model.load()

        XCTAssertFalse(model.backendAvailability.badges)
        XCTAssertFalse(model.backendAvailability.springBoardRefresh)
        XCTAssertFalse(model.draftPolicy.allowBadgeControl)
        XCTAssertFalse(model.draftPolicy.allowSpringBoardRefresh)
    }
}
