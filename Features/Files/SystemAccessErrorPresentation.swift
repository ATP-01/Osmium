import Darwin
import Foundation

/// Localized, structured presentation of a `SystemAccessError`
/// for the UI (0.3.9). The raw English diagnostic stays available
/// verbatim in `technicalDetail` (folded disclosure in the UI);
/// the headline/explanation the user reads first are localized
/// and say what happened and whether retrying can help.
///
/// `SystemAccessError.errorDescription` is deliberately unchanged:
/// logs and existing tests key off its route/code text.
struct SystemAccessErrorPresentation: Equatable, Sendable {
    enum Category: Equatable, Sendable {
        /// Target is outside what this channel can reach
        /// (daemon refused / outside every root). Retrying the
        /// same target will not help; it is not a signing error.
        case outOfScope
        case permissionDenied
        /// Daemon did not answer / backoff / race: retry later.
        case transientDaemon
        case expiredOrClosed
        case filesystem
    }

    let headline: String
    let explanation: String
    let technicalDetail: String
    let category: Category
    /// Daemon/bridge code when the failure carries one (-5 etc.).
    let code: Int?

    var isTransient: Bool { category == .transientDaemon }
    var isHardRefusal: Bool {
        category == .outOfScope || category == .permissionDenied
    }

    /// One-line alert text: localized headline + explanation,
    /// with the numeric code as a short suffix instead of the
    /// whole English diagnostic.
    var alertText: String {
        var text = headline
        if !explanation.isEmpty { text += "\n" + explanation }
        if let code {
            text += String(
                format: NSLocalizedString(
                    "files.error.code_suffix_format", comment: ""),
                Int64(code))
        }
        return text
    }

    static func present(
        _ error: any Error,
        target: FileLocationAccess? = nil
    ) -> SystemAccessErrorPresentation {
        let detail = error.localizedDescription
        guard let accessError = error as? SystemAccessError else {
            if error is CancellationError {
                return .init(
                    headline: localized("files.error.cancelled"),
                    explanation: "",
                    technicalDetail: detail,
                    category: .transientDaemon, code: nil)
            }
            return .init(
                headline: localized("files.error.generic"),
                explanation: "",
                technicalDetail: detail,
                category: .filesystem, code: nil)
        }
        switch accessError {
        case .acquisitionFailed(let route, let code, _):
            return acquisition(
                route: route, code: code, detail: detail,
                target: target)
        case .backendUnavailable:
            // The route cannot reach this target at all;
            // retrying the same target cannot recover it, so
            // this is scope, not a transient daemon stall.
            return .init(
                headline: localized("files.error.backend_unavailable"),
                explanation: localized("files.error.outside.detail"),
                technicalDetail: detail,
                category: .outOfScope, code: nil)
        case .groupUnavailable:
            return .init(
                headline: localized("files.error.group_unavailable"),
                explanation: "",
                technicalDetail: detail,
                category: .outOfScope, code: nil)
        case .permissionDenied:
            return .init(
                headline: localized("files.error.permission_denied"),
                explanation: localized("files.error.permission_denied.detail"),
                technicalDetail: detail,
                category: .permissionDenied, code: nil)
        case .invalidPath:
            return .init(
                headline: localized("files.error.invalid_path"),
                explanation: "",
                technicalDetail: detail,
                category: .filesystem, code: nil)
        case .expired, .closed:
            return .init(
                headline: localized("files.error.lease_expired"),
                explanation: localized("files.error.retry_later"),
                technicalDetail: detail,
                category: .expiredOrClosed, code: nil)
        case .timedOut:
            return .init(
                headline: localized("files.error.timeout"),
                explanation: localized("files.error.retry_later"),
                technicalDetail: detail,
                category: .transientDaemon, code: nil)
        case .missing:
            return .init(
                headline: localized("files.error.missing"),
                explanation: "",
                technicalDetail: detail,
                category: .filesystem, code: nil)
        case .alreadyExists:
            return .init(
                headline: localized("files.error.already_exists"),
                explanation: "",
                technicalDetail: detail,
                category: .filesystem, code: nil)
        case .noSpace:
            return .init(
                headline: localized("files.error.no_space"),
                explanation: "",
                technicalDetail: detail,
                category: .filesystem, code: nil)
        case .posix(let posixCode):
            if posixCode == EPERM || posixCode == EACCES {
                return .init(
                    headline: localized("files.error.permission_denied"),
                    explanation: localized(
                        "files.error.permission_denied.detail"),
                    technicalDetail: detail,
                    category: .permissionDenied, code: Int(posixCode))
            }
            if posixCode == EMFILE || posixCode == ENFILE {
                return .init(
                    headline: localized("files.error.descriptors"),
                    explanation: localized("files.error.retry_later"),
                    technicalDetail: detail,
                    category: .transientDaemon, code: Int(posixCode))
            }
            return .init(
                headline: localized("files.error.generic"),
                explanation: "",
                technicalDetail: detail,
                category: .filesystem, code: Int(posixCode))
        }
    }

