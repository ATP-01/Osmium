// SPDX-License-Identifier: GPL-3.0-only
// Derived in part from WQ Files (WQTheme.m, WQThemeNaming.h).
import CryptoKit
import Foundation

public enum ThemeSelection {
    public static let defaultID = "default"
    public static let customColorID = "color"
    public static let reservedIdentifiers: Set<String> = [defaultID, customColorID]
}

public struct ThemeColor: Sendable, Hashable, Codable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8
    public let alpha: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8 = 255) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// Parses `#RRGGBB` or `#RRGGBBAA` (strict ASCII hex digits, optional outer whitespace).
    public init?(hexString: String) {
        let trimmed = hexString.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("#") else { return nil }
        let hex = String(trimmed.dropFirst())
        guard hex.count == 6 || hex.count == 8 else { return nil }
        guard hex.unicodeScalars.allSatisfy({ scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x46)
                || (scalar.value >= 0x61 && scalar.value <= 0x66)
        }) else {
            return nil
        }
        guard let parsed = UInt32(hex, radix: 16) else { return nil }
        let rgba: UInt32 = hex.count == 6 ? ((parsed << 8) | 0xFF) : parsed
        self.red = UInt8((rgba >> 24) & 0xFF)
        self.green = UInt8((rgba >> 16) & 0xFF)
        self.blue = UInt8((rgba >> 8) & 0xFF)
        self.alpha = UInt8(rgba & 0xFF)
    }

    public var hexString: String {
        if alpha == 255 {
            return String(format: "#%02X%02X%02X", red, green, blue)
        }
        return String(format: "#%02X%02X%02X%02X", red, green, blue, alpha)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let color = ThemeColor(hexString: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid theme color hex string: \(raw)"
            )
        }
        self = color
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hexString)
    }
}

public struct ThemeAppearance: Codable, Sendable, Hashable {
    public let baseTop: ThemeColor
    public let baseBottom: ThemeColor
    public let glows: [ThemeColor]
    public let accent: ThemeColor?
    public let card: ThemeColor?
    public let plain: ThemeColor?

    public init(
        baseTop: ThemeColor,
        baseBottom: ThemeColor,
        glows: [ThemeColor] = [],
        accent: ThemeColor? = nil,
        card: ThemeColor? = nil,
        plain: ThemeColor? = nil
    ) {
        self.baseTop = baseTop
        self.baseBottom = baseBottom
        self.glows = glows
        self.accent = accent
        self.card = card
        self.plain = plain
    }
}

public enum ThemeCardStyle: String, Codable, Sendable, Hashable {
    case standard
    case vivid
}

public struct ThemeTileGradient: Codable, Sendable, Hashable {
    public let top: ThemeColor
    public let bottom: ThemeColor

    public init(top: ThemeColor, bottom: ThemeColor) {
        self.top = top
        self.bottom = bottom
    }
}

public struct ThemeResourceDigest: Codable, Sendable, Hashable {
    public let algorithm: String
    public let rawPayloadSHA256: String
    public let canonicalJSONSHA256: String
    public let byteCount: Int
    public let sectionDigests: [String: String]

    public init(
        algorithm: String = "sha256",
        rawPayloadSHA256: String,
        canonicalJSONSHA256: String,
        byteCount: Int,
        sectionDigests: [String: String]
    ) {
        self.algorithm = algorithm
        self.rawPayloadSHA256 = rawPayloadSHA256
        self.canonicalJSONSHA256 = canonicalJSONSHA256
        self.byteCount = byteCount
        self.sectionDigests = sectionDigests
    }
}

public struct ThemePackage: Codable, Sendable, Hashable, Identifiable {
    public var id: String { identifier }
    public let identifier: String
    public let name: String
    public let author: String?
    public let builtIn: Bool
    public let cardStyle: ThemeCardStyle
    public let dark: ThemeAppearance
    public let light: ThemeAppearance
    public let hasExplicitDark: Bool
    public let hasExplicitLight: Bool
    public let tiles: [String: ThemeTileGradient]
    public let digest: ThemeResourceDigest

    public var vividCards: Bool {
        cardStyle == .vivid
    }

    public init(
        identifier: String,
        name: String,
        author: String?,
        builtIn: Bool,
        cardStyle: ThemeCardStyle,
        dark: ThemeAppearance,
        light: ThemeAppearance,
        hasExplicitDark: Bool = true,
        hasExplicitLight: Bool = true,
        tiles: [String: ThemeTileGradient],
        digest: ThemeResourceDigest
    ) {
        self.identifier = identifier
        self.name = name
        self.author = author
        self.builtIn = builtIn
        self.cardStyle = cardStyle
        self.dark = dark
        self.light = light
        self.hasExplicitDark = hasExplicitDark
        self.hasExplicitLight = hasExplicitLight
        self.tiles = tiles
        self.digest = digest
    }

