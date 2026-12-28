// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (GestaltDocument.swift, MobileGestaltCacheLayout.swift,
// DeviceCacheOptions.swift, DevicePlistIdentity.swift, DeviceBoundPlist.swift,
// GXMobileGestaltImage.m, GXDeviceIdentity.m) — Copyright (C) 2026 huamidev (GPL-3.0-only).
import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import MachO
import Security

public struct GestaltDocument: @unchecked Sendable {
    public private(set) var root: [String: Any]

    public var extra: [String: Any] {
        root["CacheExtra"] as? [String: Any] ?? [:]
    }

    public var cacheUUID: String? {
        root["CacheUUID"] as? String
    }

    public var cacheVersion: String? {
        root["CacheVersion"] as? String
    }

    public var cacheData: Data? {
        root["CacheData"] as? Data
    }

    public var generation: GestaltCacheGeneration {
        GestaltCacheGeneration(
            cacheUUID: cacheUUID,
            cacheVersion: cacheVersion,
            cacheDataByteCount: cacheData?.count
        )
    }

    public var artwork: [String: Any] {
        extra[GestaltKeys.artwork] as? [String: Any] ?? [:]
    }

    public var canEditArtwork: Bool {
        extra[GestaltKeys.artwork] == nil || extra[GestaltKeys.artwork] is [String: Any]
    }

    public init(data: Data) throws {
        let obj: Any
        do {
            obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw SystemTweaksError.invalidPlist("Failed to decode MobileGestalt plist: \(error.localizedDescription)")
        }
        guard let root = obj as? [String: Any], root["CacheExtra"] is [String: Any] else {
            throw SystemTweaksError.invalidPlist("MobileGestalt plist must contain a CacheExtra dictionary.")
        }
        self.root = root
    }

    public init(root: [String: Any]) throws {
        guard root["CacheExtra"] is [String: Any] else {
            throw SystemTweaksError.invalidPlist("MobileGestalt plist must contain a CacheExtra dictionary.")
        }
        self.root = root
    }

    public func matchesCacheUUID(_ uuid: String) -> Bool {
        cacheUUID?.caseInsensitiveCompare(uuid) == .orderedSame
    }

    public func typedValue(for key: String) throws -> PlistTypedValue? {
        guard let raw = extra[key] else { return nil }
        return try PlistTypedValue(rawValue: raw)
    }

    /// The value the system will actually use for `key`: a `CacheExtra`
    /// override when present, otherwise the `CacheData` slot the key's
    /// query descriptor points at. `CacheExtra` is only the override layer,
    /// so on an untouched device capability keys are absent there while
    /// their effective answers live in `CacheData`; reading `extra` alone
    /// reports every capability as unset. Returns nil when neither layer
    /// can answer (no override and no known/valid slot) rather than guessing.
    public func effectiveValue(
        for key: String,
        using layout: MobileGestaltCacheLayout?
    ) -> (value: PlistTypedValue, isOverride: Bool)? {
        if let override = try? typedValue(for: key) {
            return (override, true)
        }
        guard let layout,
              let descriptor = layout.descriptors[key],
              (0..<layout.slotCount).contains(descriptor.index),
              let data = cacheData,
              data.count == layout.byteCount,
              data[layout.validityOffset(for: descriptor.index)] == 1 else {
            return nil
        }
        let offset = descriptor.index * 8
        let slot = data[offset..<(offset + 8)]
        switch descriptor.type {
        case 11:
            // Boolean slot: one 0/1 byte, rest zero.
            guard slot.first.map({ $0 <= 1 }) == true,
                  slot.dropFirst().allSatisfy({ $0 == 0 }) else {
                return nil
            }
            return (.boolean((slot.first ?? 0) != 0), false)
        case 2:
            // Integer slot.
            let raw = slot.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
            return (.integer(Int64(littleEndian: raw)), false)
        default:
            // Unknown slot type (string/data/pointer-like): the 8 bytes
            // are not an integer answer. Report no effective value
            // instead of garbage.
            return nil
        }
    }

    public func originalEntry(for key: String) throws -> OriginalPlistEntry {
        try OriginalPlistEntry(rawValue: extra[key])
    }

    public mutating func set(_ value: Any?, for key: String) {
        var updated = extra
        updated[key] = value
        root["CacheExtra"] = updated
    }

    public mutating func setTyped(_ value: PlistTypedValue?, for key: String) throws {
        let raw = try value?.decodeRaw()
        set(raw, for: key)
    }

