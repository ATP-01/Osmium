// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (LiquidGlassTool.swift).
import Foundation

public enum GlassSwitchGroup: String, CaseIterable, Codable, Sendable, Hashable {
    case specular
    case surface
    case app
}

public struct GlassSwitchDescriptor: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let key: String
    public let group: GlassSwitchGroup
    public let companionKeys: [String]
    public let title: String
    public let detail: String
    public let warning: String?

    public var id: String { key }

    public init(
        key: String,
        group: GlassSwitchGroup,
        companionKeys: [String] = [],
        title: String,
        detail: String,
        warning: String? = nil
    ) {
        self.key = key
        self.group = group
        self.companionKeys = companionKeys
        self.title = title
        self.detail = detail
        self.warning = warning
    }
}

public enum GlassPolicyCatalog {
    public static let specularOpacityKey = "UISolariumFloatingContentViewSpecularHighlightOpacity"
    public static let borderOpacityKey = "UISolariumFloatingContentViewUnfocusedBorderOpacity"

    public static let defaultSpecularOpacity: Double = 0.10
    public static let defaultBorderOpacity: Double = 0.05
    public static let specularOpacityStep: Double = 0.02
    public static let borderOpacityStep: Double = 0.01

    public static let specularSwitches: [GlassSwitchDescriptor] = [
        .init(
            key: "SBDisableDockSpecular",
            group: .specular,
            title: "Remove Dock rim highlight only",
            detail: "Strips the bright specular border on the Home Screen Dock while keeping translucent refraction."
        ),
        .init(
            key: "SBDisableFolderSpecular",
            group: .specular,
            title: "Remove folder rim highlight only",
            detail: "Strips the specular highlight rim on Home Screen folders while keeping glass blur."
        ),
        .init(
            key: "SBDisableWidgetSpecular",
            group: .specular,
            title: "Remove widget rim highlight only",
            detail: "Strips the specular highlight rim around Home Screen widgets."
        ),
        .init(
            key: "SBDisableSpecularEverywhere",
            group: .specular,
            companionKeys: ["SBDisableSpecularEverywhereUsingLSSAssertion"],
            title: "Remove specular highlights everywhere",
            detail: "Suppresses Liquid Glass specular shine rims across all SpringBoard surfaces."
        ),
        .init(
            key: "SBExcludeAllClearGlassShadows",
            group: .specular,
            title: "Remove clear glass drop shadows",
            detail: "Removes the dark drop shadows behind clear Liquid Glass elements."
        )
    ]

    public static let surfaceSwitches: [GlassSwitchDescriptor] = [
        .init(
            key: "SBDisableGlassDock",
            group: .surface,
            title: "Disable Liquid Glass Dock",
            detail: "Reverts the Home Screen Dock from Liquid Glass back to the classic frosted blur bar."
        ),
        .init(
            key: "SBUseFlatIconsEverywhere",
            group: .surface,
            title: "Flat Home Screen icons",
            detail: "Disables layered glass sheen on app icons across the Home Screen."
        ),
        .init(
            key: "SBDisallowGlassLockScreen",
            group: .surface,
            title: "Disable glass on Lock Screen",
            detail: "Turns off Liquid Glass styling across Lock Screen controls."
        ),
        .init(
            key: "UISolariumForceFallback",
            group: .surface,
            companionKeys: ["SolariumForceFallback"],
            title: "Frosted gray fallback material",
            detail: "Replaces refractive Liquid Glass surfaces with a solid translucent gray fallback."
        ),
        .init(
            key: "com.apple.SwiftUI.DisableSolarium",
            group: .surface,
            title: "Disable SwiftUI Liquid Glass globally",
            detail: "Reverts SwiftUI controls toward the non-glass appearance.",
            warning: "On iOS 27+, disabling Solarium globally can cause layout glitches in Control Center."
        )
    ]

    public static let appSwitches: [GlassSwitchDescriptor] = [
        .init(
            key: "com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck",
            group: .app,
            title: "Force Liquid Glass on older apps",
            detail: "Skips the SDK linked-on check so apps built with older SDKs get Liquid Glass bars and controls."
        ),
        .init(
            key: "com.apple.SwiftUI.IgnoreSolariumOptOut",
            group: .app,
            title: "Override developer Liquid Glass opt-out",
            detail: "Forces Liquid Glass even in apps whose developers opted out via Info.plist."
        ),
        .init(
            key: "com.apple.SwiftUI.IgnoreSolariumHardwareCheck",
            group: .app,
            title: "Ignore Liquid Glass hardware check",
            detail: "Bypasses device capability gating for SwiftUI Liquid Glass rendering."
        )
    ]

    public static var allSwitches: [GlassSwitchDescriptor] {
        specularSwitches + surfaceSwitches + appSwitches
    }

    public static var allTrackedKeys: Set<String> {
        var keys = Set<String>([specularOpacityKey, borderOpacityKey])
        for item in allSwitches {
            keys.insert(item.key)
            keys.formUnion(item.companionKeys)
        }
        return keys
    }
}

public struct GlassPolicyState: Codable, Sendable, Equatable, Hashable {
    public var toggles: [String: Bool]
    public var customSpecularOpacity: Bool
    public var specularOpacity: Double
    public var customBorderOpacity: Bool
    public var borderOpacity: Double

    public init(
        toggles: [String: Bool] = [:],
        customSpecularOpacity: Bool = false,
        specularOpacity: Double = GlassPolicyCatalog.defaultSpecularOpacity,
        customBorderOpacity: Bool = false,
        borderOpacity: Double = GlassPolicyCatalog.defaultBorderOpacity
    ) {
        self.toggles = toggles
        self.customSpecularOpacity = customSpecularOpacity
        self.specularOpacity = specularOpacity
        self.customBorderOpacity = customBorderOpacity
        self.borderOpacity = borderOpacity
    }

    public func normalizedSpecularOpacity() throws -> Double {
        guard specularOpacity.isFinite, (0.0...1.0).contains(specularOpacity) else {
            throw SystemTweaksError.invalidValue("Specular opacity must be within 0...1.")
        }
        return (specularOpacity * 100).rounded() / 100
    }

    public func normalizedBorderOpacity() throws -> Double {
        guard borderOpacity.isFinite, (0.0...1.0).contains(borderOpacity) else {
            throw SystemTweaksError.invalidValue("Border opacity must be within 0...1.")
        }
        return (borderOpacity * 100).rounded() / 100
    }
}

public protocol GlassPolicyEngineProtocol: Sendable {
    func load() async throws -> GlassPolicyState
    func apply(_ desired: GlassPolicyState, baseline: GlassPolicyState?) async throws -> [PreferenceDomainWriteResult]
    func resetToSystemDefaults() async throws -> [PreferenceDomainWriteResult]
    func restoreOriginal() async throws -> [PreferenceDomainWriteResult]
}
