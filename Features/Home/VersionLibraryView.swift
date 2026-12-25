import SwiftUI

public struct VersionLibraryView: View {
    private let assetID: String?
    private let container: AppContainer
    private let router: AppRouter

    public init(assetID: String?, container: AppContainer, router: AppRouter) {
        self.assetID = assetID
        self.container = container
        self.router = router
    }

    private var versions: [VersionRecord] {
        if let assetID {
            return container.versions.filter { $0.assetID == assetID }
        }
        return container.versions
    }

    public var body: some View {
        List {
            if versions.isEmpty {
                Section {
                    ContentUnavailableView(
                        "versions.empty.title",
                        systemImage: "clock.arrow.circlepath"
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
            } else {
                Section {
                    ForEach(versions) { version in
                        NavigationLink(value: AppRoute.versionDetail(versionID: version.id)) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    if version.pinned {
                                        Image(systemName: "pin.fill")
                                            .font(.caption)
                                            .foregroundStyle(Color.accentColor)
                                            .accessibilityLabel(Text("version.pinned"))
                                    }
                                    Text(version.relativePath)
                                        .font(.body.weight(.medium))
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    StatusBadge.forVersionDirection(version.direction)
                                }

                                HStack {
                                    Text(version.createdAt, format: .dateTime.month().day().hour().minute())
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if version.existed {
                                        Text("\(ByteFormatter.format(version.bytes)) · \(HashFormatter.short(version.contentDigest))")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Text("common.absent")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(minHeight: 44)
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("versions.title")
        .refreshable {
            await container.refreshAll()
        }
    }
}
