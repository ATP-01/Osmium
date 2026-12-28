import Foundation

/// Per-capability compatibility verdict for this device
/// (0.3.9). Replaces the blanket orange "check device
/// compatibility" on every caution item:
///
/// - `compatible`: known to work on this model/OS — no mark;
/// - `unsupported`: hardware/OS facts say the real feature
///   cannot work here;
/// - `unknown`: genuinely unverified on this model/OS.
/// Unsupported/unknown stay fully operable (Yuhao 0.3.9):
/// the UI shows only a small red exclamation mark, and
/// tapping it explains the reason / what is unknown. No
/// hiding, no greying out, no orange paragraph.
///
/// Evidence base: upstream GestaltX/Samae/Facet ship the same
/// caution flags with no per-device gating (detail text only),
/// so the matrix keys off hardware facts (panel, port, SoC)
/// and the iOS major the key appeared in. Baseline device:
/// iPhone 13 Pro (iPhone14,2) on iOS 27.3.1.
public enum GestaltCompatibility: Equatable, Sendable {
    case compatible(noteKey: String?)
    case unsupported(reasonKey: String)
    case unknown(reasonKey: String)

    public var noteKey: String? {
        switch self {
        case .compatible(let noteKey): return noteKey
        case .unsupported(let reasonKey): return reasonKey
        case .unknown(let reasonKey): return reasonKey
        }
    }

    public var isUnsupported: Bool {
        if case .unsupported = self { return true }
        return false
    }

    public var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

public enum GestaltCompatibilityMatrix {
    /// Verdict for one capability descriptor on a device.
    /// Non-caution items the matrix has no hardware fact about
    /// are `compatible(nil)` — no note, as before.
    /// (major, minor) of an "iPhone14,2"-style identifier,
    /// nil for iPad/unknown. Hardware facts (LTPO panel,
    /// DisplayPort) split Pro from non-Pro within one
    /// identifier major, so major alone misjudges the
    /// iPhone 15/16 non-Pro, 16e and every iPad.
    static func iphoneModel(
        _ machine: String
    ) -> (major: Int, minor: Int)? {
        guard machine.hasPrefix("iPhone") else { return nil }
        let parts = machine.dropFirst("iPhone".count)
            .split(separator: ",")
        guard parts.count == 2,
              let major = Int(parts[0]),
              let minor = Int(parts[1])
        else { return nil }
        return (major, minor)
    }

    /// 1 Hz LTPO Always-On panel: iPhone 14/15/16 Pro
    /// (15,2/3 · 16,1/2 · 17,1/2) and the whole iPhone 17
    /// family (18,x, incl. Air). Non-Pro 15 (15,4/5), 16 /
    /// 16 Plus / 16e (17,3/4/5) and all iPads have no such
    /// panel. Future identifiers are unknown, not assumed.
    static func alwaysOnPanel(
        machine: String
    ) -> Bool? {
        if machine.hasPrefix("iPad") { return false }
        guard let model = iphoneModel(machine) else {
            return nil
        }
        switch model.major {
        case ..<15:
            return false
        case 15:
            return model.minor <= 3
        case 16:
            return true
        case 17:
            return model.minor <= 2
        case 18:
            return true
        default:
            return nil
        }
    }

    /// USB-C DisplayPort alt-mode: every USB-C iPhone
    /// (15 family 15,4/5 included — USB 2 data, but video
    /// out works) except iPhone 16e (17,5), which has no
    /// video output. Lightning models have no path — that
    /// includes the 14 Pro pair (15,2/3), whose identifier
    /// major overlaps the USB-C 15 family (gate stage 2).
    /// iPad splits by port generation, so it stays unknown.
    static func displayPortHardware(
        machine: String
    ) -> Bool? {
        guard let model = iphoneModel(machine) else {
            return nil
        }
        if model.major < 15 { return false }
        if model.major == 15 && model.minor <= 3 {
            return false
        }
        if model.major == 17 && model.minor == 5 {
            return false
        }
        if model.major > 18 { return nil }
        return true
    }

