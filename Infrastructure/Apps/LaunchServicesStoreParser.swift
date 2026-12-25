import Darwin
import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Bounded Icon Memory Cache (WQUI.m WQIconMemory)

public struct CachedIconPayload: Sendable, Hashable {
    public let data: Data
    public let decodedByteCost: Int

    public init(data: Data, decodedByteCost: Int? = nil) {
        self.data = data
        self.decodedByteCost = max(1, decodedByteCost ?? data.count)
    }
}

/// Bounded FIFO icon cache (default 3,000 items / 24 MB decoded budget, matching WQIconMemory).
public final class AppIconMemoryCache: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: CachedIconPayload] = [:]
    private var order: [String] = [] // oldest first
    private var totalBytes: Int = 0
    public let maxCount: Int
    public let maxBytes: Int

    public init(maxCount: Int = 3_000, maxBytes: Int = 24 * 1024 * 1024) {
        self.maxCount = max(1, maxCount)
        self.maxBytes = max(1, maxBytes)
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.removeAll()
        }
        #endif
    }

    public func payload(forKey key: String) -> CachedIconPayload? {
        guard !key.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func setPayload(_ payload: CachedIconPayload, forKey key: String) {
        guard !key.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        dropKeyLocked(key)
        let cost = payload.decodedByteCost
        while !order.isEmpty && (storage.count >= maxCount || totalBytes + cost > maxBytes) {
            dropKeyLocked(order[0])
        }
        storage[key] = payload
        order.append(key)
        totalBytes += cost
    }

    public func removePayload(forKey key: String) {
        guard !key.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        dropKeyLocked(key)
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        storage.removeAll()
        order.removeAll()
        totalBytes = 0
    }

    public var currentCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    public var currentBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalBytes
    }

    private func dropKeyLocked(_ key: String) {
        guard let existing = storage.removeValue(forKey: key) else { return }
        totalBytes = max(0, totalBytes - existing.decodedByteCost)
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
    }
}

// MARK: - LaunchServices CSStore2 Parser & Container Path Hints (WQLaunchServices.m)

public struct LaunchServicesSnapshot: Sendable, Hashable {
    public let storePath: String?
    public let layoutLabel: String?
    public let displayNames: [String: String]
    public let bundleNames: [String: String]
    public let containerToBundleID: [String: String]
    public let bundlePaths: [String: String]
    public let groupContainerToGroupID: [String: String]
    public let allContainerPaths: [String]

    public static let empty = LaunchServicesSnapshot(
        storePath: nil,
        layoutLabel: nil,
        displayNames: [:],
        bundleNames: [:],
        containerToBundleID: [:],
        bundlePaths: [:],
        groupContainerToGroupID: [:],
        allContainerPaths: []
    )
}

public enum LaunchServicesStoreParser {
    public static let minStoreBytes = 0x1000
    public static let maxStoreBytes = 64 * 1024 * 1024
    private static let maxStringID: UInt32 = 0x0100_0000
    private static let maxBundleRecords = 100_000
    private static let maxDecodedStrings = 200_000
    private static let maxDecodedStringBytes = 8 * 1024 * 1024
    private static let maxRecordSize = 0x260

    private struct Layout {
        let label: String
        let bundleSize: UInt32
        let bundleID: Int
        let container: Int
        let name: Int
        let displayName: Int
        let bundlePath: Int
        let pluginSize: UInt32
        let pluginBundleID: Int
        let pluginContainer: Int
    }

