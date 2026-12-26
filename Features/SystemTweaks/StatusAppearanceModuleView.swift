import SwiftUI
import UniformTypeIdentifiers

struct StatusAppearanceModuleView: View {
    let services: SystemTweakServices?

    var body: some View {
        List {
            if let services {
                Section(tweakString("tweaks.status_bar")) {
                    NavigationLink {
                        StatusPage(services: services)
                    } label: {
                        Label(tweakString("tweaks.carrier_signal_and_icons"), systemImage: "cellularbars")
                    }
                    .accessibilityIdentifier("status.config")
                }
                Section(tweakString("tweaks.appearance")) {
                    NavigationLink {
                        GlassPage(services: services)
                    } label: {
                        Label(tweakString("tweaks.liquid_glass"), systemImage: "circle.lefthalf.filled")
                    }
                    .accessibilityIdentifier("status.glass")
                    NavigationLink {
                        BadgePage(repository: services.badges)
                    } label: {
                        Label(tweakString("tweaks.app_badges"), systemImage: "app.badge")
                    }
                    .accessibilityIdentifier("status.badges")
                }
            } else {
                AuthorizationRow()
            }
        }
        .navigationTitle(tweakString("tweaks.status_bar_and_appearance"))
        .accessibilityIdentifier("module.detail.statusAppearance")
    }
}

private struct StatusDraft: Equatable {
    var config = StatusBarConfig()
    var presets: [StatusBarPreset] = []
    var active: Data?
    var unknown = false
    var remove = false
}

