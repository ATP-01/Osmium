import Foundation
import Observation

/// Bridge between a mode page and the viewer chrome that owns the Apply action and the
/// dirty-close guard. Pages register their real draft state; nothing here performs a
/// write on its own.
@MainActor
@Observable
public final class EditorPageHandle {
    public private(set) var isDirty = false
    public private(set) var isApplying = false
    public private(set) var canApply = false
    public private(set) var registeredPageKey: String?

    private var applyAction: (@MainActor () async -> Void)?
    private var discardAction: (@MainActor () async -> Void)?
    /// Live draft state from the owning page. Apply/discard refresh
    /// from this synchronously: the page's onChange sync may not
    /// have run yet when the close guard reads isDirty (stage 15).
    private var stateProvider: (@MainActor () -> (isDirty: Bool, isApplying: Bool, canApply: Bool))?

    public init() {}

    public var hasPage: Bool { registeredPageKey != nil }

    public func register(
        pageKey: String,
        apply: @escaping @MainActor () async -> Void,
        discard: @escaping @MainActor () async -> Void,
        state: (@MainActor () -> (isDirty: Bool, isApplying: Bool, canApply: Bool))? = nil
    ) {
        applyAction = apply
        discardAction = discard
        stateProvider = state
        registeredPageKey = pageKey
    }

    /// Only the page that currently owns the handle may clear it, so a page that disappears
    /// after a mode switch cannot drop the new page's registration.
    public func unregister(pageKey: String) {
        guard registeredPageKey == pageKey else { return }
        applyAction = nil
        discardAction = nil
        stateProvider = nil
        registeredPageKey = nil
        // isDirty/isApplying deliberately survive: a tab switch
        // disappears the page while the draft lives in the cached
        // model, and clearing them here dropped the dirty veto so
        // another tab could replace the stack and destroy the
        // draft (stage 15). Reappear syncHandle overwrites with
        // controller truth; unregisterAll (close/mode switch after
        // discard) still resets.
        canApply = false
    }

    public func unregisterAll() {
        applyAction = nil
        discardAction = nil
        stateProvider = nil
        registeredPageKey = nil
        isDirty = false
        isApplying = false
        canApply = false
    }

    public func update(isDirty: Bool, isApplying: Bool, canApply: Bool) {
        self.isDirty = isDirty
        self.isApplying = isApplying
        self.canApply = canApply
    }

    /// Runs the page's real commit. Duplicate submissions are refused while one is running.
    public func performApply() async {
        refreshFromProvider()
        guard isDirty, canApply, !isApplying, let applyAction else { return }
        await applyAction()
        refreshFromProvider()
    }

    public func performDiscard() async {
        refreshFromProvider()
        guard isDirty, !isApplying, let discardAction else { return }
        await discardAction()
        refreshFromProvider()
    }

    private func refreshFromProvider() {
        guard let stateProvider else { return }
        let state = stateProvider()
        update(isDirty: state.isDirty, isApplying: state.isApplying, canApply: state.canApply)
    }
}