    public func appearance(dark isDark: Bool) -> ThemeAppearance {
        isDark ? dark : light
    }

    public func tileColors(for tone: String) -> ThemeTileGradient? {
        let key = tone.lowercased()
        return tiles[key] ?? tiles["all"]
    }
}

public struct ThemeInstallReceipt: Codable, Sendable, Hashable {
    public let theme: ThemePackage
    public let replacedPreviousIdentifier: String?
    public let previousActiveThemeID: String
    public let backupSnapshotID: UUID?
    public let installedFilePath: String

    public init(
        theme: ThemePackage,
        replacedPreviousIdentifier: String?,
        previousActiveThemeID: String,
        backupSnapshotID: UUID?,
        installedFilePath: String
    ) {
        self.theme = theme
        self.replacedPreviousIdentifier = replacedPreviousIdentifier
        self.previousActiveThemeID = previousActiveThemeID
        self.backupSnapshotID = backupSnapshotID
        self.installedFilePath = installedFilePath
    }
}

public struct ThemeRestoreReceipt: Codable, Sendable, Hashable {
    public let activeThemeID: String
    public let restoredTheme: ThemePackage?
    public let removedImportedIdentifier: String?
    public let fellBackToBuiltIn: Bool

    public init(
        activeThemeID: String,
        restoredTheme: ThemePackage?,
        removedImportedIdentifier: String?,
        fellBackToBuiltIn: Bool
    ) {
        self.activeThemeID = activeThemeID
        self.restoredTheme = restoredTheme
        self.removedImportedIdentifier = removedImportedIdentifier
        self.fellBackToBuiltIn = fellBackToBuiltIn
    }
}

public enum ThemeNaming {
    /// Mirrors WQThemeIdentifierForName: keeps letters and digits of any script
    /// (lowercased), collapses runs of non-alphanumerics into "-", appends "-theme"
    /// if the result matches a reserved built-in identifier, and falls back to "theme".
    public static func identifier(
        for name: String,
        reserved: Set<String> = ThemeSelection.reservedIdentifiers
    ) -> String {
        let lowercased = name.lowercased()
        let keep = CharacterSet.alphanumerics
        var identifier = ""
        var gap = false

        for character in lowercased {
            let scalars = character.unicodeScalars
            let isAlphanumeric = !scalars.isEmpty && scalars.allSatisfy { keep.contains($0) }
            if isAlphanumeric {
                if gap && !identifier.isEmpty {
                    identifier.append("-")
                }
                identifier.append(character)
                gap = false
            } else {
                gap = true
            }
        }

        if reserved.contains(identifier) {
            identifier.append("-theme")
        }
        return identifier.isEmpty ? "theme" : identifier
    }

    /// Mirrors WQThemeInstallIdentifier: replaces an already installed theme with the exact
    /// same display name (preserving its identifier); otherwise avoids collisions via "-2", "-3", ...
    public static func installIdentifier(
        name: String,
        baseIdentifier: String,
        installedNamesByID: [String: String]
    ) -> String {
        for existingID in installedNamesByID.keys.sorted() {
            if installedNamesByID[existingID] == name {
                return existingID
            }
        }
        var candidate = baseIdentifier
        var suffix = 2
        while installedNamesByID[candidate] != nil {
            candidate = "\(baseIdentifier)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    /// Produces a safe `.wqtheme` export filename (trimmed, <= 40 characters, `/` replaced by `-`).
    public static func exportFileName(for rawName: String, fallbackName: String = "My Theme") -> String {
        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            name = fallbackName
        }
        if name.count > ThemePackageParser.maxNameLength {
            name = String(name.prefix(ThemePackageParser.maxNameLength))
        }
        let sanitized = name.replacingOccurrences(of: "/", with: "-")
        return sanitized + ".wqtheme"
    }
}

public enum ThemePackageParser {
    public static let maxByteLimit = 64 * 1024
    public static let maxNameLength = 40
    public static let maxAuthorLength = 60
    public static let maxGlowCount = 4

