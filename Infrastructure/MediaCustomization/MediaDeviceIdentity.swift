// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Stable per-installation device identifier used by the media engines to bind
/// journals, backups, and the captured-sound cache to one device.
public enum MediaDeviceIdentity {
    public static let fileName = "media-device-id.txt"

    /// Reads the persisted identifier, creating it on first launch.
    public static func resolve(in stateDirectory: URL) -> String {
        let url = stateDirectory.appendingPathComponent(fileName, isDirectory: false)
        if let data = try? Data(contentsOf: url),
           let existing = String(data: data, encoding: .utf8)?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty {
            return existing
        }

        let generated = UUID().uuidString
        let fm = FileManager()
        try? fm.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try? Data(generated.utf8).write(to: url, options: .atomic)
        return generated
    }
}