    @discardableResult
    public mutating func setArtwork(_ value: Any?, for key: String) -> Bool {
        guard canEditArtwork else { return false }
        var updated = artwork
        updated[key] = value
        set(updated, for: GestaltKeys.artwork)
        return true
    }

    public mutating func setCacheOptions(
        _ flags: CachedOptionFlags,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) throws {
        let layout = try resolvedLayout ?? MobileGestaltLayoutResolver.resolve(in: self)
        var data = try DeviceCacheOptions.validatedData(in: self, using: layout)
        data[layout.greenTeaOffset] = flags.greenTea ? 1 : 0
        data[layout.notGreenTeaOffset] = flags.notGreenTea ? 1 : 0
        root["CacheData"] = data
    }

    public mutating func setWAPI(
        _ enabled: Bool,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) throws {
        let layout = try resolvedLayout ?? MobileGestaltLayoutResolver.resolve(in: self)
        _ = try DeviceCacheOptions.wapi(in: self, using: layout)
        guard let offset = layout.wapiOffset, var data = root["CacheData"] as? Data else { return }
        data[offset] = enabled ? 1 : 0
        root["CacheData"] = data
    }

    public mutating func preservePendingCacheData(_ pending: Self, comparedTo original: Self) {
        if pending.cacheData != original.cacheData {
            root["CacheData"] = pending.root["CacheData"]
        }
    }

    public mutating func applyRegion(
        code: String,
        salesSuffix: String? = nil,
        salesWritePolicy: SalesRegionWritePolicy = .updateOrInsertPrimary
    ) {
        set(code, for: GestaltKeys.regionCode)
        // A code-only edit must leave both sales-region suffix fields untouched.
        guard let salesSuffix, !salesSuffix.isEmpty else { return }
        let present = [GestaltKeys.regionInfo, GestaltKeys.legacyRegionInfo].filter { extra[$0] != nil }
        switch salesWritePolicy {
        case .updateOrInsertPrimary:
            for key in (present.isEmpty ? [GestaltKeys.regionInfo] : present) {
                set(salesSuffix, for: key)
            }
        case .updateExistingOnly:
            for key in present {
                set(salesSuffix, for: key)
            }
        }
    }

    public mutating func applyRegion(_ selection: RegionSelection) throws {
        let sales = selection.salesRegion.flatMap { $0.id == "keep" ? nil : $0 }
        let standalone = selection.standaloneRegionCode.flatMap { $0.id == "keep" ? nil : $0 }

        if let sales, let standalone,
           !sales.code.isEmpty, !standalone.code.isEmpty,
           sales.code != standalone.code,
           !selection.allowCodeMismatchOverride {
            throw SystemTweaksError.regionConflict(
                salesRegionCode: sales.code,
                standaloneRegionCode: standalone.code
            )
        }

        guard let code = standalone?.code ?? sales?.code, !code.isEmpty else {
            return
        }
        applyRegion(
            code: code,
            salesSuffix: sales?.salesInfo,
            salesWritePolicy: selection.salesWritePolicy
        )
    }

    public mutating func applyModel(_ presetID: String?) throws {
        guard let presetID, presetID != "keep" else { return }
        guard let model = ModelPreset.all.first(where: { $0.id == presetID }) else {
            throw SystemTweaksError.invalidValue("Unknown model preset '\(presetID)'.")
        }
        set(model.value, for: GestaltKeys.modelNumber)
    }