    // All 19 known CSStore2 layouts from WQLaunchServices.m
    private static let knownLayouts: [Layout] = [
        Layout(label: "27.0",  bundleSize: 0x250, bundleID: 0x0c, container: 0x68, name: 0x6c, displayName: 0x74, bundlePath: 0x00, pluginSize: 0x118, pluginBundleID: 0x00, pluginContainer: 0x54),
        Layout(label: "26",    bundleSize: 0x23c, bundleID: 0x0c, container: 0x64, name: 0x68, displayName: 0x70, bundlePath: 0x00, pluginSize: 0x104, pluginBundleID: 0x00, pluginContainer: 0x50),
        Layout(label: "26.5",  bundleSize: 0x23c, bundleID: 0x0c, container: 0x60, name: 0x64, displayName: 0x6c, bundlePath: 0x00, pluginSize: 0x104, pluginBundleID: 0x00, pluginContainer: 0x4c),
        Layout(label: "26.5b", bundleSize: 0x23c, bundleID: 0x08, container: 0x60, name: 0x64, displayName: 0x6c, bundlePath: 0x00, pluginSize: 0x104, pluginBundleID: 0x00, pluginContainer: 0x4c),
        Layout(label: "27.2",  bundleSize: 0x25c, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x120, pluginBundleID: 0x00, pluginContainer: 0x58),
        Layout(label: "27.2b", bundleSize: 0x25c, bundleID: 0x10, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x120, pluginBundleID: 0x04, pluginContainer: 0x58),
        Layout(label: "27.2c", bundleSize: 0x25c, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x120, pluginBundleID: 0x04, pluginContainer: 0x58),
        Layout(label: "27.2d", bundleSize: 0x25c, bundleID: 0x10, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x120, pluginBundleID: 0x00, pluginContainer: 0x58),
        Layout(label: "27.3",  bundleSize: 0x25c, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x134, pluginBundleID: 0x00, pluginContainer: 0x58),
        Layout(label: "27.3b", bundleSize: 0x25c, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x134, pluginBundleID: 0x04, pluginContainer: 0x58),
        Layout(label: "27.3c", bundleSize: 0x25c, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x0f0, pluginBundleID: 0x00, pluginContainer: 0x6c),
        Layout(label: "27.3d", bundleSize: 0x25c, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x0f0, pluginBundleID: 0x04, pluginContainer: 0x6c),
        Layout(label: "27.3s", bundleSize: 0x260, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x0f4, pluginBundleID: 0x0c, pluginContainer: 0x6c),
        Layout(label: "27.3r", bundleSize: 0x260, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x134, pluginBundleID: 0x04, pluginContainer: 0x58),
        Layout(label: "27.3t", bundleSize: 0x260, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78, bundlePath: 0x00, pluginSize: 0x0f4, pluginBundleID: 0x04, pluginContainer: 0x6c),
        Layout(label: "18.5",  bundleSize: 0x230, bundleID: 0x0c, container: 0x60, name: 0x6c, displayName: 0x6c, bundlePath: 0x00, pluginSize: 0x0ec, pluginBundleID: 0x0c, pluginContainer: 0x60),
        Layout(label: "16.4",  bundleSize: 0x21c, bundleID: 0x0c, container: 0x60, name: 0x6c, displayName: 0x6c, bundlePath: 0x00, pluginSize: 0x0e8, pluginBundleID: 0x0c, pluginContainer: 0x60),
        Layout(label: "17.3",  bundleSize: 0x228, bundleID: 0x0c, container: 0x60, name: 0x6c, displayName: 0x6c, bundlePath: 0x00, pluginSize: 0x0e8, pluginBundleID: 0x0c, pluginContainer: 0x60),
        Layout(label: "17.7",  bundleSize: 0x22c, bundleID: 0x0c, container: 0x60, name: 0x6c, displayName: 0x6c, bundlePath: 0x00, pluginSize: 0x0e8, pluginBundleID: 0x0c, pluginContainer: 0x60)
    ]