    public static func parse(
        _ data: Data,
        identifierOverride: String? = nil,
        builtIn: Bool = false
    ) throws -> ThemePackage {
        guard data.count <= maxByteLimit else {
            throw ThemePackageError.payloadTooLarge(bytes: data.count, limit: maxByteLimit)
        }
        guard !data.isEmpty else {
            throw ThemePackageError.invalidJSON("Empty payload.")
        }

        let rootValue: ConfigJSONValue
        do {
            rootValue = try JSONDecoder().decode(ConfigJSONValue.self, from: data)
        } catch {
            throw ThemePackageError.invalidJSON(error.localizedDescription)
        }

        guard case .object(let dict) = rootValue else {
            throw ThemePackageError.rootNotObject
        }

        let rawName: String
        if case .string(let value) = dict["name"] {
            rawName = value.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            rawName = ""
        }
        guard (1...maxNameLength).contains(rawName.count) else {
            throw ThemePackageError.invalidName("Name must be 1 to \(maxNameLength) characters.")
        }

        var author: String?
        if case .string(let rawAuthor) = dict["author"] {
            let truncated = rawAuthor.count > maxAuthorLength
                ? String(rawAuthor.prefix(maxAuthorLength))
                : rawAuthor
            author = truncated.isEmpty ? nil : truncated
        }

        let explicitDark: ThemeAppearance?
        if let rawDark = dict["dark"] {
            explicitDark = try parseAppearance(rawDark, which: "dark")
        } else {
            explicitDark = nil
        }

        let explicitLight: ThemeAppearance?
        if let rawLight = dict["light"] {
            explicitLight = try parseAppearance(rawLight, which: "light")
        } else {
            explicitLight = nil
        }

        guard explicitDark != nil || explicitLight != nil else {
            throw ThemePackageError.missingAppearance
        }

        let resolvedDark = explicitDark ?? explicitLight!
        let resolvedLight = explicitLight ?? explicitDark!

        var tiles: [String: ThemeTileGradient] = [:]
        if let rawTiles = dict["tiles"] {
            guard case .object(let tileDict) = rawTiles else {
                throw ThemePackageError.invalidTiles("Must be a JSON object.")
            }
            for (tone, value) in tileDict {
                let stops: [ConfigJSONValue]
                switch value {
                case .array(let array):
                    stops = array
                default:
                    stops = [value]
                }
                guard (1...2).contains(stops.count) else {
                    throw ThemePackageError.invalidTiles("Tile \"\(tone)\" must have 1 or 2 color stops.")
                }
                let top = try parseColor(stops[0], context: "tiles.\(tone)")
                let bottom = try parseColor(stops[stops.count - 1], context: "tiles.\(tone)")
                tiles[tone.lowercased()] = ThemeTileGradient(top: top, bottom: bottom)
            }
        }

        let cardStyle: ThemeCardStyle
        if case .string(let rawStyle) = dict["cardStyle"], rawStyle == "vivid" {
            cardStyle = .vivid
        } else {
            cardStyle = .standard
        }

        let identifier = identifierOverride ?? ThemeNaming.identifier(for: rawName)
        let canonicalBytes = try encodeCanonicalJSON(
            name: rawName,
            author: author,
            cardStyle: cardStyle,
            dark: resolvedDark,
            light: resolvedLight,
            tiles: tiles
        )
        let digest = try buildDigest(
            rawPayload: data,
            canonicalJSON: canonicalBytes,
            dark: resolvedDark,
            light: resolvedLight,
            tiles: tiles
        )

        return ThemePackage(
            identifier: identifier,
            name: rawName,
            author: author,
            builtIn: builtIn,
            cardStyle: cardStyle,
            dark: resolvedDark,
            light: resolvedLight,
            hasExplicitDark: explicitDark != nil,
            hasExplicitLight: explicitLight != nil,
            tiles: tiles,
            digest: digest
        )
    }

    public static func encode(_ theme: ThemePackage, overrideName: String? = nil) throws -> Data {
        let finalName: String
        if let overrideName {
            let trimmed = overrideName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...maxNameLength).contains(trimmed.count) else {
                throw ThemePackageError.invalidName("Name must be 1 to \(maxNameLength) characters.")
            }
            finalName = trimmed
        } else {
            finalName = theme.name
        }

        let data = try encodeCanonicalJSON(
            name: finalName,
            author: theme.author,
            cardStyle: theme.cardStyle,
            dark: theme.dark,
            light: theme.light,
            tiles: theme.tiles
        )
        guard data.count <= maxByteLimit else {
            throw ThemePackageError.payloadTooLarge(bytes: data.count, limit: maxByteLimit)
        }
        return data
    }

    public static func verifyDigest(of data: Data, against expected: ThemeResourceDigest) throws -> ThemePackage {
        let actualRawSHA = sha256Hex(data)
        guard actualRawSHA == expected.rawPayloadSHA256 else {
            throw ThemePackageError.invalidResourceDigest(
                expected: expected.rawPayloadSHA256,
                actual: actualRawSHA
            )
        }
        let parsed = try parse(data)
        guard parsed.digest.canonicalJSONSHA256 == expected.canonicalJSONSHA256 else {
            throw ThemePackageError.invalidResourceDigest(
                expected: expected.canonicalJSONSHA256,
                actual: parsed.digest.canonicalJSONSHA256
            )
        }
        return parsed
    }

