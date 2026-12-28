import SwiftUI
import UniformTypeIdentifiers

private struct GestaltDraft: Equatable {
    var snapshot: GestaltDocumentSnapshot?
    var backups: [GestaltBackupRecord] = []
    var patch = CapabilityPatch()
    var manualBackup = false
    var restoreID: UUID?
    var keys: Set<String> = []

    var activation: ActivationRequirement {
        GestaltActivation.pending(for: patch, restoring: restoreID != nil || !keys.isEmpty)
    }
}

enum GestaltActivation {
    // The repository returns a verified snapshot without an activation report.
    // Use a full restart for changes outside the capability catalog.
    static func pending(
        for patch: CapabilityPatch, restoring: Bool = false,
        changedKeys: Set<String>? = nil, cacheChanged: Bool = false
    ) -> ActivationRequirement {
        var requirements: Set<ActivationRequirement> = []
        var uncatalogued = restoring || cacheChanged || patch.region != nil ||
            patch.cacheOptionChoice != .keep || patch.wapiChoice != .keep ||
            patch.modelName != nil || (patch.modelNumberPresetID.map { $0 != "keep" } ?? false) ||
            !patch.rawFieldOperations.isEmpty
        var remaining = changedKeys ?? []
        if patch.dynamicIslandSubtype != .keep {
            if let item = CapabilityDescriptor.descriptor(id: "dynamicIsland") {
                requirements.insert(item.activation)
                remaining.remove(GestaltKeys.artwork)
            } else {
                uncatalogued = true
            }
        }
        for item in CapabilityDescriptor.all {
            let selected = (patch.capabilityChoices[item.id] ?? .keep) != .keep
            let changed = changedKeys.map { !$0.isDisjoint(with: item.keys) } ?? selected
            if changed { requirements.insert(item.activation) }
            remaining.subtract(item.keys)
        }
        if requirements.contains(.rebootRequired(forbidsRespring: true)) {
            return .rebootRequired(forbidsRespring: true)
        }
        if uncatalogued || !remaining.isEmpty || requirements.contains(.rebootRequired(forbidsRespring: false)) {
            return .rebootRequired(forbidsRespring: false)
        }
        requirements.remove(.immediate)
        if requirements.count > 1 { return .rebootRequired(forbidsRespring: false) }
        return requirements.first ?? .immediate
    }
}

struct MobileGestaltModuleView: View {
    let services: SystemTweakServices?
    /// Resolved once per view, not per capability row.
    private let environment = DeviceEnvironment.current
    @State private var editor: TweakEditor<GestaltDraft>
    @State private var query = ""
    @State private var importing = false
    @State private var local: PlistInspection?
    @State private var failureAlertPending = false
    /// Compatibility reason behind a small red exclamation
    /// mark (Yuhao 0.3.9): unsupported/unknown options stay
    /// fully operable, no orange paragraph in the list.
    @State private var compatibilityAlert: CompatibilityAlert?

    private struct CompatibilityAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    init(services: SystemTweakServices?) {
        self.services = services
        _editor = State(initialValue: TweakEditor(GestaltDraft(), authorized: services != nil))
    }