    public mutating func applyModelName(_ rawName: String) throws {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SystemTweaksError.invalidValue("Model name cannot be empty.")
        }
        guard setArtwork(trimmed, for: GestaltKeys.artworkProductDescription) else {
            throw SystemTweaksError.invalidPlist("Artwork dictionary is malformed and cannot be edited.")
        }
        set(trimmed, for: GestaltKeys.marketingName)
        set(trimmed, for: GestaltKeys.deviceClassDescription)
    }

    public mutating func applyDynamicIslandSubtype(_ subtype: DynamicIslandSubtype) throws {
        guard subtype != .keep else { return }
        guard setArtwork(NSNumber(value: subtype.rawValue), for: GestaltKeys.artworkDeviceSubType) else {
            throw SystemTweaksError.invalidPlist("Artwork dictionary is malformed and cannot be edited.")
        }
        set(NSNumber(value: true), for: GestaltKeys.dynamicIslandCapability)
    }

    public mutating func restoreDynamicIslandLayout(from originalArtworkEntry: OriginalPlistEntry) throws {
        let originalRaw = try originalArtworkEntry.decodeRaw()
        if originalArtworkEntry.existed, !(originalRaw is [String: Any]) {
            throw SystemTweaksError.missingOriginalBaseline(
                "Recorded original artwork is not a dictionary; Dynamic Island layout cannot be restored.")
        }
        let originalArtwork = originalRaw as? [String: Any]
        guard let currentRaw = extra[GestaltKeys.artwork] else {
            // Artwork is missing now but a baseline exists: rebuild
            // it instead of silently reporting a restore that did
            // nothing. No current artwork means no unrelated artwork
            // edits to preserve, so the whole recorded dict returns.
            // A baseline with no artwork at all already matches the
            // current absence.
            if let originalArtwork {
                set(originalArtwork, for: GestaltKeys.artwork)
            }
            return
        }
        guard var currentArtwork = currentRaw as? [String: Any] else {
            throw SystemTweaksError.invalidPlist(
                "Artwork dictionary is malformed and cannot be edited.")
        }
        currentArtwork[GestaltKeys.artworkDeviceSubType] = originalArtwork?[GestaltKeys.artworkDeviceSubType]
        let shouldRemoveArtwork = currentArtwork.isEmpty && !originalArtworkEntry.existed
        set(shouldRemoveArtwork ? nil : currentArtwork, for: GestaltKeys.artwork)
    }

    /// The recorded original for `key`, or a throw. A missing
    /// baseline must never fall back to the current value: that
    /// would report a "restore" that restores the edited state
    /// onto itself. Migration allowance for ledgers written
    /// before full-group pinning: a key with no baseline that is
    /// also currently absent restores to absent, which is the
    /// only value it can honestly claim; missing baseline plus a
    /// present value throws.
    private func originalBaseline(
        for key: String,
        in snapshot: GestaltDocumentSnapshot
    ) throws -> OriginalPlistEntry {
        if let recorded = snapshot.originals[key] {
            return recorded
        }
        if extra[key] == nil {
            return .absent
        }
        throw SystemTweaksError.missingOriginalBaseline(
            "No recorded original value for '\(key)'; refusing to treat the current value as the original.")
    }

    public func applying(
        patch: CapabilityPatch,
        snapshot: GestaltDocumentSnapshot,
        layout: MobileGestaltCacheLayout? = nil
    ) throws -> GestaltDocument {
        var edited = self

        for capability in CapabilityDescriptor.all {
            let choice = patch.capabilityChoices[capability.id] ?? .keep
            guard choice != .keep else { continue }
            guard capability.availableChoices.contains(choice) else {
                throw SystemTweaksError.invalidValue("Choice \(choice) is not permitted for capability '\(capability.id)'.")
            }
            if choice == .enable, capability.requiresEnableConfirmation, !patch.confirmedInternalBuildEnable {
                throw SystemTweaksError.validationFailed("Enabling '\(capability.id)' requires explicit confirmation.")
            }
            for key in capability.keys {
                switch choice {
                case .keep:
                    break
                case .enable:
                    try edited.setTyped(capability.enabledValue(for: key), for: key)
                case .disable:
                    let original = try originalBaseline(for: key, in: snapshot)
                    try edited.setTyped(original.typedValue, for: key)
                case .removeAdded:
                    edited.set(nil, for: key)
                }
            }
            if capability.id == "dynamicIsland", choice == .disable || choice == .removeAdded {
                let originalArtwork = try originalBaseline(for: GestaltKeys.artwork, in: snapshot)
                try edited.restoreDynamicIslandLayout(from: originalArtwork)
            }
        }

        for key in patch.restoreOriginalKeys {
            let original = try originalBaseline(for: key, in: snapshot)
            if key == GestaltKeys.artwork {
                // Restore only the DI subtype field; a whole-dict
                // restore would clobber unrelated artwork edits.
                try edited.restoreDynamicIslandLayout(from: original)
            } else {
                try edited.setTyped(original.typedValue, for: key)
            }
        }

        if patch.dynamicIslandSubtype != .keep {
            try edited.applyDynamicIslandSubtype(patch.dynamicIslandSubtype)
        }

        if let modelName = patch.modelName {
            try edited.applyModelName(modelName)
        }

        if let modelID = patch.modelNumberPresetID {
            try edited.applyModel(modelID)
        }

        if let region = patch.region {
            try edited.applyRegion(region)
        }

        if patch.cacheOptionChoice != .keep {
            let resolved = try layout ?? MobileGestaltLayoutResolver.resolve(in: self)
            let flags: CachedOptionFlags
            switch patch.cacheOptionChoice {
            case .keep:
                flags = try DeviceCacheOptions.flags(in: self, using: resolved)
            case .enable:
                flags = .enabled
            case .restoreOriginal:
                guard let saved = snapshot.cachedOptionsOriginal else {
                    throw SystemTweaksError.missingOriginalBaseline(
                        "No recorded original FaceTime audio cache options; refusing to treat the current flags as the original.")
                }
                flags = try DeviceCacheOptions.resolveOriginalFlags(saved, in: self, using: resolved)
            case .chinaDefault:
                flags = .restricted
            }
            try edited.setCacheOptions(flags, using: resolved)
        }

        if patch.wapiChoice != .keep {
            let resolved = try layout ?? MobileGestaltLayoutResolver.resolve(in: self)
            let enabled: Bool
            switch patch.wapiChoice {
            case .keep:
                enabled = try DeviceCacheOptions.wapi(in: self, using: resolved)
            case .disable:
                enabled = false
            case .restoreOriginal:
                guard let saved = snapshot.wapiOriginal else {
                    throw SystemTweaksError.missingOriginalBaseline(
                        "No recorded original WAPI cache option; refusing to treat the current value as the original.")
                }
                enabled = try DeviceCacheOptions.resolveOriginalWAPI(saved, in: self, using: resolved)
            case .chinaDefault:
                enabled = true
            }
            try edited.setWAPI(enabled, using: resolved)
        }

        // Explicit raw field edits take final precedence.
        for (key, op) in patch.rawFieldOperations {
            switch op {
            case .set(let value):
                try edited.setTyped(value, for: key)
            case .remove:
                edited.set(nil, for: key)
            }
        }

        return edited
    }

    public func encoded() throws -> Data {
        guard PropertyListSerialization.propertyList(root, isValidFor: .binary) else {
            throw SystemTweaksError.invalidPlist("Edited MobileGestalt document is not a valid binary property list.")
        }
        return try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
    }

    public func matches(_ other: Self) -> Bool {
        PlistValueKind.valuesEqual(root, other.root)
    }

    public func matchesIdentity(_ other: Self) -> Bool {
        let identityKeys = [GestaltKeys.uniqueDeviceIDHash, GestaltKeys.serialNumberHash]
        for key in identityKeys {
            if let a = extra[key] as? String, let b = other.extra[key] as? String, a != b {
                return false
            }
        }
        return true
    }

    public func preservesDeviceIdentity(of original: Self) -> Bool {
        for key in GestaltKeys.deviceIdentityKeys {
            switch (original.extra[key], extra[key]) {
            case (nil, nil):
                continue
            case (let before?, let after?) where PlistValueKind.valuesEqual(before, after):
                continue
            default:
                return false
            }
        }
        return true
    }

    public func validateGenerationMatch(against current: Self) throws {
        guard generation.matchesStrictRestoreTarget(current.generation) else {
            throw SystemTweaksError.generationMismatch(
                expectedUUID: current.cacheUUID,
                actualUUID: cacheUUID,
                expectedVersion: current.cacheVersion,
                actualVersion: cacheVersion,
                expectedCacheDataBytes: current.cacheData?.count,
                actualCacheDataBytes: cacheData?.count
            )
        }
    }

    public func diffExtra(to other: Self) throws -> [GestaltFieldDiff] {
        let keys = Set(extra.keys).union(other.extra.keys).sorted()
        var diffs: [GestaltFieldDiff] = []
        for key in keys {
            let before = try OriginalPlistEntry(rawValue: extra[key])
            let after = try OriginalPlistEntry(rawValue: other.extra[key])
            if before != after {
                diffs.append(GestaltFieldDiff(key: key, before: before, after: after))
            }
        }
        return diffs
    }
}

