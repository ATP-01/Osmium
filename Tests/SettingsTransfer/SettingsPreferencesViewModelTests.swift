import Foundation
import XCTest
@testable import Osmium

/// Real in-memory preference store with a deterministic write fault and a submission gate so
/// draft-only / Apply / duplicate-Apply / retry / discard are verifiable.
private actor TestPreferenceStore: SettingsPreferenceStoreProtocol {
    private var values: [String: Any] = [:]
    private var ignoreNextWrite = false
    private var writeCount = 0

    private var shouldPauseFirstWrite = false
    private var enteredCallback: (@Sendable () -> Void)?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var releasedEarly = false

    init(appearance: String? = nil) {
        if let appearance { values[SettingsPreferenceKeys.appearance] = appearance }
    }

    func dropNextWrite() { ignoreNextWrite = true }

    func writes() -> Int { writeCount }

    func pauseFirstWrite(onEntered: @escaping @Sendable () -> Void) {
        shouldPauseFirstWrite = true
        enteredCallback = onEntered
    }

    func pauseNextRead(onEntered: @escaping @Sendable () -> Void) {
        shouldPauseFirstWrite = true
        enteredCallback = onEntered
    }

    func releasePausedWrite() {
        if let continuation = releaseContinuation {
            releaseContinuation = nil
            continuation.resume()
        } else {
            releasedEarly = true
        }
    }

    func string(forKey key: String) async -> String? {
        await gateIfNeeded()
        return values[key] as? String
    }

    func bool(forKey key: String) async -> Bool? {
        await gateIfNeeded()
        return values[key] as? Bool
    }

    func set(_ value: String, forKey key: String) async {
        await gateIfNeeded()
        writeCount += 1
        if ignoreNextWrite {
            ignoreNextWrite = false
            return
        }
        values[key] = value
    }

    func set(_ value: Bool, forKey key: String) async {
        await gateIfNeeded()
        writeCount += 1
        if ignoreNextWrite {
            ignoreNextWrite = false
            return
        }
        values[key] = value
    }

    private func gateIfNeeded() async {
        guard shouldPauseFirstWrite else { return }
        shouldPauseFirstWrite = false
        let callback = enteredCallback
        enteredCallback = nil
        callback?()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if releasedEarly {
                releasedEarly = false
                continuation.resume()
            } else {
                releaseContinuation = continuation
            }
        }
    }
}

@MainActor
final class SettingsPreferencesViewModelTests: XCTestCase {
    private func makeStore() -> TestPreferenceStore {
        TestPreferenceStore(appearance: AppAppearance.system.rawValue)
    }

    func testEditsStayDraftOnlyUntilApply() async {
        let store = makeStore()
        let model = SettingsPreferencesViewModel(store: store)
        await model.reload()

        XCTAssertFalse(model.hasModifiedDraft)
        XCTAssertFalse(model.canApply)
        XCTAssertEqual(model.stored.appearance, .system)

        model.draft.appearance = .dark

        // Nothing is written while editing.
        XCTAssertTrue(model.hasModifiedDraft)
        XCTAssertTrue(model.canApply)
        let writesBeforeApply = await store.writes()
        XCTAssertEqual(writesBeforeApply, 0)
        let appearanceBeforeApply = await store.string(forKey: SettingsPreferenceKeys.appearance)
        XCTAssertEqual(appearanceBeforeApply, AppAppearance.system.rawValue)

        await model.apply()

        XCTAssertTrue(model.didVerifyLastApply)
        XCTAssertNil(model.applyError)
        XCTAssertFalse(model.hasModifiedDraft)
        let appearance = await store.string(forKey: SettingsPreferenceKeys.appearance)
        XCTAssertEqual(appearance, AppAppearance.dark.rawValue)
    }

    func testDiscardRevertsDraftWithoutWriting() async {
        let store = makeStore()
        let model = SettingsPreferencesViewModel(store: store)
        await model.reload()

        model.draft.appearance = .dark
        XCTAssertTrue(model.hasModifiedDraft)

        model.discardDraft()
        XCTAssertFalse(model.hasModifiedDraft)
        XCTAssertFalse(model.canApply)
        XCTAssertEqual(model.draft.appearance, .system)

        await model.apply()
        let writes = await store.writes()
        XCTAssertEqual(writes, 0)
        let appearance = await store.string(forKey: SettingsPreferenceKeys.appearance)
        XCTAssertEqual(appearance, AppAppearance.system.rawValue)
    }