    var body: some View {
        TweakForm(editor: editor, formIdentifier: "module.detail.mobileGestalt", read: load, commit: commit,
                  onFailureAlertPendingChange: { failureAlertPending = $0 }) {
            if let snapshot = editor.draft.snapshot, let doc = try? GestaltDocument(data: snapshot.data) {
                Section(tweakString("tweaks.device_configuration")) {
                    NavigationLink(tweakString("tweaks.inspect_device_plist")) {
                        InspectionPage(info: PlistInspection(name: snapshot.name, document: doc))
                    }
                    .accessibilityIdentifier("gestalt.device")
                    LabeledContent(tweakString("tweaks.sales_region"), value: field(GestaltKeys.regionInfo, doc))
                    LabeledContent(tweakString("tweaks.region_code"), value: field(GestaltKeys.regionCode, doc))
                }
                history(snapshot, doc)
                if !editor.draft.manualBackup && editor.draft.restoreID == nil && editor.draft.keys.isEmpty {
                    options(doc)
                    capabilities(doc)
                }
                if editor.dirty && !editor.draft.manualBackup {
                    Section(tweakString("tweaks.required_to_apply_changes")) { Text(editor.draft.activation.pendingText) }
                }
            }
        }
        .navigationTitle("MobileGestalt")
        .searchable(text: $query, prompt: Text(tweakString("tweaks.search_capabilities_or_keys")))
        .toolbar {
            // Top bar, not bottomBar: inside the tab view the
            // bottom toolbar is covered by the tab bar / feedback
            // inset and the button never became hittable (CI
            // run3 UI failure). Icon-only to sit beside the
            // form's refresh/apply actions; the label stays as
            // the accessibility label.
            ToolbarItem(placement: .topBarTrailing) {
                Button { importing = true } label: {
                    Image(systemName: "doc.badge.magnifyingglass")
                }
                .accessibilityLabel(tweakString("tweaks.inspect_local_plist"))
                .accessibilityIdentifier("gestalt.inspect")
                .disabled(editor.busy || failureAlertPending)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList, .data]) { result in
            editor.failure = nil
            do {
                let (name, data) = try importedData(result, limit: 32 * 1024 * 1024)
                local = PlistInspection(name: name, document: try GestaltDocument(data: data))
                editor.failure = nil
            } catch {
                if !isUserCancelledError(error) {
                    editor.failure = tweakErrorText(error)
                }
            }
        }
        .alert(
            compatibilityAlert?.title ?? "",
            isPresented: Binding(
                get: { compatibilityAlert != nil },
                set: { if !$0 { compatibilityAlert = nil } })
        ) {
            Button(tweakString("tweaks.done"), role: .cancel) {}
        } message: {
            Text(compatibilityAlert?.message ?? "")
        }
        .sheet(item: $local) { info in
            NavigationStack {
                InspectionPage(info: info)
                    .toolbar { Button(tweakString("tweaks.done")) { local = nil } }
            }
        }
    }

    private func history(_ snapshot: GestaltDocumentSnapshot, _ doc: GestaltDocument) -> some View {
        @Bindable var editor = editor
        let keys = snapshot.originals.keys.sorted().filter {
            !GestaltKeys.hardwareIdentity.contains($0) && !GestaltKeys.deviceIdentityKeys.contains($0)
        }
        return Section(tweakString("tweaks.backup_and_restore")) {
            Toggle(tweakString("tweaks.create_a_manual_backup"), isOn: $editor.draft.manualBackup)
                .disabled(editor.draft.restoreID != nil || !editor.draft.keys.isEmpty)
                .accessibilityIdentifier("gestalt.backup")
            if !editor.draft.backups.isEmpty {
                Picker(tweakString("tweaks.restore_device_backup"), selection: $editor.draft.restoreID) {
                    Text(tweakString("tweaks.do_not_restore")).tag(nil as UUID?)
                    ForEach(editor.draft.backups) { record in
                        Text("\(record.date.formatted(date: .numeric, time: .standard)) · \(record.byteCount) B")
                            .tag(Optional(record.id))
                    }
                }
                .disabled(editor.draft.manualBackup || !editor.draft.keys.isEmpty)
                .accessibilityIdentifier("gestalt.restore")
            }
            if !keys.isEmpty {
                DisclosureGroup(tweakString("tweaks.restore_original_values_by_key_selected", String(editor.draft.keys.count))) {
                    ForEach(keys, id: \.self) { key in
                        let originalValue = snapshot.originals[key]?.typedValue?.inspectionText ?? tweakString("tweaks.remove")
                        Toggle(isOn: Binding(get: { editor.draft.keys.contains(key) }, set: { enabled in
                            if enabled { editor.draft.keys.insert(key) } else { editor.draft.keys.remove(key) }
                        })) {
                            Text(key)
                            Text(tweakString("tweaks.restore_value", field(key, doc), originalValue))
                                .font(.caption)
                        }
                        .accessibilityIdentifier("gestalt.original.\(key)")
                    }
                }
                .disabled(editor.draft.manualBackup || editor.draft.restoreID != nil)
            }
        }
        .disabled(!editor.draft.patch.isEmpty)
    }