    public static func verdict(
        capabilityID: String,
        environment: DeviceEnvironment
    ) -> GestaltCompatibility {
        let machine = environment.machineIdentifier
        let iphoneMajor = environment.iPhoneMajor
        switch capabilityID {
        case "aod", "aodVibrancy", "aodHighLuminance",
             "aodFlipbook", "aodFlipbookCount":
            // Always-On and its sub-flags need the 1 Hz LTPO
            // panel. The 13 Pro panel bottoms out at 10 Hz:
            // the flag can be set (burn-in/power note stays
            // in the UI) but true AOD behaviour is not
            // available.
            switch alwaysOnPanel(machine: machine) {
            case .some(false):
                return .unsupported(
                    reasonKey: "tweaks.gestalt.compat.aod_panel")
            case .none:
                return .unknown(
                    reasonKey:
                        "tweaks.gestalt.compat.unknown_device")
            case .some(true):
                break
            }
            if capabilityID == "aodFlipbookCount" {
                return .unknown(
                    reasonKey: "tweaks.gestalt.compat.flipbook_count")
            }
            // A panel that can do true AOD still carries the
            // power/burn-in cost the old caution line showed;
            // compatible must not silently drop it (gate
            // stage 2). Sub-flags keep no note.
            if capabilityID == "aod" {
                return .compatible(
                    noteKey: "tweaks.gestalt.burn_in")
            }
            return .compatible(noteKey: nil)
        case "pwm":
            // Panel behaviour is not documented per model
            // upstream; effect on this panel is unverified.
            return .unknown(
                reasonKey: "tweaks.gestalt.compat.pwm_panel")
        case "displayPort":
            switch displayPortHardware(machine: machine) {
            case .some(true):
                return .compatible(noteKey: nil)
            case .some(false):
                return .unsupported(
                    reasonKey:
                        "tweaks.gestalt.compat.displayport_port")
            case .none:
                return .unknown(
                    reasonKey:
                        "tweaks.gestalt.compat.unknown_device")
            }
        case "stageManager":
            // Enhanced multitasking is an iPad feature; on
            // iPhone the exposed layout/effect is unverified.
            if machine.hasPrefix("iPad") {
                return .unknown(
                    reasonKey: "tweaks.gestalt.compat.stage_manager_ipad")
            }
            return .unknown(
                reasonKey: "tweaks.gestalt.compat.stage_manager_iphone")
        case "alwaysListeningSiri":
            // Always-listening Hey Siri hardware predates
            // Apple Intelligence by years (low-power voice
            // trigger since iPhone 6s), so the A17 Pro gate
            // below must not mark it unsupported on e.g. a
            // 13 Pro; what this flag changes here is simply
            // unverified (gate stage 2).
            return .unknown(
                reasonKey:
                    "tweaks.gestalt.compat.always_listening_siri")
        case "liquidGlass":
            // Descriptor detail is explicit: the low-power
            // Liquid Glass rendering capability exists on
            // iOS 26 and later only (gate stage 4); the
            // matrix default called it compatible on every
            // older OS the app still installs on.
            if environment.osMajor < 26 {
                return .unsupported(
                    reasonKey: "tweaks.gestalt.compat.needs_ios26")
            }
            return .compatible(noteKey: nil)
        case "ai", "siriAIMode", "audioIntelligence",
             "personalTranslator", "photosCleanUp",
             "handwritingSynthesis":
            // Apple Intelligence-class features (the "ai"
            // master capability included) need A17 Pro
            // (iPhone16,1/2) or newer silicon; advertising
            // the capability on A15/A16 cannot run the
            // models. Identifier major >= 16 is exactly
            // A17 Pro / A18-class and later.
            // OS floors differ per capability (gate stage
            // 6): the "ai" generative-models flag and Photos
            // Clean Up shipped with Apple Intelligence in
            // iOS 18, so the shared iOS 26 gate falsely
            // marked them unsupported on iOS 18-25 hardware
            // that runs them. audioIntelligence is an iOS 27
            // capability per its descriptor; the rest of the
            // group is iOS 26-class.
            let osFloor: Int
            switch capabilityID {
            case "ai", "photosCleanUp":
                osFloor = 18
            case "audioIntelligence":
                osFloor = 27
            default:
                osFloor = 26
            }
            if environment.osMajor < osFloor {
                return .unsupported(
                    reasonKey:
                        "tweaks.gestalt.compat.needs_ios\(osFloor)")
            }
            if let iphoneMajor, iphoneMajor >= 16 {
                return .compatible(noteKey: nil)
            }
            if iphoneMajor != nil {
                return .unsupported(
                    reasonKey: "tweaks.gestalt.compat.ai_hardware")
            }
            return .unknown(
                reasonKey: "tweaks.gestalt.compat.unknown_device")
        case "siriOnDevice":
            // On-device Siri understanding predates Apple
            // Intelligence, but flipping the capability type
            // on this model is unverified upstream.
            return .unknown(
                reasonKey: "tweaks.gestalt.compat.siri_on_device")
        case "internal", "storage", "srd", "internalSettings":
            // Pure software flags: they take effect on any
            // model. The risk is side effects, not
            // compatibility, so the note is grey and specific
            // (rendered as a caption by the module view).
            // Per-item subtitle in the module view instead
            // of a repeated standalone note (0.3.10).
            return .compatible(noteKey: nil)
        default:
            return .compatible(noteKey: nil)
        }
    }

    /// Human-readable `SupportedDeviceFamilies` value
    /// (iPad app compatibility): `[1]` iPhone only,
    /// `[1, 2]` iPhone + iPad. Returns `nil` for values that
    /// are not a plain family array, so the caller falls back
    /// to the raw rendering instead of guessing.
    public static func deviceFamiliesText(
        _ value: PlistTypedValue
    ) -> String? {
        guard value.kind == .array,
              let raw = try? value.decodeRaw(),
              let families = raw as? [Any]
        else { return nil }
        var names: [String] = []
        for family in families {
            guard let number = family as? NSNumber,
                  PlistValueKind.detect(number) == .integer
            else { return nil }
            let name: String
            switch number.intValue {
            case 1: name = "iPhone"
            case 2: name = "iPad"
            default: return nil
            }
            if !names.contains(name) { names.append(name) }
        }
        guard !names.isEmpty else { return nil }
        return names.joined(separator: " + ")
    }
}