    func testDuplicateApplyIsIgnoredWhileApplying() async {
        let store = makeStore()
        let model = SettingsPreferencesViewModel(store: store)
        await model.reload()
        model.draft.appearance = .dark

        let started = AsyncStream<Void>.makeStream()
        await store.pauseFirstWrite {
            started.continuation.finish()
        }

        let submission = Task { await model.apply() }
        for await _ in started.stream {}
        XCTAssertFalse(model.canApply, "A second submission must be disabled while applying")

        // The second call returns immediately instead of writing again.
        await model.apply()
        await store.releasePausedWrite()
        await submission.value

        XCTAssertTrue(model.didVerifyLastApply)
        let writes = await store.writes()
        XCTAssertEqual(writes, 1, "Exactly one Apply may write the preference value")
        let appearance = await store.string(forKey: SettingsPreferenceKeys.appearance)
        XCTAssertEqual(appearance, AppAppearance.dark.rawValue)
    }

    func testVerifiedFailureKeepsModificationForRetryOrDiscard() async {
        let store = makeStore()
        let model = SettingsPreferencesViewModel(store: store)
        await model.reload()
        model.draft.appearance = .dark
        await store.dropNextWrite()

        await model.apply()

        XCTAssertNotNil(model.applyError)
        XCTAssertFalse(model.didVerifyLastApply)
        XCTAssertTrue(model.hasModifiedDraft, "A failed apply must keep the user's modification")
        XCTAssertTrue(model.canApply, "Retry must remain possible")
        XCTAssertEqual(model.draft.appearance, .dark)

        // Retry succeeds and only then reports success.
        await model.apply()
        XCTAssertNil(model.applyError)
        XCTAssertTrue(model.didVerifyLastApply)
        XCTAssertFalse(model.hasModifiedDraft)
        let appearance = await store.string(forKey: SettingsPreferenceKeys.appearance)
        XCTAssertEqual(appearance, AppAppearance.dark.rawValue)

        // A later failure can be discarded without writing.
        model.draft.appearance = .light
        await store.dropNextWrite()
        await model.apply()
        XCTAssertNotNil(model.applyError)
        XCTAssertTrue(model.hasModifiedDraft)

        model.discardDraft()
        XCTAssertFalse(model.hasModifiedDraft)
        XCTAssertEqual(model.draft.appearance, .dark)
        let afterDiscard = await store.string(forKey: SettingsPreferenceKeys.appearance)
        XCTAssertEqual(afterDiscard, AppAppearance.dark.rawValue)
    }

    func testReloadRereadsStoredValues() async {
        let store = makeStore()
        let model = SettingsPreferencesViewModel(store: store)
        await model.reload()

        // Values changed outside this page must be picked up by an explicit reread.
        await store.set(AppAppearance.light.rawValue, forKey: SettingsPreferenceKeys.appearance)
        await model.reload()

        XCTAssertEqual(model.stored.appearance, .light)
        XCTAssertEqual(model.draft.appearance, .light)
        XCTAssertFalse(model.hasModifiedDraft)
    }

    func testReloadPreservesEditMadeWhileReadIsInFlight() async {
        let store = makeStore()
        let model = SettingsPreferencesViewModel(store: store)
        await model.reload()
        await store.set(AppAppearance.light.rawValue, forKey: SettingsPreferenceKeys.appearance)

        let started = AsyncStream<Void>.makeStream()
        await store.pauseNextRead {
            started.continuation.finish()
        }
        let reload = Task { await model.reload() }
        for await _ in started.stream {}

        model.draft.appearance = .dark
        await store.releasePausedWrite()
        await reload.value

        XCTAssertEqual(model.stored.appearance, .light)
        XCTAssertEqual(model.draft.appearance, .dark)
        XCTAssertTrue(model.hasModifiedDraft)
    }
}