    /// Route-aware code dispatch. The numeric ranges are
    /// disjoint by construction (-21...-25 SystemGroup,
    /// -40...-47 MobileGestalt token), but -1...-10 means
    /// different things on hotd0g vs worse_query: worse_query
    /// -2 is a missing containermanager library and -6 a
    /// NULL sandbox token (patched route), neither is a
    /// VoiceShortcuts stall worth retrying. `auto` reports
    /// the hotd0g headline code (bridge contract), so it
    /// follows hotd0g semantics.
    private static func acquisition(
        route: AccessRoute, code: Int, detail: String,
        target: FileLocationAccess?
    ) -> SystemAccessErrorPresentation {
        let isSystemGroup: Bool = {
            if case .systemGroup = target { return true }
            return false
        }()
        func make(
            _ headlineKey: String, _ explanationKey: String,
            _ category: Category
        ) -> SystemAccessErrorPresentation {
            .init(
                headline: localized(headlineKey),
                explanation: explanationKey.isEmpty
                    ? "" : localized(explanationKey),
                technicalDetail: detail,
                category: category, code: code)
        }
        let refusedExplanation = isSystemGroup
            ? "files.error.refused.system_group"
            : "files.error.refused.detail"
        switch code {
        case -9:
            // Outside every root. Any route: worse_query
            // never returns -9, and the structural-root
            // refusal synthesizes it with the caller's route
            // attached (gate stage 4).
            return make(
                "files.error.outside",
                "files.error.outside.detail", .outOfScope)
        // GXSystemGroupError (-21...-25), any route.
        case -21:
            return make(
                "files.error.unsupported",
                "files.error.outside.detail", .outOfScope)
        case -22:
            return make(
                "files.error.library_missing",
                "files.error.outside.detail", .outOfScope)
        case -23:
            // No container-manager privilege: channel scope,
            // not a signing mistake.
            return make(
                "files.error.refused", refusedExplanation,
                .outOfScope)
        case -24, -25:
            return make(
                "files.error.consume", "files.error.retry_later",
                .transientDaemon)
        // GXMGTokenError (-40...-47), any route.
        case -40:
            return make(
                "files.error.unsupported",
                "files.error.outside.detail", .outOfScope)
        case -41:
            return make(
                "files.error.group_unavailable",
                "files.error.outside.detail", .outOfScope)
        case -42:
            return make(
                "files.error.library_missing",
                "files.error.outside.detail", .outOfScope)
        case -43:
            return make(
                "files.error.parent_grant",
                "files.error.refused.detail", .outOfScope)
        case -44:
            return make(
                "files.error.mg_race", "files.error.retry_later",
                .transientDaemon)
        case -45:
            return make(
                "files.error.mg_race",
                "files.error.refused.detail", .outOfScope)
        case -46:
            return make(
                "files.error.consume", "files.error.retry_later",
                .transientDaemon)
        case -47:
            return make(
                "files.error.protected_group",
                "files.error.outside.detail", .outOfScope)
        default:
            break
        }
        if route == .worseQuery {
            switch code {
            case -1:
                // App Group unavailable / protected group.
                return make(
                    "files.error.group_unavailable",
                    "files.error.outside.detail", .outOfScope)
            case -2:
                return make(
                    "files.error.library_missing",
                    "files.error.outside.detail", .outOfScope)
            case -5, -6:
                // containermanagerd rejected the query / gave
                // no token: the patched route refusing, not a
                // timeout.
                return make(
                    "files.error.refused", refusedExplanation,
                    .outOfScope)
            default:
                return make("files.error.generic", "", .filesystem)
            }
        }
        // GXHotd0gError (-1...-10); auto follows hotd0g.
        switch code {
        case -1:
            return make(
                "files.error.unsupported",
                "files.error.outside.detail", .outOfScope)
        case -2:
            return make(
                "files.error.daemon_no_answer",
                "files.error.retry_later", .transientDaemon)
        case -3:
            return make(
                "files.error.carrier",
                "files.error.refused.detail", .outOfScope)
        case -4:
            return make(
                "files.error.forge",
                "files.error.refused.detail", .outOfScope)
        case -5:
            // Daemon refused the bookmark. For a SystemGroup
            // target this is the channel's scope, not a signing
            // mistake — say so instead of prescribing reinstall.
            return make(
                "files.error.refused", refusedExplanation,
                .outOfScope)
        case -6:
            return make(
                "files.error.timeout", "files.error.retry_later",
                .transientDaemon)
        case -7:
            return make(
                "files.error.no_inode",
                "files.error.outside.detail", .outOfScope)
        case -8:
            return make(
                "files.error.consume", "files.error.retry_later",
                .transientDaemon)
        case -10:
            return make(
                "files.error.backoff",
                "files.error.backoff.detail", .transientDaemon)
        default:
            return make("files.error.generic", "", .filesystem)
        }
    }

    /// Whether the certificate Bundle ID hint may appear on a
    /// single-directory page: only when the target is not a
    /// SystemGroup extra and the Home banner round hard-refused
    /// every core area (`.notGranted`). A partial/granted/
    /// unverified banner, or no banner verdict yet, never earns
    /// the reinstall prescription.
    static func showsBundleIDHint(
        target: FileLocationAccess,
        bannerState: PrivilegedAccessModel.State?,
        currentFailureIsHardRefusal: Bool
    ) -> Bool {
        if case .systemGroup = target { return false }
        // The current directory's own failure must also be a
        // hard refusal: a stale all-denied banner cache must
        // not prescribe reinstall over a missing directory
        // or a transient backoff on this page.
        guard currentFailureIsHardRefusal else { return false }
        guard case .notGranted = bannerState else { return false }
        return true
    }

    private static func localized(_ key: String) -> String {
        NSLocalizedString(key, comment: "")
    }
}
