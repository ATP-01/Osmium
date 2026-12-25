import SwiftUI

/// Mach-O page: read-only slices, load commands, signature and entitlements.
public struct MachOViewerPage: View {
    private let model: MachOViewerModel

    public init(model: MachOViewerModel) {
        self.model = model
    }

    public var body: some View {
        List {
            if let failure = model.loadFailure {
                Section("common.error") {
                    Text(failure)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("files.editor.loadError")
                }
            }

            if model.isLoading {
                Section { ProgressView().frame(maxWidth: .infinity) }
            } else if let report = model.report {
                if !report.warnings.isEmpty {
                    Section("editor.macho.warnings") {
                        ForEach(Array(report.warnings.enumerated()), id: \.offset) { _, warning in
                            Text(warning)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                ForEach(report.slices) { slice in
                    Section(slice.cpu.isEmpty ? "Slice" : slice.cpu) {
                        if !slice.fileType.isEmpty {
                            LabeledContent("editor.macho.file_type", value: slice.fileType)
                        }
                        if let uuid = slice.uuid {
                            LabeledContent("editor.macho.uuid") {
                                Text(uuid)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        if let platform = slice.platform {
                            LabeledContent("editor.macho.platform", value: platform)
                        }
                        if let minOS = slice.minOS {
                            LabeledContent("editor.macho.min_os", value: minOS)
                        }
                        if let sdk = slice.sdk {
                            LabeledContent("editor.macho.sdk", value: sdk)
                        }
                        if let encrypted = slice.encrypted {
                            LabeledContent("editor.macho.encrypted", value: encrypted ? "true" : "false")
                        }
                        if let installName = slice.installName {
                            LabeledContent("editor.macho.install_name") {
                                Text(installName)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        if !slice.flags.isEmpty {
                            LabeledContent("editor.macho.flags", value: slice.flags.joined(separator: ", "))
                        }
                    }

                    if !slice.segments.isEmpty {
                        Section("editor.macho.segments") {
                            ForEach(Array(slice.segments.enumerated()), id: \.offset) { _, segment in
                                LabeledContent(
                                    segment.name,
                                    value: ByteFormatter.format(Int64(bitPattern: segment.vmSize))
                                )
                            }
                        }
                    }

                    if !slice.libraries.isEmpty {
                        Section("editor.macho.libraries") {
                            ForEach(Array(slice.libraries.enumerated()), id: \.offset) { _, library in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(library.path)
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                    Text(library.version + (library.kind.map { " · \($0)" } ?? ""))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    if !slice.rpaths.isEmpty {
                        Section("editor.macho.rpaths") {
                            ForEach(Array(slice.rpaths.enumerated()), id: \.offset) { _, rpath in
                                Text(rpath)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                    }

                    if let signature = slice.signature {
                        Section("editor.macho.signature") {
                            if let identifier = signature.identifier {
                                LabeledContent("editor.macho.identifier", value: identifier)
                            }
                            if let teamID = signature.teamID {
                                LabeledContent("editor.macho.team", value: teamID)
                            }
                            LabeledContent("editor.macho.adhoc", value: signature.adhoc ? "true" : "false")
                            LabeledContent("editor.macho.cms", value: signature.hasCMS ? "true" : "false")
                            if let entitlements = signature.entitlements {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("editor.macho.entitlements")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    SyntaxHighlightedText(text: entitlements, language: "xml")
                                }
                            }
                        }
                    }

                    if !slice.warnings.isEmpty {
                        Section("editor.macho.slice_warnings") {
                            ForEach(Array(slice.warnings.enumerated()), id: \.offset) { _, warning in
                                Text(warning)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
            } else {
                Section {
                    Text("editor.macho.unavailable")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .task {
            if model.report == nil && model.loadFailure == nil {
                await model.load()
            }
        }
    }
}

/// metadata page: real POSIX metadata, flags and detected kind.
public struct FileMetadataPage: View {
    private let model: FileMetadataModel

    public init(model: FileMetadataModel) {
        self.model = model
    }

    public var body: some View {
        List {
            if let failure = model.loadFailure {
                Section("common.error") {
                    Text(failure)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("files.editor.loadError")
                }
            }

            if model.isLoading {
                Section { ProgressView().frame(maxWidth: .infinity) }
            } else if let report = model.report {
                Section("files.inspector.metadata") {
                    LabeledContent("files.inspector.path") {
                        Text(report.url.path)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("files.inspector.size", value: ByteFormatter.format(Int64(bitPattern: report.fileSize)))
                    LabeledContent("editor.metadata.allocated", value: ByteFormatter.format(Int64(bitPattern: report.allocatedBytes)))
                    LabeledContent("editor.metadata.permissions", value: report.permissionsOctal)
                    LabeledContent("editor.metadata.owner", value: "\(report.uid):\(report.gid)")
                    if !report.flags.isEmpty {
                        LabeledContent("editor.metadata.flags", value: report.flags.joined(separator: ", "))
                    }
                    LabeledContent("editor.metadata.kind", value: report.detectedKind.rawValue)
                    if let created = report.createdAt {
                        LabeledContent("files.inspector.created") {
                            Text(created, format: .dateTime)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let modified = report.modifiedAt {
                        LabeledContent("files.inspector.modified") {
                            Text(modified, format: .dateTime)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let sha = report.sha256 {
                        LabeledContent("diff.sha256") {
                            Text(HashFormatter.short(sha))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
            } else {
                Section {
                    Text("editor.metadata.unavailable")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .task {
            if model.report == nil && model.loadFailure == nil {
                await model.load()
            }
        }
    }
}

/// custom-inspector page. Nothing runs until the user picks an installed inspector.
public struct CustomInspectorPage: View {
    private let model: CustomInspectorModel

    public init(model: CustomInspectorModel) {
        self.model = model
    }

    public var body: some View {
        List {
            if let failure = model.failureMessage {
                Section("common.error") {
                    Text(failure)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("files.editor.inspectorError")
                }
            }

            Section("editor.inspector.available") {
                if model.descriptors.isEmpty {
                    Text("editor.inspector.none_installed")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.descriptors) { descriptor in
                        Button {
                            model.select(descriptor)
                        } label: {
                            ModuleRow(
                                LocalizedStringKey(descriptor.name),
                                subtitle: descriptor.inspectorDescription.map { LocalizedStringKey($0) },
                                systemImage: "curlybraces.square",
                                tint: model.selected?.id == descriptor.id ? .accentColor : .secondary
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                ForEach(Array(model.discoveryProblems.enumerated()), id: \.offset) { _, problem in
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Button("editor.inspector.run") {
                    Task { await model.run() }
                }
                .disabled(model.selected == nil || model.isRunning)
                .accessibilityIdentifier("files.editor.inspectorRun")
            }

            if model.isRunning {
                Section { ProgressView().frame(maxWidth: .infinity) }
            }

            if let result = model.result {
                if let title = result.title, !title.isEmpty {
                    Section { Text(title).font(.headline) }
                }

                ForEach(Array(result.sections.enumerated()), id: \.offset) { _, section in
                    Section(section.title ?? "") {
                        ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                            LabeledContent(row.label) {
                                Text(row.value)
                                    .font(.caption.monospaced())
                                    .multilineTextAlignment(.trailing)
                                    .textSelection(.enabled)
                            }
                        }
                        if let text = section.text, !text.isEmpty {
                            Text(text)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }

                if !result.log.isEmpty {
                    Section("editor.inspector.log") {
                        ForEach(Array(result.log.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if result.capped || result.inputCut {
                    Section {
                        Text("editor.inspector.capped")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .task { model.discover() }
    }
}
