import SwiftUI

// MARK: - Home Screen & Icons

public struct HomeIconsModuleView: View {
    @Bindable private var draftStore: ModuleDraftStore
    @State private var backendNotice: String?

    public init(draftStore: ModuleDraftStore) {
        self.draftStore = draftStore
    }

    public var body: some View {
        Form {
            Section {
                DraftModeNoticeRow()
            }

            Section("home_icons.section.layout") {
                Picker("home_icons.sort_mode", selection: $draftStore.drafts.homeIcons.sortMode) {
                    Text("home_icons.sort.name_asc").tag("nameAsc")
                    Text("home_icons.sort.name_desc").tag("nameDesc")
                    Text("home_icons.sort.smart").tag("smart")
                }
                Toggle("home_icons.preserve_folders", isOn: $draftStore.drafts.homeIcons.preserveFolders)
                LabeledContent("home_icons.folder_limit", value: "9 / page")
            }

            Section("home_icons.section.icon_override") {
                TextField("home_icons.bundle_id", text: $draftStore.drafts.homeIcons.targetBundleID)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                TextField("home_icons.display_name", text: $draftStore.drafts.homeIcons.customDisplayName)
                Picker("home_icons.original_icon", selection: $draftStore.drafts.homeIcons.originalIconMode) {
                    Text("home_icons.original.hide_in_place").tag("hideInPlace")
                    Text("home_icons.original.keep_last_page").tag("keepLastPage")
                }
            }

            Section {
                Picker("home_icons.ai_provider", selection: $draftStore.drafts.homeIcons.aiProvider) {
                    Text("DeepSeek").tag("deepseek")
                    Text("OpenAI").tag("openai")
                    Text("OpenRouter").tag("openrouter")
                    Text("Gemini").tag("gemini")
                    Text("common.custom").tag("custom")
                }
                Stepper(
                    value: $draftStore.drafts.homeIcons.requestTimeoutSeconds,
                    in: 30...600,
                    step: 30
                ) {
                    LabeledContent("home_icons.timeout", value: "\(draftStore.drafts.homeIcons.requestTimeoutSeconds)s")
                }
                Button {
                    backendNotice = NSLocalizedString("draft.backend_unavailable.default_message", comment: "")
                } label: {
                    Label("home_icons.action.preview_layout", systemImage: "square.grid.2x2")
                }
            } header: {
                Text("home_icons.section.assistant")
            } footer: {
                Text("draft.footer.local_only")
            }

            Section {
                Button("draft.action.reset", role: .destructive) {
                    draftStore.drafts.homeIcons = HomeIconsDraft()
                }
            }
        }
        .accessibilityIdentifier("module.detail.homeIcons")
        .navigationTitle("module.d5.home_icons")
        .navigationBarTitleDisplayMode(.inline)
        .backendUnavailableAlert(message: $backendNotice)
    }
}

// MARK: - Wallpapers & CarPlay

public struct WallpapersCarPlayModuleView: View {
    @Bindable private var draftStore: ModuleDraftStore
    @State private var backendNotice: String?

    public init(draftStore: ModuleDraftStore) {
        self.draftStore = draftStore
    }

    public var body: some View {
        Form {
            Section {
                DraftModeNoticeRow()
            }

            Section("wallpapers.section.video") {
                Picker("wallpapers.loop_mode", selection: $draftStore.drafts.wallpapersCarPlay.videoLoopMode) {
                    Text("wallpapers.loop.one_way").tag("oneWay")
                    Text("wallpapers.loop.boomerang").tag("boomerang")
                }

                Picker("wallpapers.max_clip", selection: $draftStore.drafts.wallpapersCarPlay.maxClipSeconds) {
                    Text("12s").tag(12)
                    Text("30s").tag(30)
                    Text("60s").tag(60)
                }

                LabeledContent("wallpapers.pack_limit", value: "256 MB")
            }

            Section {
                Picker("wallpapers.carplay.pixel_format", selection: $draftStore.drafts.wallpapersCarPlay.carPlayPixelFormat) {
                    Text("BGRA").tag("bgra")
                    Text("RGBA").tag("rgba")
                }

                Picker("wallpapers.carplay.scope", selection: $draftStore.drafts.wallpapersCarPlay.carPlayApplyScope) {
                    Text("wallpapers.scope.both").tag("both")
                    Text("wallpapers.scope.light").tag("light")
                    Text("wallpapers.scope.dark").tag("dark")
                }

                LabeledContent("wallpapers.carplay.slots", value: NSLocalizedString("draft.status.backend_not_connected", comment: ""))

                Button {
                    backendNotice = NSLocalizedString("draft.backend_unavailable.default_message", comment: "")
                } label: {
                    Label("wallpapers.action.scan_slots", systemImage: "car.fill")
                }
            } header: {
                Text("wallpapers.section.carplay")
            } footer: {
                Text("draft.footer.local_only")
            }

            Section {
                Button("draft.action.reset", role: .destructive) {
                    draftStore.drafts.wallpapersCarPlay = WallpapersCarPlayDraft()
                }
            }
        }
        .accessibilityIdentifier("module.detail.wallpapersCarPlay")
        .navigationTitle("module.d6.wallpapers_carplay")
        .navigationBarTitleDisplayMode(.inline)
        .backendUnavailableAlert(message: $backendNotice)
    }
}