private struct PresetDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(_ presets: [StatusBarPreset]) throws {
        data = try JSONEncoder().encode(presets)
    }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct StatusPage: View {
    let services: SystemTweakServices
    @State private var editor = TweakEditor(StatusDraft(), authorized: true)
    @State private var importing = false
    @State private var exporting = false
    @State private var document: PresetDocument?
    @State private var name = ""

    private var engine: any StatusOverrideRepositoryProtocol { services.status }
    private var archive: Bool { engine.activeFormat == .keyedArchive }

    var body: some View {
        @Bindable var editor = editor
        TweakForm(editor: editor, read: load, commit: commit) {
            Section(archive ? tweakString("tweaks.status_bar_archive_ios_27_or_later") : tweakString("tweaks.classic_status_bar")) {
                if editor.draft.unknown {
                    Text(tweakString("tweaks.status.replace_warning"))
                        .foregroundStyle(StatusTone.warning.foregroundColor)
                }
                if editor.draft.active != nil {
                    Toggle(tweakString("tweaks.remove_current_override_file"), isOn: $editor.draft.remove)
                        .accessibilityIdentifier("status.remove")
                    if editor.draft.remove && archive {
                        Text(tweakString("tweaks.status.removal_warning"))
                    }
                } else {
                    Text(tweakString("tweaks.status.absent"))
                }
            }
            if !editor.draft.remove {
                StatusFields(config: $editor.draft.config, archive: archive)
                    .onChange(of: editor.draft.config) { _, value in
                        let updated = value.preservingInactiveFields(from: editor.baseline.config)
                        if updated != value { editor.draft.config = updated }
                    }
                presets
            }
        }
        .navigationTitle(tweakString("tweaks.status_bar"))
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            editor.failure = nil
            do {
                let (_, data) = try importedData(result, limit: StatusBarPreset.maxSerializedBytes)
                let list = try JSONDecoder().decode([StatusBarPreset].self, from: data)
                let sanitized = try StatusBarPreset.validateList(list, format: engine.activeFormat, sanitizeForImport: true)
                try stage(sanitized)
            } catch {
                if !isUserCancelledError(error) {
                    editor.failure = tweakErrorText(error)
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: "StatusBar") {
            switch $0 {
            case .success:
                // No stale inline failure after a good export.
                editor.failure = nil
            case .failure(let error):
                if !isUserCancelledError(error) {
                    editor.failure = tweakErrorText(error)
                }
            }
        }
    }

    private func stage(_ list: [StatusBarPreset]) throws {
        editor.draft.presets = try StatusBarPreset.validateList(editor.draft.presets + list, format: engine.activeFormat)
        editor.failure = nil
    }

    private var presets: some View {
        Section {
            ForEach(editor.draft.presets) { preset in
                Button(preset.name) { editor.draft.config = preset.config }
                    .swipeActions {
                        Button(tweakString("tweaks.delete"), role: .destructive) {
                            editor.draft.presets.removeAll { $0.id == preset.id }
                        }
                    }
            }
            TextField(tweakString("tweaks.preset_name"), text: $name)
            Button(tweakString("tweaks.add_current_settings_as_a_preset")) {
                do {
                    try stage([StatusBarPreset(name: name, config: editor.draft.config)])
                    name = ""
                } catch { editor.failure = tweakErrorText(error) }
            }
            .disabled(name.isEmpty)
            Button(tweakString("tweaks.import_json_presets")) {
                // Clear at presentation so a repeat identical
                // import failure re-alerts.
                editor.failure = nil
                importing = true
            }
                .accessibilityIdentifier("status.import")
            Button(tweakString("tweaks.export_all_presets")) {
                // Clear at presentation so a repeat identical
                // export failure re-alerts.
                editor.failure = nil
                do {
                    document = try PresetDocument(editor.draft.presets)
                    exporting = true
                } catch { editor.failure = tweakErrorText(error) }
            }
            .disabled(editor.draft.presets.isEmpty)
            .accessibilityIdentifier("status.export")
        } header: {
            Text(tweakString("tweaks.local_presets"))
        } footer: {
            Text(tweakString("tweaks.presets.instructions"))
        }
    }

    private func readActive() async throws -> Data? {
        let url = await services.status.fileURL(for: engine.activeFormat)
        // First touch may synchronously acquire a daemon grant;
        // never block the main thread on it.
        let executor = services.executor
        return try await Task.detached(priority: .userInitiated) {
            try executor.readSnapshot(at: url).data
        }.value
    }

    private func encoded(_ config: StatusBarConfig) throws -> Data {
        if !archive { return try StatusBarClassicCodec.encode(config) }
        guard let data = StatusBarArchiveCodec.encode(from: config) else { throw TweakFailure.mismatch }
        return data
    }

    private func readExisting(_ data: Data) -> StatusBarConfig {
        if archive {
            let names = StatusBarArchiveCodec.carrierNames(from: data)
            let badges = StatusBarArchiveCodec.cellularBadges(from: data)
            return StatusBarConfig(
                carrierOn: names?.primary != nil, carrier: names?.primary ?? "",
                carrierBadgeOn: badges?.primary != nil, carrierBadge: badges?.primary ?? "",
                secondaryCarrierOn: names?.secondary != nil, secondaryCarrier: names?.secondary ?? "",
                secondaryCarrierBadgeOn: badges?.secondary != nil, secondaryCarrierBadge: badges?.secondary ?? ""
            )
        }
        let value = StatusBarClassicCodec.describe(data)
        guard value.valid else { return StatusBarConfig() }
        let config = StatusBarConfig(
            carrierOn: value.overrideServiceString, carrier: value.serviceString,
            carrierBadgeOn: value.overridePrimaryServiceBadgeString, carrierBadge: value.primaryServiceBadgeString,
            secondaryCarrierOn: value.overrideSecondaryServiceString, secondaryCarrier: value.secondaryServiceString,
            secondaryCarrierBadgeOn: value.overrideSecondaryServiceBadgeString,
            secondaryCarrierBadge: value.secondaryServiceBadgeString,
            timeOn: value.overrideTimeString, time: value.timeString,
            batteryOn: value.overrideBatteryCapacity, battery: Int(value.batteryCapacity),
            gsmOn: value.overrideGSMBars, gsmBars: Int(value.gsmBars),
            secondaryGsmOn: value.overrideSecondaryGSMBars, secondaryGsmBars: Int(value.secondaryGSMBars),
            wifiOn: value.overrideWiFiBars, wifiBars: Int(value.wifiBars),
            breadcrumbOn: value.overrideBreadcrumb, breadcrumb: value.breadcrumbTitle
        )
        return (try? config.validate(for: .classicStruct)) ?? StatusBarConfig()
    }

    private func load() async throws -> StatusDraft {
        var state = StatusDraft()
        state.presets = try await engine.loadPresets()
        if let data = try await readActive() {
            state.active = data
            if let saved = try await services.status.loadSavedConfig(),
               let valid = try? saved.validate(for: engine.activeFormat),
               try encoded(valid) == data {
                state.config = saved
            } else {
                state.config = readExisting(data)
                state.unknown = true
            }
        }
        return state
    }

    private func validate(_ config: StatusBarConfig, against old: StatusDraft) throws {
        for (enabled, text) in [(config.carrierOn, config.carrier), (config.secondaryCarrierOn, config.secondaryCarrier),
                                (config.timeOn, config.time), (config.breadcrumbOn, config.breadcrumb)] {
            if enabled && text.isEmpty { throw SystemTweaksError.invalidValue(tweakString("tweaks.fill_in_all_enabled_custom_text_fields")) }
        }
        if !archive {
            let labels = [config.carrier, config.carrierBadge, config.secondaryCarrier, config.secondaryCarrierBadge]
            guard config.time.utf8.count <= 63, config.breadcrumb.utf8.count <= 255,
                  labels.allSatisfy({ $0.utf8.count <= 99 }) else {
                throw SystemTweaksError.invalidValue(tweakString("tweaks.status.text_limits"))
            }
        }
        let validated = try config.validate(for: engine.activeFormat)
        if config.hasAnyArchiveOverride, try encoded(validated) == old.active {
            throw TweakFailure.noChange
        }
    }

    private func commit(_ old: StatusDraft, _ next: StatusDraft) async throws -> (StatusDraft, String) {
        let deviceChange = next.remove || old.config != next.config
        if deviceChange {
            guard try await readActive() == old.active else { throw TweakFailure.stale }
            if !next.remove { try validate(next.config, against: old) }
        }
        if old.presets != next.presets {
            let saved = try await engine.savePresets(next.presets)
            guard saved == next.presets, try await engine.loadPresets() == saved else { throw TweakFailure.mismatch }
        }
        guard deviceChange else { return (next, tweakString("tweaks.presets.verified")) }
        let result: StatusOverrideResult
        if next.remove {
            result = try await engine.restoreActiveOverride()
        } else {
            result = try await engine.apply(next.config, previous: old.config)
        }
        let live = try await load()
        guard let receipt = result.receipts.first, receipt.verifiedExisted == (live.active != nil),
              receipt.verifiedHash == live.active.map({ TextDiffEngine.sha256Hex($0) }),
              (result.removed ? live.active == nil : (!live.unknown && live.config == next.config))
        else { throw TweakFailure.mismatch }
        return (live, verifiedMessage([result.activation]))
    }
}

private extension StatusBarConfig {
    func preservingInactiveFields(from base: Self) -> Self {
        var value = self
        if !carrierOn { value.carrier = base.carrier }
        if !carrierBadgeOn { value.carrierBadge = base.carrierBadge }
        if !secondaryCarrierOn { value.secondaryCarrier = base.secondaryCarrier }
        if !secondaryCarrierBadgeOn { value.secondaryCarrierBadge = base.secondaryCarrierBadge }
        if !timeOn { value.time = base.time }
        if !breadcrumbOn { value.breadcrumb = base.breadcrumb }
        if !batteryOn { value.battery = base.battery }
        if !gsmOn { value.gsmBars = base.gsmBars }
        if !secondaryGsmOn { value.secondaryGsmBars = base.secondaryGsmBars }
        if !wifiOn { value.wifiBars = base.wifiBars }
        if !(carrierOn || carrierBadgeOn || gsmOn || secondaryCarrierOn || secondaryCarrierBadgeOn || secondaryGsmOn) {
            value.cellularType = base.cellularType
        }
        return value
    }
}

private struct StatusFields: View {
    @Binding var config: StatusBarConfig
    let archive: Bool

    var body: some View {
        Section(tweakString("tweaks.primary_sim")) {
            custom(tweakString("tweaks.carrier"), id: "status.toggle.运营商", $config.carrierOn, $config.carrier)
            custom(tweakString("tweaks.primary_label"), id: "status.toggle.主卡标签", $config.carrierBadgeOn, $config.carrierBadge)
            bars(tweakString("tweaks.primary_signal"), id: "status.toggle.主卡信号", $config.gsmOn, $config.gsmBars, 4)
        }
        Section(tweakString("tweaks.secondary_sim")) {
            custom(tweakString("tweaks.secondary_carrier"), id: "status.toggle.副卡运营商", $config.secondaryCarrierOn, $config.secondaryCarrier)
            custom(tweakString("tweaks.secondary_label"), id: "status.toggle.副卡标签", $config.secondaryCarrierBadgeOn, $config.secondaryCarrierBadge)
            bars(tweakString("tweaks.secondary_signal"), id: "status.toggle.副卡信号", $config.secondaryGsmOn, $config.secondaryGsmBars, 4)
        }
        Section(tweakString("tweaks.connection_and_battery")) {
            if archive && (config.carrierOn || config.carrierBadgeOn || config.gsmOn ||
                           config.secondaryCarrierOn || config.secondaryCarrierBadgeOn || config.secondaryGsmOn) {
                Picker(tweakString("tweaks.cellular_network"), selection: $config.cellularType) {
                    ForEach(CellularNetworkType.allCases) { type in
                        Text(networkLabel(type)).tag(type.rawValue)
                    }
                }
            }
            bars(tweakString("tweaks.wi_fi_signal"), id: "status.toggle.无线局域网信号", $config.wifiOn, $config.wifiBars, 3)
            bars(tweakString("tweaks.battery_level"), id: "status.toggle.电量", $config.batteryOn, $config.battery, 100)
        }
        Section(tweakString("tweaks.text")) {
            custom(tweakString("tweaks.time"), id: "status.toggle.时间", $config.timeOn, $config.time)
            custom(tweakString("tweaks.back_link"), id: "status.toggle.返回提示", $config.breadcrumbOn, $config.breadcrumb)
        }
        if archive {
            Section(tweakString("tweaks.hidden_icons")) {
                Toggle("VPN", isOn: $config.hideVPN)
                Toggle(tweakString("tweaks.location"), isOn: $config.hideLocation)
                Toggle(tweakString("tweaks.rotation_lock"), isOn: $config.hideRotationLock)
                Toggle(tweakString("tweaks.alarm"), isOn: $config.hideAlarm)
                Toggle(tweakString("tweaks.silent_mode"), isOn: $config.hideRingerSilence)
                Toggle(tweakString("tweaks.focus"), isOn: $config.hideQuietMode)
                Toggle(tweakString("tweaks.bluetooth"), isOn: $config.hideBluetooth)
            }
        }
    }

    private func networkLabel(_ type: CellularNetworkType) -> String {
        switch type {
        case .none: tweakString("tweaks.none")
        case .satellite: tweakString("tweaks.satellite")
        default: type.label
        }
    }

    @ViewBuilder private func custom(_ title: String, id: String, _ enabled: Binding<Bool>, _ text: Binding<String>) -> some View {
        Toggle(title, isOn: enabled).accessibilityIdentifier(id)
        if enabled.wrappedValue { TextField(title, text: text) }
    }

    @ViewBuilder private func bars(_ title: String, id: String, _ enabled: Binding<Bool>, _ value: Binding<Int>, _ max: Int) -> some View {
        Toggle(title, isOn: enabled).accessibilityIdentifier(id)
        if enabled.wrappedValue { Stepper("\(value.wrappedValue) / \(max)", value: value, in: 0...max) }
    }
}
