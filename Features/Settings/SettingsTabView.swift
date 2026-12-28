import SwiftUI
import UIKit

public struct SettingsTabView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    private let container: AppContainer
    private let router: AppRouter

    @State private var preferences: SettingsPreferencesViewModel

    public init(container: AppContainer, router: AppRouter) {
        self.container = container
        self.router = router
        _preferences = State(
            initialValue: SettingsPreferencesViewModel(
                store: container.settingsPreferenceStore
            )
        )
    }

    private var appVersionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3.5"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "7"
        return "\(short) (\(build))"
    }

    private var bundleIdentifierString: String {
        Bundle.main.bundleIdentifier ?? "atp01.osmium"
    }

    /// The localization actually in effect, in its own name
    /// (e.g. 简体中文 / Español), so the row never hides which
    /// language pack is active. Falls back to the raw identifier.
    private var currentLanguageName: String {
        guard let identifier = Bundle.main.preferredLocalizations.first
        else { return "" }
        let locale = Locale(identifier: identifier)
        return locale.localizedString(forIdentifier: identifier)
            ?? identifier
    }

    public var body: some View {
        List {
            Section {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                } label: {
                    ModuleRow(
                        "settings.language",
                        systemImage: "globe",
                        tint: .blue,
                        trailingText: currentLanguageName
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.row.language")

                Picker("settings.appearance", selection: Binding(
                    get: { preferences.draft.appearance },
                    set: { preferences.draft.appearance = $0 }
                )) {
                    ForEach(AppAppearance.allCases) { option in
                        Text(option.titleKey).tag(option)
                    }
                }
                .accessibilityIdentifier("settings.appearance")


                if let applyError = preferences.applyError {
                    Text(applyError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("settings.preferences.error")
                }
                if preferences.didVerifyLastApply {
                    StatusBadge(
                        "settings.preferences.verified",
                        systemImage: "checkmark.seal.fill",
                        tone: .positive
                    )
                    .accessibilityIdentifier("settings.preferences.verified")
                }
                if preferences.hasModifiedDraft {
                    Button("common.revert", role: .destructive) {
                        preferences.discardDraft()
                    }
                    .accessibilityIdentifier("settings.preferences.revert")
                }

            } header: {
                Text("settings.section.preferences")
            }
            .disabled(preferences.isApplying)

            Section("settings.section.system_extensions") {
                NavigationLink(value: AppRoute.module(.systemAccess)) {
                    ModuleRow(
                        "module.e2.system_access",
                        systemImage: "lock.shield.fill",
                        tint: .green
                    )
                }
                .accessibilityIdentifier("module.row.systemAccess")

                NavigationLink(value: AppRoute.systemLog) {
                    ModuleRow(
                        "settings.log.title",
                        systemImage: "doc.text.magnifyingglass",
                        tint: .gray
                    )
                }
                .accessibilityIdentifier("settings.row.systemLog")


            }


            Section("settings.section.about") {
                LabeledContent("settings.version", value: appVersionString)
                LabeledContent("settings.bundle_id") {
                    Text(bundleIdentifierString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("home.app_group") {
                    Text(container.appGroupIdentifier)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .tint(container.activeTheme?.accentColor(dark: colorScheme == .dark))
        .accessibilityIdentifier("settings.list")
        .navigationTitle("tab.settings")
        .toolbar {
            if preferences.hasModifiedDraft {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("common.apply") {
                        Task { await preferences.apply() }
                    }
                    .disabled(!preferences.canApply)
                    .accessibilityIdentifier("settings.preferences.apply")
                }
            }
        }
        .task { await preferences.reloadIfNeeded() }
    }
}