public enum MobileGestaltLayoutResolver {
    public static func matches(_ layout: MobileGestaltCacheLayout, in document: GestaltDocument) -> Bool {
        guard (1...16384).contains(layout.slotCount),
              (0..<layout.slotCount).contains(layout.greenTeaIndex),
              (0..<layout.slotCount).contains(layout.notGreenTeaIndex),
              layout.greenTeaIndex != layout.notGreenTeaIndex,
              let uuid = document.cacheUUID,
              let data = document.cacheData else {
            return false
        }
        if let wapiIndex = layout.wapiIndex {
            guard (0..<layout.slotCount).contains(wapiIndex),
                  wapiIndex != layout.greenTeaIndex,
                  wapiIndex != layout.notGreenTeaIndex else {
                return false
            }
        }
        return layout.uuid.caseInsensitiveCompare(uuid) == .orderedSame && data.count == layout.byteCount
    }

    private static let runtimeProfile: MobileGestaltCacheLayout? = {
        #if os(iOS) && !targetEnvironment(simulator)
        guard let image = MobileGestaltRuntimeScanner.copyLoadedImage() else { return nil }
        return try? scan(strings: image.strings, stringAddress: image.stringAddress, constants: image.constants)
        #else
        return nil
        #endif
    }()

    public static func resolve(
        in document: GestaltDocument,
        additionalProfiles: [MobileGestaltCacheLayout] = []
    ) throws -> MobileGestaltCacheLayout {
        let candidates = additionalProfiles + [runtimeProfile, MobileGestaltCacheLayout.originalProfile].compactMap { $0 }
        for layout in candidates where matches(layout, in: document) {
            return layout
        }
        throw SystemTweaksError.cacheLayoutUnsupported(
            "No verified MobileGestalt cache layout matches UUID \(document.cacheUUID ?? "nil") (\(document.cacheData?.count ?? 0)B)."
        )
    }

