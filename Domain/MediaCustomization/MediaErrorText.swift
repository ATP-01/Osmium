// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Renders engine errors as clear localized text while preserving the real cause.
/// Never replaces an engine failure with a generic or success-looking message.
public enum MediaErrorText {
    public static func describe(_ error: Error) -> String {
        switch error {
        case let media as MediaCustomizationError:
            return describe(media)
        case let access as MediaAccessError:
            return access.errorDescription ?? String(describing: access)
        default:
            return error.localizedDescription
        }
    }

    public static func describe(_ error: MediaCustomizationError) -> String {
        switch error {
        case .invalidIdentifier(let value):
            return format("media.error.invalid_identifier", value)
        case .invalidPath(let value):
            return format("media.error.invalid_path", value)
        case .invalidFileName(let value):
            return format("media.error.invalid_file_name", value)
        case .fileChanged(let value):
            return format("media.error.file_changed", value)
        case .fileAlreadyExists(let value):
            return format("media.error.file_already_exists", value)
        case .fileNotFound(let value):
            return format("media.error.file_not_found", value)
        case .audioLimitsExceeded(let detail):
            return format("media.error.audio_limits", detail)
        case .unsupportedAudioFormat(let value):
            return format("media.error.unsupported_audio_format", value)
        case .unsupportedAudioConversion(let source, let target):
            return format2("media.error.unsupported_audio_conversion", source, target)
        case .audioDecodingFailed(let detail):
            return format("media.error.audio_decoding_failed", detail)
        case .noOriginalBackup(let value):
            return format("media.error.no_original_backup", value)
        case .backupInvalid(let detail):
            return format("media.error.backup_invalid", detail)
        case .notAnAddedSound(let value):
            return format("media.error.not_an_added_sound", value)
        case .toneFilesLocked:
            return localized("media.error.tone_files_locked")
        case .noModifiableTones:
            return localized("media.error.no_modifiable_tones")
        case .invalidImage(let detail):
            return format("media.error.invalid_image", detail)
        case .noLaunchArtworkFound:
            return localized("media.error.no_launch_artwork")
        case .artworkLimitsExceeded(let detail):
            return format("media.error.artwork_limits", detail)
        case .keypadUnavailable(let detail):
            return format("media.error.keypad_unavailable", detail)
        case .keypadInvalidImages:
            return localized("media.error.keypad_invalid_images")
        case .keypadLimitsExceeded:
            return localized("media.error.keypad_limits")
        case .keypadChanged(let value):
            return format("media.error.keypad_changed", value)
        case .keypadNoBackup:
            return localized("media.error.keypad_no_backup")
        case .keypadBackupFailed(let detail):
            return format("media.error.keypad_backup_failed", detail)
        case .keypadVerificationFailed(let value):
            return format("media.error.keypad_verification_failed", value)
        case .keypadTransactionFailed(let path, let cause, let failures):
            let recovery = failures.isEmpty
                ? localized("media.error.keypad_recovered_all")
                : format("media.error.keypad_rollback_failed", failures.joined(separator: ", "))
            return format2("media.error.keypad_transaction_failed", "\(path)：\(cause)", recovery)
        case .dialerNoKeysSelected:
            return localized("media.error.dialer_no_keys")
        case .captureStopped:
            return localized("media.error.capture_stopped")
        case .captureImportInvalid(let detail):
            return format("media.error.capture_import_invalid", detail)
        case .assetBlockedForRecovery(let assetID, let transactionID):
            return format2("media.error.asset_blocked", assetID, transactionID.uuidString)
        case .verificationFailed(let path, let detail):
            return format2("media.error.verification_failed", path, detail)
        case .rollbackFailed(let path, let cause, let rollbackError):
            return format3("media.error.rollback_failed", path, cause, rollbackError)
        case .ioFailed(let detail):
            return format("media.error.io_failed", detail)
        }
    }

    private static func localized(_ key: String) -> String {
        NSLocalizedString(key, comment: "")
    }

    private static func format(_ key: String, _ value: String) -> String {
        String(format: NSLocalizedString(key, comment: ""), value)
    }

    private static func format2(_ key: String, _ first: String, _ second: String) -> String {
        String(format: NSLocalizedString(key, comment: ""), first, second)
    }

    private static func format3(_ key: String, _ first: String, _ second: String, _ third: String) -> String {
        String(format: NSLocalizedString(key, comment: ""), first, second, third)
    }
}