    @ViewBuilder private func options(_ doc: GestaltDocument) -> some View {
        @Bindable var editor = editor
        Section(tweakString("tweaks.region_and_display")) {
            Picker(tweakString("tweaks.sales_region"), selection: Binding<RegionPreset>(
                get: { editor.draft.patch.region?.salesRegion ?? .keep },
                set: { editor.draft.patch.region = $0 == .keep ? nil : .preset($0) }
            )) {
                Text(tweakString("tweaks.keep_current")).tag(RegionPreset.keep)
                regions("GestaltX", RegionPreset.gestaltXPresets)
                regions("Regitela", RegionPreset.regitelaPresets)
            }
            .accessibilityIdentifier("gestalt.region")
            if doc.canEditArtwork {
                Picker(tweakString("tweaks.dynamic_island_layout"), selection: $editor.draft.patch.dynamicIslandSubtype) {
                    ForEach(DynamicIslandSubtype.allCases) { item in
                        Text(item == .keep ? tweakString("tweaks.keep_current") : item.title).tag(item)
                    }
                }
            }
        }
        Section(tweakString("tweaks.cache_options")) {
            if let flags = try? DeviceCacheOptions.flags(in: doc) {
                Picker(tweakString("tweaks.facetime_audio"), selection: $editor.draft.patch.cacheOptionChoice) {
                    Text(tweakString("tweaks.keep_current")).tag(CacheOptionChoice.keep)
                    Text(tweakString("tweaks.enable")).tag(CacheOptionChoice.enable)
                    Text(tweakString("tweaks.restore_original")).tag(CacheOptionChoice.restoreOriginal)
                    Text(tweakString("tweaks.china_mainland_defaults")).tag(CacheOptionChoice.chinaDefault)
                }
                .accessibilityIdentifier("gestalt.audio")
                Text(tweakString("tweaks.current_flags_greentea_notgreentea", String(flags.greenTea ? 1 : 0), String(flags.notGreenTea ? 1 : 0)))
                    .font(.caption)
            } else {
                Text(tweakString("tweaks.unrecognized_audio_cache_layout"))
            }
            if let wapi = try? DeviceCacheOptions.wapi(in: doc) {
                Picker(wapi ? tweakString("tweaks.wapi_currently_on") : tweakString("tweaks.wapi_currently_off"), selection: $editor.draft.patch.wapiChoice) {
                    Text(tweakString("tweaks.keep_current")).tag(WAPIChoice.keep)
                    Text(tweakString("tweaks.disable")).tag(WAPIChoice.disable)
                    Text(tweakString("tweaks.restore_original")).tag(WAPIChoice.restoreOriginal)
                    Text(tweakString("tweaks.china_mainland_defaults")).tag(WAPIChoice.chinaDefault)
                }
                .accessibilityIdentifier("gestalt.wapi")
            } else {
                Text(tweakString("tweaks.unrecognized_wapi_cache_layout"))
            }
        }
    }