    /// Scans libMobileGestalt's `__TEXT,__cstring` and `__const` sections for 64-byte query descriptors.
    public static func scan(strings: Data, stringAddress: UInt64, constants: [Data]) throws -> MobileGestaltCacheLayout {
        let failure = SystemTweaksError.cacheLayoutUnsupported("Unable to resolve MobileGestalt cache layout from image descriptors.")
        guard !strings.isEmpty,
              strings.count <= 32 * 1024 * 1024,
              stringAddress <= UInt64.max - UInt64(strings.count),
              constants.count <= 8,
              constants.allSatisfy({ $0.count <= 32 * 1024 * 1024 }) else {
            throw failure
        }

        enum Key: Hashable { case other, greenTea, notGreenTea, wapi }
        var hashes: [UInt64: Key] = [:]
        var keyNames: [UInt64: String] = [:]
        var uuids = Set<String>()

        strings.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let rawBase = bytes.baseAddress else { return }
            let base = rawBase.assumingMemoryBound(to: UInt8.self)
            var start = 0
            while start < bytes.count {
                guard let terminator = memchr(base.advanced(by: start), 0, bytes.count - start) else { break }
                let end = base.distance(to: UnsafePointer(terminator.assumingMemoryBound(to: UInt8.self)))
                let token = UnsafeBufferPointer(start: base.advanced(by: start), count: end - start)
                if token.count == 22 && token.allSatisfy({
                    (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 43 || $0 == 47
                }) {
                    let key: Key
                    if token.elementsEqual(GestaltKeys.greenTeaKey.utf8) {
                        key = .greenTea
                    } else if token.elementsEqual(GestaltKeys.notGreenTeaKey.utf8) {
                        key = .notGreenTea
                    } else if token.elementsEqual(GestaltKeys.wapiKey.utf8) {
                        key = .wapi
                    } else {
                        key = .other
                    }
                    hashes[stringAddress + UInt64(start)] = key
                    if let name = String(bytes: token, encoding: .utf8) {
                        keyNames[stringAddress + UInt64(start)] = name
                    }
                } else if token.count == 36,
                          let text = String(bytes: token, encoding: .utf8),
                          let uuid = UUID(uuidString: text) {
                    uuids.insert(uuid.uuidString)
                }
                start = end + 1
            }
        }

        guard uuids.count == 1, let uuid = uuids.first else { throw failure }

        var indices = Set<Int>()
        var targets: [Key: Set<Int>] = [:]
        var wapiIndices = Set<Int>()
        var wapiLocations = Set<String>()
        var invalidWAPI = false
        var targetLocations: [Key: Set<String>] = [:]
        var descriptorCandidates: [String: Set<GestaltQueryDescriptor>] = [:]

        for (sectionID, section) in constants.enumerated() where section.count >= 64 {
            try section.withUnsafeBytes { raw in
                for offset in stride(from: 0, through: section.count - 64, by: 8) {
                    let pointer = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) & 0x0000_FFFF_FFFF_FFFF
                    guard let key = hashes[pointer] else { continue }
                    let index = Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 0x3A, as: Int16.self)))
                    let type = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 0x3C, as: UInt32.self))
                    if key == .wapi {
                        if type == 11 && index >= 0 && index < 16384 {
                            wapiIndices.insert(index)
                            wapiLocations.insert("\(sectionID):\(offset % 64)")
                        } else {
                            invalidWAPI = true
                        }
                    }
                    if key == .greenTea || key == .notGreenTea {
                        guard type == 11, (0..<16384).contains(index) else { throw failure }
                        targets[key, default: []].insert(index)
                        targetLocations[key, default: []].insert("\(sectionID):\(offset % 64)")
                    }
                    guard (-1..<16384).contains(index), (1...11).contains(type) else { continue }
                    if index >= 0 {
                        indices.insert(index)
                        if let name = keyNames[pointer] {
                            descriptorCandidates[name, default: []]
                                .insert(GestaltQueryDescriptor(index: index, type: type))
                        }
                    }
                }
            }
        }

        guard let maximum = indices.max(), maximum >= 1,
              indices.count > (maximum + 1) / 2,
              let green = targets[.greenTea], green.count == 1,
              let notGreen = targets[.notGreenTea], notGreen.count == 1,
              let greenIndex = green.first, let notGreenIndex = notGreen.first,
              greenIndex != notGreenIndex,
              let greenLocation = targetLocations[.greenTea], greenLocation.count == 1,
              greenLocation == targetLocations[.notGreenTea] else {
            throw failure
        }

        let wapi = !invalidWAPI
            && wapiIndices.count == 1
            && !wapiIndices.contains(greenIndex)
            && !wapiIndices.contains(notGreenIndex)
            && wapiLocations == greenLocation
            ? wapiIndices.first : nil

        return MobileGestaltCacheLayout(
            uuid: uuid,
            slotCount: maximum + 1,
            greenTeaIndex: greenIndex,
            notGreenTeaIndex: notGreenIndex,
            wapiIndex: wapi
        )
    }
}

