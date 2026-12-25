import SwiftUI

struct CameraModuleView: View {
    let services: SystemTweakServices?

    var body: some View {
        PreferencePage(services: services, camera: true, formIdentifier: "module.detail.camera")
            .navigationTitle(tweakString("tweaks.camera"))
    }
}

struct SystemTweaksModuleView: View {
    let services: SystemTweakServices?

    var body: some View {
        PreferencePage(services: services, camera: false, formIdentifier: "module.detail.systemTweaks")
            .navigationTitle(tweakString("tweaks.system_tweaks"))
    }
}

struct PreferenceDraft: Equatable {
    var states: [String: Bool] = [:]
    var hasBackup = false
    var restore = false

    func changes(from base: Self) -> [String: Bool] {
        states.filter { base.states[$0.key] != $0.value }
    }
}

private struct PreferencePage: View {
    let model: PreferencePageModel
    let formIdentifier: String
    private var items: [PreferenceTweakDescriptor] { model.items }
    @State private var editor: TweakEditor<PreferenceDraft>
    @State private var search = ""

    init(services: SystemTweakServices?, camera: Bool, formIdentifier: String) {
        model = PreferencePageModel(services: services, camera: camera)
        self.formIdentifier = formIdentifier
        _editor = State(initialValue: TweakEditor(PreferenceDraft(), authorized: services != nil))
    }

    private static let groups = [
        "Dynamic Island": tweakString("tweaks.dynamic_island"), "Lock Screen": tweakString("tweaks.lock_screen"), "Power": tweakString("tweaks.power"),
        "Date & Time": tweakString("tweaks.date_time"), "Status Bar": tweakString("tweaks.status_bar"), "Notifications": tweakString("tweaks.notifications"),
        "Home Screen": tweakString("tweaks.home_screen"), "Display": tweakString("tweaks.display"), "Clipboard": tweakString("tweaks.clipboard"),
        "Accessibility": tweakString("tweaks.accessibility"), "Camera": tweakString("tweaks.viewfinder_and_capture"), "Camera Features": tweakString("tweaks.camera_features"),
        "Developer": tweakString("tweaks.developer")
    ]

    private var filtered: [PreferenceTweakDescriptor] {
        items.filter { item in
            search.isEmpty || [tweakTitles[item.key], Self.groups[item.group], item.title, item.key, item.domain.rawValue]
                .compactMap { $0 }.joined(separator: " ").localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        @Bindable var editor = editor
        TweakForm(editor: editor, formIdentifier: formIdentifier, read: model.load, commit: model.commit) {
            if editor.draft.hasBackup {
                Section(tweakString("tweaks.restore")) {
                    Toggle(tweakString("tweaks.restore_original_camera_settings"), isOn: $editor.draft.restore)
                        .disabled(!editor.draft.changes(from: editor.baseline).isEmpty)
                        .accessibilityIdentifier("camera.restore")
                }
            }
            if filtered.isEmpty {
                Text(search.isEmpty ? tweakString("tweaks.no_options_available_on_this_device") : tweakString("tweaks.no_matching_settings"))
            }
            ForEach(Set(filtered.map(\.group)).sorted(), id: \.self) { group in
                Section(Self.groups[group] ?? group) {
                    ForEach(filtered.filter { $0.group == group }) { item in
                        Toggle(isOn: Binding(
                            get: { editor.draft.states[item.key] ?? false },
                            set: { editor.draft.states[item.key] = $0 }
                        )) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(tweakTitles[item.key] ?? item.title)
                                Text(currentLabel(item))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(editor.draft.restore)
                        .accessibilityIdentifier("tweak.\(item.key)")
                    }
                }
            }
        }
        .searchable(text: $search, prompt: Text(tweakString("tweaks.search_settings_keys_or_domains")))
    }

    private func currentLabel(_ item: PreferenceTweakDescriptor) -> String {
        let state = editor.baseline.states[item.key] == true ? tweakString("tweaks.currently_on") : tweakString("tweaks.currently_off")
        return state + (item.internalOnly ? tweakString("tweaks.internal_option") : "") + " · " + item.domain.rawValue
    }

}

struct PreferencePageModel {
    let services: SystemTweakServices?
    let camera: Bool
    let items: [PreferenceTweakDescriptor]

    init(services: SystemTweakServices?, camera: Bool) {
        self.services = services
        self.camera = camera
        items = camera ? services?.camera.availableTweaks() ?? []
            : PreferenceCatalog.availableTweaks().filter { $0.domain != .camera }
    }

    func load() async throws -> PreferenceDraft {
        guard let services else { throw TweakFailure.unauthorized }
        if camera {
            let snapshot = try await services.camera.load()
            return PreferenceDraft(states: snapshot.states, hasBackup: snapshot.hasBackup)
        }
        let repository: any PreferenceRepositoryProtocol = services.preferences
        var result = PreferenceDraft()
        // A tweak with companion domains is only "on" when the primary
        // AND every companion domain agree. Reading the primary alone
        // hides divergence (e.g. Global set, SpringBoard missing) and
        // makes Apply a no-op that can never repair it.
        var dictionaries: [PreferenceDomain: [String: PlistTypedValue]] = [:]
        for item in items {
            var isOn = true
            for domain in item.targetDomains(in: .current) {
                if dictionaries[domain] == nil {
                    dictionaries[domain] = try await repository.readDictionary(for: domain)
                }
                let values = dictionaries[domain] ?? [:]
                let matches = item.onValue == nil
                    ? item.matches(in: values)
                    : values[item.key] == item.effectiveOnValue
                isOn = isOn && matches
            }
            result.states[item.key] = isOn
        }
        return result
    }

    func commit(_ base: PreferenceDraft, _ draft: PreferenceDraft) async throws -> (PreferenceDraft, String) {
        guard let services else { throw TweakFailure.unauthorized }
        let changes = draft.changes(from: base)
        let results: [PreferenceDomainWriteResult]
        if draft.restore {
            results = [try await services.camera.restoreOriginal()]
        } else if camera {
            let patch = CameraPatch(states: changes)
            results = [try await services.camera.apply(patch, baseline: base.states)]
        } else {
            let repository: any PreferenceRepositoryProtocol = services.preferences
            let domains = Set(PreferenceDomain.allCases).subtracting([.camera])
            results = try await repository.applyTweaks(changes, domains: domains, environment: .current)
        }
        try await services.verify(results)
        let live = try await load()
        guard changes.allSatisfy({ live.states[$0.key] == $0.value }),
              !draft.restore || !live.hasBackup else { throw TweakFailure.mismatch }
        var message = verifiedMessage(results.map(\.activation.requirement))
        // SB* companion springboard domain is dropped on iOS 27
        // sandbox installs: disclose Global-only, same as Glass.
        let sbDropped = !camera && changes.contains { change in
            items.contains {
                $0.key == change.key && $0.companionDomains.contains(.springboard)
            }
        } && !results.contains(where: { $0.domain == .springboard })
        if sbDropped {
            message += "\n" + tweakString("tweaks.glass.sb_global_only")
        }
        return (live, message)
    }
}