    public static let builtinSystemNames: [String: String] = [
        "com.apple.AppStore": "App Store",
        "com.apple.mobilesafari": "Safari",
        "com.apple.weather": "Weather",
        "com.apple.news": "News",
        "com.apple.stocks": "Stocks",
        "com.apple.mobilemail": "Mail",
        "com.apple.MobileSMS": "Messages",
        "com.apple.mobilephone": "Phone",
        "com.apple.mobileslideshow": "Photos",
        "com.apple.camera": "Camera",
        "com.apple.mobilecal": "Calendar",
        "com.apple.mobilenotes": "Notes",
        "com.apple.reminders": "Reminders",
        "com.apple.Maps": "Maps",
        "com.apple.Music": "Music",
        "com.apple.tv": "TV",
        "com.apple.podcasts": "Podcasts",
        "com.apple.iBooks": "Books",
        "com.apple.Health": "Health",
        "com.apple.Passbook": "Wallet",
        "com.apple.Preferences": "Settings",
        "com.apple.mobiletimer": "Clock",
        "com.apple.calculator": "Calculator",
        "com.apple.compass": "Compass",
        "com.apple.VoiceMemos": "Voice Memos",
        "com.apple.facetime": "FaceTime",
        "com.apple.MobileAddressBook": "Contacts",
        "com.apple.DocumentsApp": "Files",
        "com.apple.findmy": "Find My",
        "com.apple.Home": "Home",
        "com.apple.shortcuts": "Shortcuts",
        "com.apple.Translate": "Translate",
        "com.apple.Fitness": "Fitness",
        "com.apple.Bridge": "Watch",
        "com.apple.freeform": "Freeform",
        "com.apple.journal": "Journal",
        "com.apple.Passwords": "Passwords",
        "com.apple.measure": "Measure",
        "com.apple.Magnifier": "Magnifier",
        "com.apple.tips": "Tips",
        "com.apple.siri": "Siri",
        "com.apple.games": "Games",
        "com.apple.gamecenter": "Game Center",
        "com.apple.Image-Playground": "Image Playground",
        "com.apple.Photos": "Photos",
        "com.apple.Keynote": "Keynote",
        "com.apple.Pages": "Pages",
        "com.apple.Numbers": "Numbers",
        "com.apple.mobileme.fmip1": "Find iPhone",
        "com.apple.store.Jolly": "Apple Store",
        "com.apple.supportapp": "Apple Support",
        "com.apple.Diagnostics": "Diagnostics",
        "com.apple.PosterBoard": "Wallpaper",
        "com.apple.springboard": "SpringBoard",
        "com.apple.Spotlight": "Spotlight",
        "com.apple.InputUI": "Keyboard"
    ]