public enum MobileGestaltRuntimeScanner {
    public struct LoadedImage: Sendable {
        public let strings: Data
        public let stringAddress: UInt64
        public let constants: [Data]
    }

    public static func copyLoadedImage() -> LoadedImage? {
        #if os(iOS) && !targetEnvironment(simulator)
        let path = "/usr/lib/libMobileGestalt.dylib"
        guard dlopen(path, RTLD_LAZY | RTLD_LOCAL) != nil else { return nil }
        for index in 0..<_dyld_image_count() {
            guard let namePtr = _dyld_get_image_name(index),
                  String(cString: namePtr) == path,
                  let rawHeader = _dyld_get_image_header(index) else {
                continue
            }
            let header = UnsafeRawPointer(rawHeader).assumingMemoryBound(to: mach_header_64.self)
            guard header.pointee.magic == MH_MAGIC_64 else { return nil }
            let slide = _dyld_get_image_vmaddr_slide(index)
            guard let (strings, stringAddress) = copySection(header: header, slide: slide, segment: "__TEXT", section: "__cstring") else {
                return nil
            }
            var constants: [Data] = []
            for seg in ["__AUTH_CONST", "__DATA_CONST", "__DATA"] {
                if let (data, _) = copySection(header: header, slide: slide, segment: seg, section: "__const") {
                    constants.append(data)
                }
            }
            guard !constants.isEmpty else { return nil }
            return LoadedImage(strings: strings, stringAddress: stringAddress, constants: constants)
        }
        return nil
        #else
        return nil
        #endif
    }

    #if os(iOS) && !targetEnvironment(simulator)
    private static func copySection(
        header: UnsafePointer<mach_header_64>,
        slide: Int,
        segment: String,
        section: String
    ) -> (Data, UInt64)? {
        guard let sect = getsectbynamefromheader_64(header, segment, section)?.pointee,
              sect.size > 0, sect.size <= 32 * 1024 * 1024 else {
            return nil
        }
        let start = UInt64(bitPattern: Int64(bitPattern: sect.addr) &+ Int64(slide))
        guard start > 0, start <= UInt64.max - sect.size,
              let ptr = UnsafeRawPointer(bitPattern: UInt(start)) else {
            return nil
        }
        return (Data(bytes: ptr, count: Int(sect.size)), start)
    }
    #endif

    public static func physicalHardwareIdentity() -> (product: String?, board: String?) {
        func readSysctl(_ name: String) -> String? {
            var buffer = [CChar](repeating: 0, count: 128)
            var size = buffer.count
            let rc = buffer.withUnsafeMutableBytes { raw in
                sysctlbyname(name, raw.baseAddress, &size, nil, 0)
            }
            guard rc == 0,
                  size > 1, size <= buffer.count, buffer[size - 1] == 0 else {
                return nil
            }
            let text = String(cString: buffer)
            return text.isEmpty ? nil : text
        }
        return (readSysctl("hw.machine"), readSysctl("hw.model"))
    }
}

