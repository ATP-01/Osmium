import SwiftUI

struct GlassPage: View {
    let services: SystemTweakServices
    @State private var editor = TweakEditor(GlassPolicyState(), authorized: true)

    var body: some View {
        @Bindable var editor = editor
        TweakForm(editor: editor, read: { try await services.glass.load() }, commit: commit) {
            Section(tweakString("tweaks.opacity")) {
                Toggle(tweakString("tweaks.custom_highlight_opacity"), isOn: $editor.draft.customSpecularOpacity)
                if editor.draft.customSpecularOpacity {
                    opacity($editor.draft.specularOpacity, step: GlassPolicyCatalog.specularOpacityStep)
                }
                Toggle(tweakString("tweaks.custom_border_opacity"), isOn: $editor.draft.customBorderOpacity)
                if editor.draft.customBorderOpacity {
                    opacity($editor.draft.borderOpacity, step: GlassPolicyCatalog.borderOpacityStep)
                }
            }
            switches(tweakString("tweaks.highlights_and_shadows"), GlassPolicyCatalog.specularSwitches)
            switches(tweakString("tweaks.home_screen_and_lock_screen"), GlassPolicyCatalog.surfaceSwitches)
            switches(tweakString("tweaks.app_compatibility"), GlassPolicyCatalog.appSwitches)
        }
        .onChange(of: editor.draft.customSpecularOpacity) { _, enabled in
            if !enabled { editor.draft.specularOpacity = editor.baseline.specularOpacity }
        }
        .onChange(of: editor.draft.customBorderOpacity) { _, enabled in
            if !enabled { editor.draft.borderOpacity = editor.baseline.borderOpacity }
        }
        .navigationTitle(tweakString("tweaks.liquid_glass"))
    }

    private func opacity(_ value: Binding<Double>, step: Double) -> some View {
        VStack {
            Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
            Slider(value: value, in: 0...1, step: step)
        }
    }

    private func switches(_ title: String, _ items: [GlassSwitchDescriptor]) -> some View {
        Section(title) {
            ForEach(items) { item in
                // Warning belongs to this toggle's row, not a
                // parallel section row (Yuhao 0.3.10).
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(tweakTitles[item.key] ?? item.title, isOn: Binding(
                        get: { editor.draft.toggles[item.key] ?? false },
                        set: { editor.draft.toggles[item.key] = $0 }
                    ))
                        .accessibilityIdentifier("glass.\(item.key)")
                    if item.warning != nil {
                        Text(tweakString("tweaks.glass.layout_warning"))
                            .font(.caption)
                            .foregroundStyle(StatusTone.warning.foregroundColor)
                    }
                }
            }
        }
    }

    private func commit(_ base: GlassPolicyState, _ draft: GlassPolicyState) async throws -> (GlassPolicyState, String) {
        let results = try await services.glass.apply(draft, baseline: base)
        try await services.verify(results)
        let live = try await services.glass.load()
        let remaining = try services.glass.previewMutations(for: draft, baseline: live)
        guard remaining.global.isEmpty && remaining.springboard.isEmpty else { throw TweakFailure.mismatch }
        var message = verifiedMessage(results.map(\.activation.requirement))
        // SB* springboard-domain write is best-effort and skipped on
        // iOS 27 sandbox installs: disclose, never claim full verify.
        let sbChanged = GlassPolicyCatalog.allSwitches.contains {
            $0.key.hasPrefix("SB") && (base.toggles[$0.key] ?? false) != (draft.toggles[$0.key] ?? false)
        }
        if sbChanged, !results.contains(where: { $0.domain == .springboard }) {
            message += "\n" + tweakString("tweaks.glass.sb_global_only")
        }
        return (live, message)
    }
}

private struct BadgeDraft: Equatable {
    enum Action { case edit, clear, restore }
    var action = Action.edit
    var apps: [AppBadgeItem] = []
    var backup: BadgeBackupSnapshot?

    var values: [String: String] {
        Dictionary(uniqueKeysWithValues: apps.map { ($0.bundleID, $0.badge) })
    }
}

struct BadgePage: View {
    let repository: any BadgeRepositoryProtocol
    @State private var editor = TweakEditor(BadgeDraft(), authorized: true)
    @State private var query = ""

    var body: some View {
        @Bindable var editor = editor
        TweakForm(editor: editor, read: load, commit: commit) {
            Section(tweakString("tweaks.action")) {
                Picker(tweakString("tweaks.badges"), selection: $editor.draft.action) {
                    Text(tweakString("tweaks.edit_individually")).tag(BadgeDraft.Action.edit)
                    Text(tweakString("tweaks.clear_all")).tag(BadgeDraft.Action.clear)
                    if editor.draft.backup != nil {
                        Text(tweakString("tweaks.restore_backup")).tag(BadgeDraft.Action.restore)
                    }
                }
                .disabled(editor.draft.apps != editor.baseline.apps)
                if let backup = editor.draft.backup {
                    LabeledContent(tweakString("tweaks.backup_date"), value: backup.createdAt.formatted())
                }
            }
            Section(tweakString("tweaks.apps")) {
                ForEach($editor.draft.apps) { $app in
                    if query.isEmpty || app.bundleID.localizedCaseInsensitiveContains(query)
                        || app.displayName.localizedCaseInsensitiveContains(query) {
                        VStack(alignment: .leading) {
                            Text(app.displayName)
                            Text(app.bundleID).font(.caption).foregroundStyle(.secondary)
                            TextField(tweakString("tweaks.leave_blank_or_enter_0_to_clear"), text: $app.badge)
                                .disabled(editor.draft.action != .edit)
                                .accessibilityIdentifier("badge.\(app.bundleID)")
                        }
                    }
                }
            }
        }
        .navigationTitle(tweakString("tweaks.app_badges"))
        .searchable(text: $query, prompt: Text(tweakString("tweaks.app_name_or_identifier")))
    }

    private func load() async throws -> BadgeDraft {
        let items = try await repository.loadBadges(displayNameMap: [:])
        return BadgeDraft(apps: items, backup: try await repository.loadBackupSnapshot())
    }

    private func commit(_ base: BadgeDraft, _ draft: BadgeDraft) async throws -> (BadgeDraft, String) {
        var results: [BadgeWriteResult] = []
        var expected: [String: String] = [:]
        switch draft.action {
        case .edit:
            let previous = base.values
            var applied: [String] = []
            for app in draft.apps where previous[app.bundleID] != app.badge {
                let value = app.badge.trimmingCharacters(in: .whitespacesAndNewlines)
                expected[app.bundleID] = value == "0" ? "" : value
                do {
                    results.append(try await repository.setBadge(value, for: app.bundleID))
                    applied.append(app.bundleID)
                } catch {
                    if applied.isEmpty { throw error }
                    throw SystemTweaksError.writeVerificationFailed(
                        "Partially applied (\(applied.count) app(s): \(applied.joined(separator: ", "))). Failed at \(app.bundleID): \(error.localizedDescription)")
                }
            }
        case .clear:
            results.append(try await repository.clearAllBadges())
        case .restore:
            guard let backup = base.backup, try await repository.loadBackupSnapshot() == backup else {
                throw TweakFailure.stale
            }
            expected = backup.badges
            results.append(try await repository.restoreBackup())
        }
        let live = try await load()
        let values = live.values
        guard !results.isEmpty,
              expected.allSatisfy({ (values[$0.key] ?? "") == $0.value }),
              draft.action == .edit || values.filter({ !$0.value.isEmpty }) == expected
        else { throw TweakFailure.mismatch }
        return (live, verifiedMessage(results.map(\.activation)))
    }
}
