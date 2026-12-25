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

    public init() {}

    public var hasPage: Bool { registeredPageKey != nil }

    public func register(
        pageKey: String,
        apply: @escaping @MainActor () async -> Void,
        discard: @escaping @MainActor () async -> Void
    ) {
        applyAction = apply
        discardAction = discard
        registeredPageKey = pageKey
    }

    /// Only the page that currently owns the handle may clear it, so a page that disappears
    /// after a mode switch cannot drop the new page's registration.
    public func unregister(pageKey: String) {
        guard registeredPageKey == pageKey else { return }
        applyAction = nil
        discardAction = nil
        registeredPageKey = nil
        isDirty = false
        isApplying = false
        canApply = false
    }

    public func unregisterAll() {
        applyAction = nil
        discardAction = nil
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
        guard isDirty, canApply, !isApplying, let applyAction else { return }
        await applyAction()
    }

    public func performDiscard() async {
        guard isDirty, !isApplying, let discardAction else { return }
        await discardAction()
    }
}