public enum DeviceCacheOptions {
    public static func validatedData(
        in document: GestaltDocument,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) throws -> Data {
        let layout = try resolvedLayout ?? MobileGestaltLayoutResolver.resolve(in: document)
        guard MobileGestaltLayoutResolver.matches(layout, in: document),
              let data = document.cacheData,
              data[layout.validityOffset(for: layout.greenTeaIndex)] == 1,
              data[layout.validityOffset(for: layout.notGreenTeaIndex)] == 1,
              [layout.greenTeaOffset, layout.notGreenTeaOffset].allSatisfy({ offset in
                  data[offset] <= 1 && data[(offset + 1)..<(offset + 8)].allSatisfy { $0 == 0 }
              }),
              [GestaltKeys.greenTeaKey, GestaltKeys.notGreenTeaKey, "green-tea", "not-green-tea"].allSatisfy({
                  document.extra[$0] == nil
              }) else {
            throw SystemTweaksError.cacheLayoutUnsupported("CacheData bytes or overrides do not match green-tea/not-green-tea layout.")
        }
        return data
    }

    public static func flags(
        in document: GestaltDocument,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) throws -> CachedOptionFlags {
        let layout = try resolvedLayout ?? MobileGestaltLayoutResolver.resolve(in: document)
        let data = try validatedData(in: document, using: layout)
        return CachedOptionFlags(
            greenTea: data[layout.greenTeaOffset] == 1,
            notGreenTea: data[layout.notGreenTeaOffset] == 1
        )
    }

    public static func wapi(
        in document: GestaltDocument,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) throws -> Bool {
        let layout = try resolvedLayout ?? MobileGestaltLayoutResolver.resolve(in: document)
        guard MobileGestaltLayoutResolver.matches(layout, in: document),
              let index = layout.wapiIndex,
              let offset = layout.wapiOffset,
              let data = document.cacheData,
              data[layout.validityOffset(for: index)] == 1,
              data[offset] <= 1,
              data[(offset + 1)..<(offset + 8)].allSatisfy({ $0 == 0 }),
              document.extra[GestaltKeys.wapiKey] == nil,
              document.extra["wapi"] == nil else {
            throw SystemTweaksError.cacheLayoutUnsupported("CacheData bytes or overrides do not match WAPI layout.")
        }
        return data[offset] == 1
    }

    public static func makeCachedOptionsOriginal(
        from document: GestaltDocument,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) throws -> CachedOptionsOriginal {
        let currentFlags = try flags(in: document, using: resolvedLayout)
        return CachedOptionsOriginal(
            productType: document.extra[GestaltKeys.productType] as? String ?? "",
            build: document.cacheVersion ?? "",
            layoutUUID: document.cacheUUID ?? "",
            flags: currentFlags
        )
    }

    public static func makeWAPIOriginal(
        from document: GestaltDocument,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) throws -> WAPIOriginal {
        let current = try wapi(in: document, using: resolvedLayout)
        return WAPIOriginal(layoutUUID: document.cacheUUID ?? "", enabled: current)
    }

    public static func resolveOriginalFlags(
        _ original: CachedOptionsOriginal,
        in document: GestaltDocument,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) throws -> CachedOptionFlags {
        _ = try validatedData(in: document, using: resolvedLayout)
        guard document.matchesCacheUUID(original.layoutUUID) else {
            throw SystemTweaksError.generationMismatch(
                expectedUUID: document.cacheUUID,
                actualUUID: original.layoutUUID,
                expectedVersion: document.cacheVersion,
                actualVersion: original.build,
                expectedCacheDataBytes: document.cacheData?.count,
                actualCacheDataBytes: nil
            )
        }
        return original.flags
    }

    public static func resolveOriginalWAPI(
        _ original: WAPIOriginal,
        in document: GestaltDocument,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) throws -> Bool {
        _ = try wapi(in: document, using: resolvedLayout)
        guard document.matchesCacheUUID(original.layoutUUID) else {
            throw SystemTweaksError.generationMismatch(
                expectedUUID: document.cacheUUID,
                actualUUID: original.layoutUUID,
                expectedVersion: document.cacheVersion,
                actualVersion: nil,
                expectedCacheDataBytes: document.cacheData?.count,
                actualCacheDataBytes: nil
            )
        }
        return original.enabled
    }

    public static func changes(
        from original: GestaltDocument,
        to edited: GestaltDocument,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) -> [CachedBooleanChange] {
        guard let before = original.cacheData,
              let after = edited.cacheData,
              before != after,
              after.count == before.count,
              let layout = try? resolvedLayout ?? MobileGestaltLayoutResolver.resolve(in: original) else {
            return []
        }
        var fields: [(String, Int)] = []
        if (try? validatedData(in: original, using: layout)) != nil {
            fields += [("green-tea", layout.greenTeaOffset), ("not-green-tea", layout.notGreenTeaOffset)]
        }
        if let offset = layout.wapiOffset, (try? wapi(in: original, using: layout)) != nil {
            fields.append(("wapi", offset))
        }
        return fields.compactMap { name, offset in
            guard before[offset] != after[offset] else { return nil }
            return CachedBooleanChange(name: name, offset: offset, before: before[offset] != 0, after: after[offset] != 0)
        }
    }