    private func regions(_ title: String, _ choices: [RegionPreset]) -> some View {
        Section(title) {
            ForEach(choices) { item in
                let locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? Locale.current.identifier)
                let country = locale.localizedString(forRegionCode: item.countryCode) ?? item.title
                Text("\(country) · \(item.salesInfo) · \(title)").tag(item)
            }
        }
    }

    private func capabilities(_ doc: GestaltDocument) -> some View {
        let titles: [CapabilityCategory: String] = [
            .display: tweakString("tweaks.display"), .device: tweakString("tweaks.device"), .ipad: "iPad", .intelligence: tweakString("tweaks.intelligence"), .advanced: tweakString("tweaks.advanced")
        ]
        let matches = CapabilityDescriptor.all.filter { item in
            let name = tweakTitles[item.id] ?? item.title
            return query.isEmpty || ([name, item.title] + item.keys).joined(separator: " ").localizedCaseInsensitiveContains(query)
        }
        return ForEach(CapabilityCategory.allCases) { category in
            let group = matches.filter { $0.category == category }
            if !group.isEmpty {
                Section(titles[category] ?? category.rawValue) {
                    ForEach(group) { item in
                        capability(item, doc)
                    }
                }
            }
        }
    }

    @ViewBuilder private func capability(_ item: CapabilityDescriptor, _ doc: GestaltDocument) -> some View {
        @Bindable var editor = editor
        let choice = Binding<PresetChoice>(
            get: { editor.draft.patch.capabilityChoices[item.id] ?? .keep },
            set: { value in
                editor.draft.patch.capabilityChoices[item.id] = value == .keep ? nil : value
                if item.requiresEnableConfirmation { editor.draft.patch.confirmedInternalBuildEnable = false }
            }
        )
        let currentValues = item.id == "ipadApps"
            ? ipadAppsCurrentValue(item, doc)
            : item.keys.map { field($0, doc) }
                .joined(separator: " / ")
        let verdict = GestaltCompatibilityMatrix.verdict(
            capabilityID: item.id,
            environment: environment)
        HStack(spacing: 8) {
            Picker(selection: choice) {
                ForEach(item.availableChoices) { value in
                    if value != .removeAdded || item.keys.allSatisfy({ editor.draft.snapshot?.originals[$0] == .absent }) {
                        Text(choiceTitle(value)).tag(value)
                    }
                }
            } label: {
                VStack(alignment: .leading) {
                    Text(tweakTitles[item.id] ?? item.title)
                    Text(tweakString(
                        "tweaks.current_value", currentValues))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("gestalt.\(item.id)")
            // Small red exclamation only (Yuhao 0.3.9):
            // unsupported and genuinely unknown options stay
            // operable; tapping the mark explains why.
            // Known-compatible options carry no mark at all.
            if verdict.isUnsupported || verdict.isUnknown,
               let noteKey = verdict.noteKey {
                Button {
                    var message = tweakString(noteKey)
                    if item.id == "aod" {
                        message += "\n"
                            + tweakString("tweaks.gestalt.burn_in")
                    }
                    compatibilityAlert = CompatibilityAlert(
                        title: tweakTitles[item.id] ?? item.title,
                        message: message)
                } label: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(tweakString(
                    "tweaks.gestalt.compatibility_reason"))
                .accessibilityIdentifier(
                    "gestalt.compat.\(item.id)")
            }
        }
        // Compatible-with-note (internal flags): grey caption,
        // no red mark — the note must actually be visible,
        // not a dead localization key.
        if case .compatible(let noteKey?) = verdict {
            Text(tweakString(noteKey))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if item.requiresEnableConfirmation && choice.wrappedValue == .enable {
            Toggle(tweakString("tweaks.gestalt.confirm_internal"), isOn: $editor.draft.patch.confirmedInternalBuildEnable)
        }
    }

    private func choiceTitle(_ choice: PresetChoice) -> String {
        switch choice {
        case .keep: tweakString("tweaks.keep_current")
        case .enable: tweakString("tweaks.enable")
        case .disable: tweakString("tweaks.restore_original")
        case .removeAdded: tweakString("tweaks.remove_added_keys")
        }
    }

    /// SupportedDeviceFamilies as people read it
    /// ("iPhone" / "iPhone + iPad") instead of raw XML.
    private func ipadAppsCurrentValue(
        _ item: CapabilityDescriptor, _ doc: GestaltDocument
    ) -> String {
        guard let key = item.keys.first else {
            return tweakString("tweaks.not_overridden")
        }
        let layout = try? MobileGestaltLayoutResolver.resolve(in: doc)
        if let effective = doc.effectiveValue(for: key, using: layout) {
            if let families = GestaltCompatibilityMatrix
                .deviceFamiliesText(effective.value) {
                return effective.isOverride
                    ? tweakString("tweaks.override_value", families)
                    : families
            }
            // Reuse the resolved layout/effective value
            // instead of field() resolving the layout again.
            return effective.isOverride
                ? tweakString(
                    "tweaks.override_value",
                    effective.value.inspectionText)
                : effective.value.inspectionText
        }
        if doc.extra[key] != nil {
            return tweakString("tweaks.unable_to_decode")
        }
        return tweakString("tweaks.not_overridden")
    }

    private func field(_ key: String, _ doc: GestaltDocument) -> String {
        // CacheExtra is only the override layer; the effective answer for a
        // capability key normally lives in its CacheData slot. Show the
        // effective value, marking overrides, instead of reporting every
        // untouched capability as unset.
        let layout = try? MobileGestaltLayoutResolver.resolve(in: doc)
        if let effective = doc.effectiveValue(for: key, using: layout) {
            return effective.isOverride
                ? tweakString("tweaks.override_value", effective.value.inspectionText)
                : effective.value.inspectionText
        }
        if doc.extra[key] != nil {
            return tweakString("tweaks.unable_to_decode")
        }
        return tweakString("tweaks.not_overridden")
    }

    private func load() async throws -> GestaltDraft {
        guard let services else { throw TweakFailure.unauthorized }
        let snapshot = try await services.gestalt.inspectDevice()
        let records = try await services.gestalt.backups().filter {
            $0.source == .device && $0.deviceID == services.deviceID
        }
        return GestaltDraft(snapshot: snapshot, backups: records)
    }

    private func commit(_ base: GestaltDraft, _ next: GestaltDraft) async throws -> (GestaltDraft, String) {
        guard let services, let snapshot = base.snapshot else { throw TweakFailure.unauthorized }
        let repository: any GestaltRepositoryProtocol = services.gestalt
        for item in CapabilityDescriptor.all where item.requiresEnableConfirmation {
            if next.patch.capabilityChoices[item.id] == .enable && !next.patch.confirmedInternalBuildEnable {
                throw SystemTweaksError.validationFailed(tweakString("tweaks.gestalt.confirm_required"))
            }
        }
        let current = try await repository.loadDevice()
        guard current.data == snapshot.data else { throw TweakFailure.stale }
        if next.manualBackup {
            let record = try await services.gestalt.saveManualBackup(from: current)
            let live = try await load()
            guard try await services.gestalt.backupData(for: record) == current.data,
                  live.backups.contains(where: { $0.id == record.id }) else { throw TweakFailure.mismatch }
            return (live, tweakString("tweaks.gestalt.backup_verified"))
        }
        let result: GestaltDocumentSnapshot
        if let id = next.restoreID {
            guard let record = base.backups.first(where: { $0.id == id }) else { throw TweakFailure.stale }
            result = try await repository.restoreBackup(record, expected: current)
        } else if !next.keys.isEmpty {
            result = try await repository.restoreOriginalKeys(next.keys, expected: current)
        } else {
            let original = try GestaltDocument(data: current.data)
            let preview = try original.applying(patch: next.patch, snapshot: current)
            guard !preview.matches(original) else { throw TweakFailure.noChange }
            result = try await repository.applyPatch(next.patch, expected: current)
        }
        guard let receipt = result.commitReceipt else { throw TweakFailure.noChange }
        let live = try await load()
        guard let data = live.snapshot?.data, data == result.data,
              TextDiffEngine.sha256Hex(data) == receipt.verifiedHash else { throw TweakFailure.mismatch }
        let before = try GestaltDocument(data: current.data)
        let after = try GestaltDocument(data: data)
        let changed = try before.diffExtra(to: after)
        let pending = GestaltActivation.pending(
            for: next.patch, restoring: next.restoreID != nil || !next.keys.isEmpty,
            changedKeys: Set(changed.map(\.key)), cacheChanged: before.cacheData != after.cacheData
        )
        return (live, verifiedMessage([pending]))
    }
}

private extension PlistTypedValue {
    var inspectionText: String {
        guard let raw = try? decodeRaw() else { return tweakString("tweaks.unable_to_decode") }
        if let data = raw as? Data { return "\(data.count.formatted()) B" }
        return kind.text(for: raw)
    }
}

private struct PlistInspection: Identifiable {
    let id = UUID()
    let name: String
    let document: GestaltDocument
}

private struct InspectionPage: View {
    let info: PlistInspection
    @State private var query = ""

    var body: some View {
        List {
            Section(tweakString("tweaks.cache")) {
                LabeledContent("UUID", value: info.document.cacheUUID ?? tweakString("tweaks.unknown"))
                LabeledContent(tweakString("tweaks.version"), value: info.document.cacheVersion ?? tweakString("tweaks.unknown"))
                LabeledContent(tweakString("tweaks.data_size"), value: "\(info.document.cacheData?.count ?? 0) B")
            }
            Section("CacheExtra") {
                ForEach(info.document.extra.keys.sorted().filter {
                    query.isEmpty || $0.localizedCaseInsensitiveContains(query)
                }, id: \.self) { key in
                    VStack(alignment: .leading) {
                        Text(key).font(.headline)
                        Text((try? info.document.typedValue(for: key))?.inspectionText ?? tweakString("tweaks.unable_to_decode"))
                            .foregroundStyle(.secondary)
                    }
                    .textSelection(.enabled)
                }
            }
        }
        .navigationTitle(info.name)
        .searchable(text: $query, prompt: Text(tweakString("tweaks.search_keys")))
    }
}