    private static func parseAppearance(_ raw: ConfigJSONValue, which: String) throws -> ThemeAppearance {
        guard case .object(let dict) = raw else {
            throw ThemePackageError.invalidAppearance(which: which, reason: "Must be a JSON object.")
        }

        let backgroundStops: [ConfigJSONValue]
        if let rawBackground = dict["background"] {
            switch rawBackground {
            case .array(let array):
                backgroundStops = array
            default:
                backgroundStops = [rawBackground]
            }
        } else {
            backgroundStops = []
        }

        guard (1...2).contains(backgroundStops.count) else {
            throw ThemePackageError.invalidAppearance(
                which: which,
                reason: "Background must contain one or two colors."
            )
        }

        let baseTop = try parseColor(backgroundStops[0], context: "\(which).background[0]")
        let baseBottom = try parseColor(
            backgroundStops[backgroundStops.count - 1],
            context: "\(which).background[\(backgroundStops.count - 1)]"
        )

        var glows: [ThemeColor] = []
        if let rawGlows = dict["glows"] {
            guard case .array(let glowValues) = rawGlows, glowValues.count <= maxGlowCount else {
                throw ThemePackageError.invalidAppearance(
                    which: which,
                    reason: "Glows must be an array of up to \(maxGlowCount) colors."
                )
            }
            for (index, item) in glowValues.enumerated() {
                glows.append(try parseColor(item, context: "\(which).glows[\(index)]"))
            }
        }

        let accent: ThemeColor? = try dict["accent"].map { try parseColor($0, context: "\(which).accent") }
        let card: ThemeColor? = try dict["card"].map { try parseColor($0, context: "\(which).card") }
        let plain: ThemeColor? = try dict["plain"].map { try parseColor($0, context: "\(which).plain") }

        return ThemeAppearance(
            baseTop: baseTop,
            baseBottom: baseBottom,
            glows: glows,
            accent: accent,
            card: card,
            plain: plain
        )
    }

    private static func parseColor(_ raw: ConfigJSONValue, context: String) throws -> ThemeColor {
        guard case .string(let text) = raw else {
            throw ThemePackageError.invalidColor(context: context, rawValue: raw.debugDescription)
        }
        guard let color = ThemeColor(hexString: text) else {
            throw ThemePackageError.invalidColor(context: context, rawValue: text)
        }
        return color
    }

    private static func encodeCanonicalJSON(
        name: String,
        author: String?,
        cardStyle: ThemeCardStyle,
        dark: ThemeAppearance,
        light: ThemeAppearance,
        tiles: [String: ThemeTileGradient]
    ) throws -> Data {
        var root: [String: ConfigJSONValue] = [
            "name": .string(name),
            "dark": encodeAppearance(dark),
            "light": encodeAppearance(light)
        ]
        if let author {
            root["author"] = .string(author)
        }
        if cardStyle == .vivid {
            root["cardStyle"] = .string("vivid")
        }
        if !tiles.isEmpty {
            var encodedTiles: [String: ConfigJSONValue] = [:]
            for (tone, gradient) in tiles {
                encodedTiles[tone] = .array([
                    .string(gradient.top.hexString),
                    .string(gradient.bottom.hexString)
                ])
            }
            root["tiles"] = .object(encodedTiles)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(ConfigJSONValue.object(root))
    }

    private static func encodeAppearance(_ appearance: ThemeAppearance) -> ConfigJSONValue {
        var object: [String: ConfigJSONValue] = [
            "background": .array([
                .string(appearance.baseTop.hexString),
                .string(appearance.baseBottom.hexString)
            ]),
            "glows": .array(appearance.glows.map { .string($0.hexString) })
        ]
        if let accent = appearance.accent {
            object["accent"] = .string(accent.hexString)
        }
        if let card = appearance.card {
            object["card"] = .string(card.hexString)
        }
        if let plain = appearance.plain {
            object["plain"] = .string(plain.hexString)
        }
        return .object(object)
    }

    private static func buildDigest(
        rawPayload: Data,
        canonicalJSON: Data,
        dark: ThemeAppearance,
        light: ThemeAppearance,
        tiles: [String: ThemeTileGradient]
    ) throws -> ThemeResourceDigest {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let darkData = try encoder.encode(encodeAppearance(dark))
        let lightData = try encoder.encode(encodeAppearance(light))
        var tileObj: [String: ConfigJSONValue] = [:]
        for (tone, gradient) in tiles {
            tileObj[tone] = .array([.string(gradient.top.hexString), .string(gradient.bottom.hexString)])
        }
        let tilesData = try encoder.encode(ConfigJSONValue.object(tileObj))

        return ThemeResourceDigest(
            algorithm: "sha256",
            rawPayloadSHA256: sha256Hex(rawPayload),
            canonicalJSONSHA256: sha256Hex(canonicalJSON),
            byteCount: rawPayload.count,
            sectionDigests: [
                "appearance.dark": sha256Hex(darkData),
                "appearance.light": sha256Hex(lightData),
                "tiles": sha256Hex(tilesData)
            ]
        )
    }

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