    public static func validateEdit(
        from original: GestaltDocument,
        to edited: GestaltDocument,
        using resolvedLayout: MobileGestaltCacheLayout? = nil
    ) throws {
        guard original.cacheData != edited.cacheData else { return }
        let layout = try resolvedLayout ?? MobileGestaltLayoutResolver.resolve(in: original)
        guard MobileGestaltLayoutResolver.matches(layout, in: original),
              MobileGestaltLayoutResolver.matches(layout, in: edited),
              let before = original.cacheData,
              let after = edited.cacheData else {
            throw SystemTweaksError.cacheLayoutUnsupported("CacheData edit does not match resolved layout.")
        }
        let changed = Set(before.indices.filter { before[$0] != after[$0] })
        var allowed: Set<Int> = [layout.greenTeaOffset, layout.notGreenTeaOffset]
        if let offset = layout.wapiOffset { allowed.insert(offset) }
        guard changed.isSubset(of: allowed) else {
            throw SystemTweaksError.unrelatedCacheBytesModified
        }
        if !changed.isDisjoint(with: [layout.greenTeaOffset, layout.notGreenTeaOffset]) {
            _ = try validatedData(in: original, using: layout)
            _ = try validatedData(in: edited, using: layout)
        }
        if let offset = layout.wapiOffset, changed.contains(offset) {
            _ = try wapi(in: original, using: layout)
            _ = try wapi(in: edited, using: layout)
        }
    }
}

public struct DevicePlistIdentity: Sendable, Equatable {
    public private(set) var values: [String: String]

    private static let keyMap: [(String, String)] = [
        ("UniqueDeviceID", GestaltKeys.uniqueDeviceIDHash),
        ("SerialNumber", GestaltKeys.serialNumberHash),
        ("UniqueChipID", GestaltKeys.uniqueChipIDHash)
    ]

    public init(properties: [String: Any]) throws {
        var result: [String: String] = [:]
        for (name, hash) in Self.keyMap {
            for key in [name, hash] where properties[key] != nil {
                guard let value = Self.normalized(properties[key]!, name: name) else {
                    throw SystemTweaksError.deviceIdentityMismatch("Invalid identifier value for \(name).")
                }
                if let previous = result[name], previous != value {
                    throw SystemTweaksError.deviceIdentityMismatch("Conflicting identifier values for \(name).")
                }
                result[name] = value
            }
        }
        self.values = result
    }

    public init(document: GestaltDocument) throws {
        try self.init(properties: document.extra)
    }

    public func requireMatch(with trusted: DevicePlistIdentity) throws {
        guard trusted.values.count >= 2 else {
            throw SystemTweaksError.deviceIdentityMismatch("Trusted device identity is incomplete.")
        }
        var matching = 0
        for (key, value) in values {
            if let expected = trusted.values[key] {
                guard value == expected else {
                    throw SystemTweaksError.deviceIdentityMismatch("Identifier \(key) belongs to another device.")
                }
                matching += 1
            }
        }
        guard matching >= 2 else {
            throw SystemTweaksError.deviceIdentityMismatch("Fewer than two device identifiers matched.")
        }
    }

    private static func normalized(_ value: Any, name: String) -> String? {
        if name == "UniqueChipID" {
            let text: String
            if let number = value as? NSNumber {
                guard CFGetTypeID(number) != CFBooleanGetTypeID(),
                      !CFNumberIsFloatType(unsafeBitCast(number, to: CFNumber.self)) else {
                    return nil
                }
                text = number.stringValue
            } else if let string = value as? String {
                text = string
            } else {
                return nil
            }
            let parsed = text.lowercased().hasPrefix("0x")
                ? UInt64(text.dropFirst(2), radix: 16)
                : UInt64(text)
            guard let parsed, parsed != 0 else { return nil }
            return String(parsed)
        }
        guard let string = value as? String,
              !string.isEmpty,
              string == string.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        let normalized = string.uppercased()
        if name == "UniqueDeviceID" {
            guard (16...64).contains(normalized.utf8.count),
                  normalized.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || $0 == 45 }) else {
                return nil
            }
        } else {
            guard (8...32).contains(normalized.utf8.count),
                  normalized.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else {
                return nil
            }
        }
        return normalized
    }
}
