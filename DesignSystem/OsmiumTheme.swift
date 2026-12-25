import SwiftUI

public enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    public var titleKey: LocalizedStringKey {
        switch self {
        case .system: return "settings.appearance.system"
        case .light: return "settings.appearance.light"
        case .dark: return "settings.appearance.dark"
        }
    }
}

public enum StatusTone: Sendable {
    case neutral
    case accent
    case positive
    case warning
    case critical

    public var foregroundColor: Color {
        switch self {
        case .neutral: return .secondary
        case .accent: return .accentColor
        case .positive: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }

    public var backgroundColor: Color {
        foregroundColor.opacity(0.14)
    }
}

public enum HashFormatter {
    public static func short(_ hash: String?) -> String {
        guard let hash, !hash.isEmpty else {
            return NSLocalizedString("common.absent", comment: "")
        }
        return String(hash.prefix(12))
    }
}

public enum ByteFormatter {
    public static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
