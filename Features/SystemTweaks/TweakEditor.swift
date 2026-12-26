import SwiftUI

@MainActor @Observable
final class TweakEditor<Value: Equatable> {
    private(set) var baseline: Value
    var draft: Value {
        didSet {
            if draft != oldValue { message = nil }
        }
    }
    private(set) var busy = false
    private(set) var loaded = false
    private(set) var hasAttemptedLoad = false
    var message: String?
    var failure: String?
    let authorized: Bool

    init(_ initial: Value, authorized: Bool) {
        draft = initial
        baseline = initial
        self.authorized = authorized
    }

    var dirty: Bool { draft != baseline }
    var canApply: Bool { authorized && loaded && dirty && !busy }

    func discard() {
        guard !busy else { return }
        draft = baseline
        failure = nil
    }

    func load(_ read: @MainActor () async throws -> Value) async {
        guard authorized, !busy, !dirty else { return }
        busy = true
        defer {
            busy = false
            hasAttemptedLoad = true
        }
        loaded = false
        failure = nil
        message = nil
        do {
            baseline = try await read()
            draft = baseline
            loaded = true
        } catch is CancellationError {
            // Navigation cancelled the load; not a failure.
            return
        } catch {
            failure = tweakErrorText(error)
        }
    }

    func apply(_ commit: @MainActor (Value, Value) async throws -> (Value, String)) async {
        guard canApply else { return }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        do {
            let (verified, feedback) = try await commit(baseline, draft)
            baseline = verified
            draft = verified
            message = feedback
        } catch is CancellationError {
            // Cancelled mid-apply; draft stays for retry/discard.
            return
        } catch {
            failure = tweakErrorText(error)
        }
    }
}

func tweakErrorText(_ error: Error) -> String {
    guard let issue = error as? SystemTweaksError else { return error.localizedDescription }
    switch issue {
    case .invalidPlist(let reason): return tweakString("tweaks.invalid_property_list", reason)
    case .invalidValue(let reason), .validationFailed(let reason): return tweakString("tweaks.settings_failed_validation", reason)
    case .accessDenied(let reason): return tweakString("tweaks.access_denied", reason)
    case .baselineChanged(let reason): return tweakString("tweaks.the_source_file_changed_reload_it", reason)
    case .generationMismatch(let expectedID, let actualID, let expectedVersion, let actualVersion, let expectedBytes, let actualBytes):
        func generation(_ id: String?, _ version: String?, _ bytes: Int?) -> String {
            let unknown = tweakString("tweaks.unknown")
            return "\(id ?? unknown) · \(version ?? unknown) · \(bytes.map(String.init) ?? unknown) B"
        }
        return tweakString("tweaks.cache_version_mismatch",
                           generation(expectedID, expectedVersion, expectedBytes),
                           generation(actualID, actualVersion, actualBytes))
    case .deviceIdentityMismatch(let reason): return tweakString("tweaks.device_identity_mismatch", reason)
    case .deviceIdentityMutationForbidden: return tweakString("tweaks.error.identity_protected")
    case .cacheLayoutUnsupported(let reason): return tweakString("tweaks.unsupported_cache_layout", reason)
    case .unrelatedCacheBytesModified: return tweakString("tweaks.error.cache_mutation")
    case .missingOriginalBaseline(let reason): return tweakString("tweaks.original_values_are_unavailable", reason)
    case .regionConflict(let sales, let standalone): return tweakString("tweaks.sales_region_conflicts_with_region_code", sales, standalone)
    case .backupVerificationFailed(let reason): return tweakString("tweaks.backup_verification_failed", reason)
    case .writeVerificationFailed(let reason): return tweakString("tweaks.write_verification_failed", reason)
    case .rollbackFailed(let reason): return tweakString("tweaks.rollback_failed", reason)
    case .respringForbidden(let reason): return tweakString("tweaks.do_not_reload_the_home_screen", reason)
    case .sqliteFailed(let reason): return tweakString("tweaks.database_operation_failed", reason)
    case .ioFailed(let reason): return tweakString("tweaks.file_access_failed", reason)
    }
}

struct AuthorizationRow: View {
    var body: some View {
        Section {
            Label(tweakString("tweaks.system_access_required"), systemImage: "lock.fill")
                .foregroundStyle(StatusTone.warning.foregroundColor)
                .accessibilityIdentifier("tweaks.authorization")
            Text(tweakString("tweaks.authorization.instructions"))
                .foregroundStyle(.secondary)
        }
    }
}

private struct OptionalAccessibilityIdentifier: ViewModifier {
    let identifier: String?

    func body(content: Content) -> some View {
        if let identifier {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}

struct TweakForm<Value: Equatable, Content: View>: View {
    let editor: TweakEditor<Value>
    var formIdentifier: String? = nil
    let read: @MainActor () async throws -> Value
    let commit: @MainActor (Value, Value) async throws -> (Value, String)
    var onFailureAlertPendingChange: ((Bool) -> Void)? = nil
    @ViewBuilder let content: () -> Content
    @State private var alertFailure: String?

    var body: some View {
        Form {
            if !editor.authorized {
                AuthorizationRow()
            } else if editor.loaded {
                content()
            } else if editor.hasAttemptedLoad && !editor.busy {
                Button(tweakString("tweaks.reload")) { Task { await editor.load(read) } }
                    .accessibilityIdentifier("tweaks.retry")
            } else {
                ProgressView()
            }
        }
        .modifier(OptionalAccessibilityIdentifier(identifier: formIdentifier))
        .disabled(editor.busy)
        .safeAreaInset(edge: .bottom) {
            if editor.dirty && !editor.canApply && !editor.busy
                && editor.failure == nil && editor.message == nil {
                Text(tweakString("tweaks.apply.hint_blocked"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding().background(.regularMaterial)
                    .accessibilityIdentifier("tweaks.applyHint")
            } else if let text = editor.failure ?? editor.message {
                Text(text)
                    .font(.callout)
                    .foregroundStyle((editor.failure == nil ? StatusTone.positive : .critical).foregroundColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding().background(.regularMaterial)
                    .accessibilityIdentifier("tweaks.feedback")
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if editor.busy {
                    ProgressView()
                } else if editor.dirty {
                    Button(tweakString("tweaks.discard")) {
                        editor.discard()
                        Task { await editor.load(read) }
                    }
                    .disabled(alertFailure != nil)
                    .accessibilityIdentifier("tweaks.discard")
                    Button(tweakString("tweaks.apply")) { Task { await editor.apply(commit) } }
                        .disabled(!editor.canApply || alertFailure != nil)
                        .accessibilityIdentifier("tweaks.apply")
                } else if editor.loaded {
                    Button(tweakString("common.refresh")) {
                        Task { await editor.load(read) }
                    }
                    .disabled(alertFailure != nil)
                    .accessibilityIdentifier("tweaks.reload")
                }
            }
        }
        .task {
            if !editor.loaded { await editor.load(read) }
        }
        .onChange(of: editor.failure) { _, failure in
            if let failure { alertFailure = failure }
        }
        .onChange(of: alertFailure) { _, failure in
            onFailureAlertPendingChange?(failure != nil)
        }
        .failureAlert(message: $alertFailure)
    }
}

func importedData(_ result: Result<URL, Error>, limit: Int) throws -> (String, Data) {
    let url = try result.get()
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: limit + 1) ?? Data()
    guard data.count <= limit else { throw SystemTweaksError.invalidValue(tweakString("tweaks.the_imported_file_is_too_large")) }
    return (url.lastPathComponent, data)
}