    /// Stable read + bounded parse of a LaunchServices CSStore2 file (`wq_ls_container_paths`).
    public static func loadSnapshot(from storePath: String) -> LaunchServicesSnapshot? {
        guard case .success(let before) = PosixStat.lstat(path: storePath),
              before.isRegular,
              before.logicalSize >= UInt64(minStoreBytes),
              before.logicalSize <= UInt64(maxStoreBytes) else {
            return nil
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: storePath), options: .uncached),
              data.count <= maxStoreBytes else {
            return nil
        }
        guard case .success(let after) = PosixStat.lstat(path: storePath),
              after.device == before.device,
              after.inode == before.inode,
              after.logicalSize == before.logicalSize,
              after.mtimeSec == before.mtimeSec,
              after.mtimeNsec == before.mtimeNsec else {
            return nil
        }
        return parseStore(data: data, storePath: storePath)
    }

    public static func parseStore(data: Data, storePath: String? = nil) -> LaunchServicesSnapshot? {
        let n = data.count
        guard n >= minStoreBytes else { return nil }
        let bytes = [UInt8](data)
        guard bytes[0] == 0x62 && bytes[1] == 0x64 && bytes[2] == 0x73 && bytes[3] == 0x6C else { // "bdsl"
            return nil
        }

        let heapOffset: Int
        if let range = data.range(of: Data("<string>".utf8)) {
            heapOffset = range.lowerBound
        } else {
            heapOffset = 0
        }

        // Pass 1: collect candidate bundle/plugin records and needed string IDs.
        var neededIDs = Set<UInt32>()
        var layoutRecs: [[(UInt32, UInt32, UInt32, UInt32, UInt32)]] = Array(repeating: [], count: knownLayouts.count)
        var layoutPlugins: [[(UInt32, UInt32)]] = Array(repeating: [], count: knownLayouts.count)

        var offset = 0
        while offset + 8 + maxRecordSize <= n {
            let size = readU32(bytes, offset + 4)
            let body = offset + 8
            for (lIdx, layout) in knownLayouts.enumerated() {
                if size == layout.pluginSize && layoutPlugins[lIdx].count < maxBundleRecords {
                    let p0 = readU32(bytes, body + layout.pluginBundleID)
                    let p1 = readU32(bytes, body + layout.pluginContainer)
                    if p0 != 0 && (p0 & 3) == 0 && (p0 >> 2) < maxStringID
                        && p1 != 0 && (p1 & 3) == 0 && (p1 >> 2) < maxStringID {
                        layoutPlugins[lIdx].append((p0, p1))
                        neededIDs.insert(p0 >> 2)
                        neededIDs.insert(p1 >> 2)
                    }
                }
                if size == layout.bundleSize {
                    if layoutRecs[lIdx].count >= maxBundleRecords { return nil }
                    let r0 = readU32(bytes, body + layout.bundleID)
                    if r0 == 0 || (r0 & 3) != 0 || (r0 >> 2) >= maxStringID { continue }
                    let r1 = readU32(bytes, body + layout.name)
                    let r2 = readU32(bytes, body + layout.displayName)
                    let r3 = readU32(bytes, body + layout.container)
                    let r4 = readU32(bytes, body + layout.bundlePath)
                    layoutRecs[lIdx].append((r0, r1, r2, r3, r4))
                    for ref in [r0, r1, r2, r3, r4] {
                        if ref != 0 && (ref & 3) == 0 && (ref >> 2) < maxStringID {
                            neededIDs.insert(ref >> 2)
                        }
                    }
                }
            }
            offset += 4
        }

        // Pass 2: decode referenced strings.
        var strings: [UInt32: String] = [:]
        var inHeap = Set<UInt32>()
        var pathStrings: [UInt32: String?] = [:]
        var appPathStrings: [UInt32: String?] = [:]
        var decodedBytes = 0

        offset = 0
        while offset + 8 <= n {
            let sid = readU32(bytes, offset)
            if sid != 0 && neededIDs.contains(sid) {
                let here = offset >= heapOffset
                let had = strings[sid] != nil
                let keepGeneral = !had || (here && !inHeap.contains(sid))
                let peekLen = readU32(bytes, offset + 4)
                let maybePath = peekLen >= 6 && peekLen < 0x400 && offset + 8 < n && bytes[offset + 8] == UInt8(ascii: "/")
                if (keepGeneral || maybePath), let str = decodeCSString(bytes, at: offset) {
                    if maybePath {
                        if str.contains("/mobile/Containers/Data/") {
                            if let prev = pathStrings[sid] {
                                if prev != str { pathStrings[sid] = nil }
                            } else {
                                pathStrings[sid] = str
                            }
                        } else if str.hasSuffix(".app") || str.hasSuffix(".app/") {
                            if let prev = appPathStrings[sid] {
                                if prev != str { appPathStrings[sid] = nil }
                            } else {
                                appPathStrings[sid] = str
                            }
                        }
                    }
                    if keepGeneral {
                        if !had {
                            if strings.count >= maxDecodedStrings || str.utf8.count > maxDecodedStringBytes - decodedBytes {
                                return nil
                            }
                            decodedBytes += str.utf8.count
                        }
                        strings[sid] = str
                        if here { inHeap.insert(sid) }
                    }
                }
            }
            offset += 4
        }

        // Pick winning layout by maximum mapped containers, then display names.
        var bestLabel: String?
        var bestDisplay: [String: String] = [:]
        var bestBundleName: [String: String] = [:]
        var bestContainers: [String: String] = [:]
        var bestBundlePaths: [String: String] = [:]

        func pathForRef(_ ref: UInt32) -> String? {
            let sid = ref >> 2
            if let entry = pathStrings[sid] {
                return entry
            }
            return strings[sid]
        }

        for (lIdx, layout) in knownLayouts.enumerated() {
            var display: [String: String] = [:]
            var bundleName: [String: String] = [:]
            var bundlePaths: [String: String] = [:]
            var claimed: [String: String?] = [:]

            func claim(_ rawPath: String?, _ bid: String?, kindMarker: String) {
                guard let rawPath, let bid else { return }
                let clean = cleanContainerPath(rawPath)
                guard isDataContainerPath(clean), looksLikeBundleID(bid), clean.contains(kindMarker) else { return }
                if let existing = claimed[clean] {
                    if existing != bid { claimed[clean] = nil }
                } else {
                    claimed[clean] = bid
                }
            }

            for (p0, p1) in layoutPlugins[lIdx] {
                claim(pathForRef(p1), strings[p0 >> 2], kindMarker: "/Data/PluginKitPlugin/")
            }
            for (r0, r1, r2, r3, r4) in layoutRecs[lIdx] {
                guard let bid = strings[r0 >> 2], looksLikeBundleID(bid) else { continue }
                let container = (r3 != 0 && (r3 & 3) == 0) ? pathForRef(r3) : nil
                claim(container, bid, kindMarker: "/Data/Application/")
                let appPath: String? = (r4 != 0 && (r4 & 3) == 0) ? (appPathStrings[r4 >> 2] ?? nil) : nil

                let cleanContainer = container.map(cleanContainerPath)
                let isAppRecord = (cleanContainer.map { isDataContainerPath($0) && $0.contains("/Data/Application/") } ?? false)
                    || (appPath.map { cleanContainerPath($0).hasSuffix(".app") } ?? false)

                if isAppRecord {
                    if (r2 & 3) == 0, let dn = strings[r2 >> 2], let safe = sanitizeDisplayName(dn), display[bid] == nil {
                        display[bid] = safe
                    }
                    if (r1 & 3) == 0, let nm = strings[r1 >> 2], let safe = sanitizeDisplayName(nm), bundleName[bid] == nil {
                        bundleName[bid] = safe
                    }
                }
                if let appPath, bundlePaths[bid] == nil {
                    bundlePaths[bid] = cleanContainerPath(appPath)
                }
            }

            let resolvedContainers = claimed.compactMapValues { $0 }
            if bestLabel == nil
                || resolvedContainers.count > bestContainers.count
                || (resolvedContainers.count == bestContainers.count && display.count > bestDisplay.count) {
                bestLabel = layout.label
                bestDisplay = display
                bestBundleName = bundleName
                bestContainers = resolvedContainers
                bestBundlePaths = bundlePaths
            }
        }

        let allPaths = extractAllContainerPaths(data: data, mappedContainers: bestContainers)
        let groupIDs = extractGroupIDs(from: data)

        return LaunchServicesSnapshot(
            storePath: storePath,
            layoutLabel: bestLabel,
            displayNames: bestDisplay,
            bundleNames: bestBundleName,
            containerToBundleID: bestContainers,
            bundlePaths: bestBundlePaths,
            groupContainerToGroupID: groupIDs,
            allContainerPaths: allPaths
        )
    }

    public static func sanitizeDisplayName(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(value.unicodeScalars.count)
        for s in value.unicodeScalars {
            let v = s.value
            if isInvisibleNameScalar(v) { continue }
            scalars.append(s)
        }
        var first = 0
        var end = scalars.count
        while first < end && isReorderingScalar(scalars[first].value) { first += 1 }
        while end > first && isReorderingScalar(scalars[end - 1].value) { end -= 1 }

        var output: [UnicodeScalar] = []
        output.reserveCapacity(end - first)
        for i in first..<end {
            let v = scalars[i].value
            if isReorderingScalar(v) || v == 0x2028 || v == 0x2029 {
                output.append(UnicodeScalar(0xFFFD)!)
            } else {
                output.append(scalars[i])
            }
        }
        let normalized = String(String.UnicodeScalarView(output))
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !normalized.hasPrefix("/"), !normalized.contains(".app/") else { return nil }
        for s in normalized.unicodeScalars {
            if s.value < 0x20 || (s.value >= 0x7F && s.value <= 0x9F) { return nil }
        }
        return normalized
    }

    public static func resolveDisplayName(
        bundleID: String,
        snapshot: LaunchServicesSnapshot = .empty
    ) -> String? {
        if let name = snapshot.displayNames[bundleID]
            ?? builtinSystemNames[bundleID]
            ?? snapshot.bundleNames[bundleID] {
            return name
        }
        let parts = bundleID.split(separator: ".").map(String.init)
        if parts.count >= 3 {
            for count in stride(from: parts.count - 1, through: 2, by: -1) {
                let prefix = parts.prefix(count).joined(separator: ".")
                if let parent = snapshot.displayNames[prefix]
                    ?? builtinSystemNames[prefix]
                    ?? snapshot.bundleNames[prefix] {
                    if let suffix = sanitizeDisplayName(parts.last) {
                        return "\(parent) \u{2013} \(suffix)"
                    }
                    return parent
                }
            }
        }
        return nil
    }

    private static func cleanContainerPath(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        if result.hasPrefix("/var/") { result = "/private" + result }
        return result
    }

    private static func isDataContainerPath(_ path: String) -> Bool {
        let prefixes = [
            "/private/var/mobile/Containers/Data/Application/",
            "/private/var/mobile/Containers/Data/PluginKitPlugin/"
        ]
        for prefix in prefixes {
            if path.hasPrefix(prefix), path.count == prefix.count + 36 {
                let uuid = String(path.dropFirst(prefix.count))
                return UUID(uuidString: uuid) != nil
            }
        }
        return false
    }

    private static func looksLikeBundleID(_ value: String) -> Bool {
        value.count > 2 && value.contains(".") && AppPathSafety.isValidBundleID(value)
    }

    private static func isReorderingScalar(_ v: UInt32) -> Bool {
        (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069)
    }

    private static func isInvisibleNameScalar(_ v: UInt32) -> Bool {
        v == 0x00AD || (v >= 0x0600 && v <= 0x0605) || v == 0x061C || v == 0x06DD
            || v == 0x070F || (v >= 0x0890 && v <= 0x0891) || v == 0x08E2 || v == 0x180E
            || v == 0x200B || v == 0x200E || v == 0x200F || (v >= 0x2060 && v <= 0x2064)
            || (v >= 0x206A && v <= 0x206F) || v == 0xFEFF
    }

    private static func readU32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func decodeCSString(_ bytes: [UInt8], at offset: Int) -> String? {
        guard offset + 8 <= bytes.count else { return nil }
        let len = Int(readU32(bytes, offset + 4))
        guard len > 0, len < 0x800, offset + 8 + len < bytes.count else { return nil }
        if (len % 4) != 0 && bytes[offset + 8 + len] != 0 { return nil }
        for i in 0..<len where bytes[offset + 8 + i] == 0 { return nil }
        return String(bytes: bytes[(offset + 8)..<(offset + 8 + len)], encoding: .utf8)
    }

    private static func extractAllContainerPaths(data: Data, mappedContainers: [String: String]) -> [String] {
        var result = Set(mappedContainers.keys)
        var seenUpper = Set(mappedContainers.keys.map { $0.uppercased() })
        let needles = [
            "/mobile/Containers/Shared/AppGroup/",
            "/mobile/Containers/Data/Application/",
            "/mobile/Containers/Data/PluginKitPlugin/"
        ]
        for needle in needles {
            let needleData = Data(needle.utf8)
            let prefix = "/private/var" + needle
            var cursor = data.startIndex
            while let range = data.range(of: needleData, options: [], in: cursor..<data.endIndex) {
                cursor = range.upperBound
                guard data.distance(from: cursor, to: data.endIndex) >= 36 else { break }
                let uuidEnd = data.index(cursor, offsetBy: 36)
                if let uuid = String(data: data[cursor..<uuidEnd], encoding: .ascii),
                   UUID(uuidString: uuid) != nil {
                    let path = prefix + uuid.uppercased()
                    let upper = path.uppercased()
                    if !seenUpper.contains(upper) {
                        seenUpper.insert(upper)
                        result.insert(path)
                    }
                }
            }
        }
        return result.sorted()
    }

    private static func extractGroupIDs(from data: Data) -> [String: String] {
        let needleData = Data("/mobile/Containers/Shared/AppGroup/".utf8)
        let magicData = Data("bplist00".utf8)
        var parsedOffsets = Set<Int>()
        var byPath: [String: Set<String>] = [:]

        var cursor = data.startIndex
        while let hit = data.range(of: needleData, options: [], in: cursor..<data.endIndex) {
            cursor = hit.upperBound
            let searchStart = max(data.startIndex, hit.lowerBound - 16_384)
            guard let bplistRange = data.range(of: magicData, options: .backwards, in: searchStart..<hit.lowerBound) else {
                continue
            }
            let startOffset = bplistRange.lowerBound
            guard !parsedOffsets.contains(startOffset) else { continue }
            parsedOffsets.insert(startOffset)

            var minimum = (hit.upperBound - startOffset)
            for _ in 0..<8 {
                guard let length = bplistCandidateLength(in: data, start: startOffset, minimum: minimum, limit: 65_536) else {
                    break
                }
                let slice = data[startOffset..<(startOffset + length)]
                if let plist = try? PropertyListSerialization.propertyList(from: slice, format: nil) {
                    collectGroupPairs(plist, into: &byPath, depth: 0)
                    break
                }
                minimum = length + 1
            }
        }

        var result: [String: String] = [:]
        for (path, ids) in byPath where ids.count == 1 {
            if let only = ids.first {
                result[path] = only
            }
        }
        return result
    }

    private static func bplistCandidateLength(in data: Data, start: Int, minimum: Int, limit: Int) -> Int? {
        let available = data.count - start
        let maxLen = min(available, limit)
        guard maxLen >= max(minimum, 40) else { return nil }
        for length in max(minimum, 40)...maxLen {
            let t = start + length - 32
            if (data[t] | data[t + 1] | data[t + 2] | data[t + 3] | data[t + 4]) != 0 { continue }
            let offsetSize = Int(data[t + 6])
            let refSize = Int(data[t + 7])
            guard offsetSize >= 1 && offsetSize <= 8 && refSize >= 1 && refSize <= 8 else { continue }
            let objects = readBE64(data, at: t + 8)
            let top = readBE64(data, at: t + 16)
            let table = readBE64(data, at: t + 24)
            guard objects > 0, objects <= 100_000, top < objects, table >= 8 else { continue }
            if table + objects * UInt64(offsetSize) + 32 == UInt64(length) {
                return length
            }
        }
        return nil
    }

    private static func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(data[offset + i])
        }
        return value
    }

    private static func collectGroupPairs(_ object: Any, into byPath: inout [String: Set<String>], depth: Int) {
        guard depth <= 6 else { return }
        if let dict = object as? [String: Any] {
            for (key, value) in dict {
                if let strVal = value as? String, let groupPath = canonicalGroupKey(strVal),
                   AppPathSafety.isValidBundleID(key), key.contains(".") {
                    byPath[groupPath, default: []].insert(key)
                } else {
                    collectGroupPairs(value, into: &byPath, depth: depth + 1)
                }
            }
        } else if let array = object as? [Any] {
            for item in array {
                collectGroupPairs(item, into: &byPath, depth: depth + 1)
            }
        }
    }

    private static func canonicalGroupKey(_ raw: String) -> String? {
        let root = "/private/var/mobile/Containers/Shared/AppGroup/"
        let cleaned = cleanContainerPath(raw)
        guard cleaned.hasPrefix(root) else { return nil }
        let uuid = String(cleaned.dropFirst(root.count))
        guard uuid.count == 36, UUID(uuidString: uuid) != nil else { return nil }
        return root + uuid.uppercased()
    }
}
