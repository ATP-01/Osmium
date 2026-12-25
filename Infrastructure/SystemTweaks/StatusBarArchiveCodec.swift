// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (StatusBarArchive.swift) — iOS 27+ StatusBarOverrides.archive binary NSKeyedArchiver codec & preflight validator.
import Darwin
import Foundation

public enum StatusBarArchiveCodec {
    public static let defaultSystemPath = "/private/var/mobile/Library/SpringBoard/StatusBarOverrides.archive"

    private static let cellularChain = [
        "STStatusBarDataCellularEntry",
        "STStatusBarDataNetworkEntry",
        "STStatusBarDataIntegerEntry",
        "STStatusBarDataEntry",
        "NSObject"
    ]

    private static let wifiChain = [
        "STStatusBarDataWifiEntry",
        "STStatusBarDataNetworkEntry",
        "STStatusBarDataIntegerEntry",
        "STStatusBarDataEntry",
        "NSObject"
    ]

    private static let batteryChain = [
        "STStatusBarDataBatteryEntry",
        "STStatusBarDataEntry",
        "NSObject"
    ]

    private static let stringChain = [
        "STStatusBarDataStringEntry",
        "STStatusBarDataEntry",
        "NSObject"
    ]

    private static let entryChain = [
        "STStatusBarDataEntry",
        "NSObject"
    ]

    private static let boolEntryChain = [
        "STStatusBarDataBoolEntry",
        "STStatusBarDataEntry",
        "NSObject"
    ]

    private static let locationChain = [
        "STStatusBarDataLocationEntry",
        "STStatusBarDataEntry",
        "NSObject"
    ]

    private static let quietModeChain = [
        "STStatusBarDataQuietModeEntry",
        "STStatusBarDataBoolImageEntry",
        "STStatusBarDataImageEntry",
        "STStatusBarDataEntry",
        "NSObject"
    ]

    private static let bluetoothChain = [
        "STStatusBarDataBluetoothEntry",
        "STStatusBarDataEntry",
        "NSObject"
    ]

    private static let requiredEntryClasses: [String: String] = [
        "cellularEntry": "STStatusBarDataCellularEntry",
        "secondaryCellularEntry": "STStatusBarDataCellularEntry",
        "timeEntry": "STStatusBarDataStringEntry",
        "shortTimeEntry": "STStatusBarDataStringEntry",
        "mainBatteryEntry": "STStatusBarDataBatteryEntry",
        "wifiEntry": "STStatusBarDataWifiEntry",
        "backNavigationEntry": "STStatusBarDataStringEntry",
        "vpnEntry": "STStatusBarDataEntry",
        "locationEntry": "STStatusBarDataLocationEntry",
        "rotationLockEntry": "STStatusBarDataEntry",
        "alarmEntry": "STStatusBarDataEntry",
        "ringerSilenceEntry": "STStatusBarDataBoolEntry",
        "quietModeEntry": "STStatusBarDataQuietModeEntry",
        "bluetoothEntry": "STStatusBarDataBluetoothEntry"
    ]

    #if os(iOS)
    private static let liveValidationLock = NSLock()
    #endif

    private static func classDef(_ name: String, _ chain: [String]) -> BPValue {
        .dict([
            ("$classname", .string(name)),
            ("$classes", .array(chain.map { .string($0) }))
        ])
    }

    public static func encode(from config: StatusBarConfig) -> Data? {
        var objects: [BPValue] = [.string("$null")]
        func add(_ value: BPValue) -> Int {
            objects.append(value)
            return objects.count - 1
        }

        var dataPairs: [(String, BPValue)] = []
        var rootPairs: [(String, BPValue)] = []
        let rootIndex = add(.dict([]))
        let dataIndex = add(.dict([]))
        rootPairs.append(("statusBarData", .uid(dataIndex)))

        var classCache: [String: Int] = [:]
        func classUID(_ name: String, _ chain: [String]) -> BPValue {
            if let existing = classCache[name] { return .uid(existing) }
            let idx = add(classDef(name, chain))
            classCache[name] = idx
            return .uid(idx)
        }

        func addCellular(_ carrier: String?, badge: String? = nil, bars: Int?, type: Int = 0) -> Int {
            let clamped = max(0, min(5, bars ?? 4))
            let clampedType = max(0, min(15, type))
            let textRef: BPValue = if let carrier, !carrier.isEmpty {
                .uid(add(.string(String(carrier.prefix(64)))))
            } else {
                .uid(0)
            }
            let badgeRef: BPValue = if let badge, !badge.isEmpty {
                .uid(add(.string(String(badge.prefix(64)))))
            } else {
                .uid(0)
            }
            let pairs: [(String, BPValue)] = [
                ("badgeString", badgeRef),
                ("callForwardingEnabled", .bool(false)),
                ("crossfadeString", textRef),
                ("displayRawValue", .int(0)),
                ("displayValue", .int(clamped)),
                ("enabled", .bool(true)),
                ("isBootstrapCellular", .bool(false)),
                ("lowDataModeActive", .bool(false)),
                ("numberSharingState", .int(0)),
                ("rawValue", .int(clamped)),
                ("showsSOSWhenDisabled", .bool(false)),
                ("sosAvailable", .bool(false)),
                ("status", .int(5)),
                ("string", textRef),
                ("suffixString", .uid(0)),
                ("type", .int(clampedType)),
                ("wifiCallingEnabled", .bool(false)),
                ("$class", classUID("STStatusBarDataCellularEntry", cellularChain))
            ]
            return add(.dict(pairs))
        }

        func addStringEntry(_ text: String) -> Int {
            let textIndex = add(.string(String(text.prefix(64))))
            let pairs: [(String, BPValue)] = [
                ("enabled", .bool(true)),
                ("stringValue", .uid(textIndex)),
                ("$class", classUID("STStatusBarDataStringEntry", stringChain))
            ]
            return add(.dict(pairs))
        }

        func addBattery(_ percent: Int) -> Int {
            let clamped = max(0, min(100, percent))
            let pairs: [(String, BPValue)] = [
                ("capacity", .int(clamped)),
                ("detailString", .uid(0)),
                ("enabled", .bool(true)),
                ("prominentlyShowsDetailString", .int(0)),
                ("saverModeActive", .int(0)),
                ("state", .int(0)),
                ("$class", classUID("STStatusBarDataBatteryEntry", batteryChain))
            ]
            return add(.dict(pairs))
        }

        func addWifi(_ bars: Int) -> Int {
            let clamped = max(0, min(3, bars))
            let pairs: [(String, BPValue)] = [
                ("displayRawValue", .int(0)),
                ("displayValue", .int(clamped)),
                ("enabled", .bool(true)),
                ("lowDataModeActive", .bool(false)),
                ("rawValue", .int(clamped)),
                ("status", .int(5)),
                ("string", .uid(0)),
                ("type", .int(0)),
                ("$class", classUID("STStatusBarDataWifiEntry", wifiChain))
            ]
            return add(.dict(pairs))
        }

        func addDisabledEntry() -> Int {
            add(.dict([
                ("enabled", .bool(false)),
                ("$class", classUID("STStatusBarDataEntry", entryChain))
            ]))
        }

        func addDisabledBoolEntry() -> Int {
            add(.dict([
                ("boolValue", .bool(false)),
                ("enabled", .bool(false)),
                ("$class", classUID("STStatusBarDataBoolEntry", boolEntryChain))
            ]))
        }

        func addDisabledLocationEntry() -> Int {
            add(.dict([
                ("enabled", .bool(false)),
                ("type", .int(0)),
                ("$class", classUID("STStatusBarDataLocationEntry", locationChain))
            ]))
        }

        func addDisabledQuietModeEntry() -> Int {
            add(.dict([
                ("boolValue", .bool(false)),
                ("enabled", .bool(false)),
                ("focusName", .uid(0)),
                ("imageName", .uid(0)),
                ("$class", classUID("STStatusBarDataQuietModeEntry", quietModeChain))
            ]))
        }

        func addDisabledBluetoothEntry() -> Int {
            add(.dict([
                ("batteryEntry", .uid(0)),
                ("enabled", .bool(false)),
                ("state", .int(0)),
                ("$class", classUID("STStatusBarDataBluetoothEntry", bluetoothChain))
            ]))
        }

        let hasPrimaryCellular = (config.carrierOn && !config.carrier.isEmpty) || config.gsmOn || config.carrierBadgeOn
        if hasPrimaryCellular {
            let name = config.carrierOn ? config.carrier : nil
            let badge = config.carrierBadgeOn ? config.carrierBadge : nil
            let bars = config.gsmOn ? config.gsmBars : nil
            dataPairs.append(("cellularEntry", .uid(addCellular(name, badge: badge, bars: bars, type: config.cellularType))))
        }
        if (config.secondaryCarrierOn && !config.secondaryCarrier.isEmpty) || config.secondaryGsmOn || config.secondaryCarrierBadgeOn {
            let name = config.secondaryCarrierOn ? config.secondaryCarrier : nil
            let badge = config.secondaryCarrierBadgeOn ? config.secondaryCarrierBadge : nil
            let bars = config.secondaryGsmOn ? config.secondaryGsmBars : nil
            let secondaryType = hasPrimaryCellular ? 0 : config.cellularType
            dataPairs.append(("secondaryCellularEntry", .uid(addCellular(name, badge: badge, bars: bars, type: secondaryType))))
        }
        if config.timeOn && !config.time.isEmpty {
            let entryIdx = addStringEntry(config.time)
            dataPairs.append(("timeEntry", .uid(entryIdx)))
            dataPairs.append(("shortTimeEntry", .uid(entryIdx)))
        }
        if config.batteryOn {
            dataPairs.append(("mainBatteryEntry", .uid(addBattery(config.battery))))
        }
        if config.wifiOn {
            dataPairs.append(("wifiEntry", .uid(addWifi(config.wifiBars))))
        }
        if config.breadcrumbOn && !config.breadcrumb.isEmpty {
            dataPairs.append(("backNavigationEntry", .uid(addStringEntry(config.breadcrumb))))
        }
        if config.hideVPN {
            dataPairs.append(("vpnEntry", .uid(addDisabledEntry())))
        }
        if config.hideLocation {
            dataPairs.append(("locationEntry", .uid(addDisabledLocationEntry())))
        }
        if config.hideRotationLock {
            dataPairs.append(("rotationLockEntry", .uid(addDisabledEntry())))
        }
        if config.hideAlarm {
            dataPairs.append(("alarmEntry", .uid(addDisabledEntry())))
        }
        if config.hideRingerSilence {
            dataPairs.append(("ringerSilenceEntry", .uid(addDisabledBoolEntry())))
        }
        if config.hideQuietMode {
            dataPairs.append(("quietModeEntry", .uid(addDisabledQuietModeEntry())))
        }
        if config.hideBluetooth {
            dataPairs.append(("bluetoothEntry", .uid(addDisabledBluetoothEntry())))
        }

        dataPairs.append(("$class", classUID("STStatusBarData", ["STStatusBarData", "NSObject"])))
        objects[dataIndex] = .dict(dataPairs)

        let setClass = classUID("NSSet", ["NSSet", "NSObject"])
        rootPairs.append((
            "suppressedBackgroundActivityIdentifiers",
            .uid(add(.dict([
                ("$class", setClass),
                ("NS.objects", .array([]))
            ])))
        ))
        rootPairs.append((
            "$class",
            classUID("_SBSystemStatusStatusBarOverridesArchiveRecord", ["_SBSystemStatusStatusBarOverridesArchiveRecord", "NSObject"])
        ))
        objects[rootIndex] = .dict(rootPairs)

        let archive = BPValue.dict([
            ("$archiver", .string("NSKeyedArchiver")),
            ("$version", .int(100000)),
            ("$top", .dict([("root", .uid(rootIndex))])),
            ("$objects", .array(objects))
        ])
        let encoded = BinaryPlistEncoder.encode(archive)
        return encoded.isEmpty ? nil : encoded
    }

    public static func carrierNames(from data: Data) -> (primary: String?, secondary: String?)? {
        guard let bar = decodeBar(from: data) else { return nil }
        return (bar.primary?.name, bar.secondary?.name)
    }

    public static func cellularBadges(from data: Data) -> (primary: String?, secondary: String?)? {
        guard let bar = decodeBar(from: data) else { return nil }
        return (bar.primary?.badge, bar.secondary?.badge)
    }

    public static func validateForSystem(_ data: Data) -> String? {
        guard data.count >= 64, data.starts(with: Data("bplist00".utf8)) else {
            return "not a binary plist"
        }
        var fmt = PropertyListSerialization.PropertyListFormat.xml
        guard let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: &fmt),
              fmt == .binary,
              let top = raw as? [String: Any],
              (top["$archiver"] as? String) == "NSKeyedArchiver",
              let objects = top["$objects"] as? [Any], !objects.isEmpty else {
            return "binary plist round-trip failed"
        }

        let dicts = objects.compactMap { $0 as? [String: Any] }
        let statusDataClassIndices = Set(objects.enumerated().compactMap { idx, obj -> Int? in
            guard let dict = obj as? [String: Any],
                  (dict["$classname"] as? String) == "STStatusBarData" else { return nil }
            return idx
        })
        guard !statusDataClassIndices.isEmpty else {
            return "missing STStatusBarData class descriptor"
        }
        for dict in dicts where dict.keys.contains(where: { requiredEntryClasses[$0] != nil }) {
            for key in dict.keys where key != "$class" && requiredEntryClasses[key] == nil {
                return "unexpected STStatusBarData key: \(key)"
            }
        }
        if let subclassErr = validateExactSubclasses(data) {
            return subclassErr
        }
        guard decodeBar(from: data) != nil else {
            return "projection unarchive check failed"
        }

        #if os(iOS)
        return liveValidationLock.withLock {
            _ = dlopen("/System/Library/PrivateFrameworks/SystemStatus.framework/SystemStatus", RTLD_LAZY)
            guard let stDataClass = NSClassFromString("STStatusBarData") else { return nil }
            guard let decoder = try? NSKeyedUnarchiver(forReadingFrom: data) else {
                return "NSKeyedUnarchiver init failed"
            }
            decoder.requiresSecureCoding = true
            decoder.decodingFailurePolicy = .setErrorAndReturn
            LiveSystemStatusRecord.statusBarDataClass = stDataClass
            defer { LiveSystemStatusRecord.statusBarDataClass = nil }
            decoder.setClass(LiveSystemStatusRecord.self, forClassName: "_SBSystemStatusStatusBarOverridesArchiveRecord")
            let rec = decoder.decodeObject(of: LiveSystemStatusRecord.self, forKey: NSKeyedArchiveRootObjectKey)
            decoder.finishDecoding()
            if let err = decoder.error {
                return "SystemStatus rejected archive: \(err.localizedDescription)"
            }
            guard let stObj = rec?.statusBarData as? NSObject else {
                return "SystemStatus decoded nil STStatusBarData"
            }
            for (key, expectedClass) in requiredEntryClasses {
                if let entry = stObj.value(forKey: key) as? NSObject {
                    let actualClass = NSStringFromClass(type(of: entry))
                    if actualClass != expectedClass {
                        return "SystemStatus subclass mismatch for \(key): expected \(expectedClass), got \(actualClass)"
                    }
                }
            }
            return nil
        }
        #else
        return nil
        #endif
    }

    private static func validateExactSubclasses(_ data: Data) -> String? {
        guard let decoder = try? NSKeyedUnarchiver(forReadingFrom: data) else {
            return "strict NSKeyedUnarchiver init failed"
        }
        decoder.requiresSecureCoding = true
        decoder.decodingFailurePolicy = .setErrorAndReturn
        decoder.setClass(StrictRecord.self, forClassName: "_SBSystemStatusStatusBarOverridesArchiveRecord")
        decoder.setClass(StrictBarData.self, forClassName: "STStatusBarData")
        decoder.setClass(StrictCellularEntry.self, forClassName: "STStatusBarDataCellularEntry")
        decoder.setClass(StrictStringEntry.self, forClassName: "STStatusBarDataStringEntry")
        decoder.setClass(StrictBatteryEntry.self, forClassName: "STStatusBarDataBatteryEntry")
        decoder.setClass(StrictWifiEntry.self, forClassName: "STStatusBarDataWifiEntry")
        decoder.setClass(StrictBaseEntry.self, forClassName: "STStatusBarDataEntry")
        decoder.setClass(StrictLocationEntry.self, forClassName: "STStatusBarDataLocationEntry")
        decoder.setClass(StrictBoolEntry.self, forClassName: "STStatusBarDataBoolEntry")
        decoder.setClass(StrictQuietModeEntry.self, forClassName: "STStatusBarDataQuietModeEntry")
        decoder.setClass(StrictBluetoothEntry.self, forClassName: "STStatusBarDataBluetoothEntry")
        let rec = decoder.decodeObject(of: StrictRecord.self, forKey: NSKeyedArchiveRootObjectKey)
        decoder.finishDecoding()
        if let err = decoder.error {
            return "strict subclass check failed: \(err.localizedDescription)"
        }
        guard rec?.bar != nil else {
            return "strict subclass check decoded nil statusBarData"
        }
        return nil
    }

    private static func decodeBar(from data: Data) -> ProjectionBarData? {
        guard let decoder = try? NSKeyedUnarchiver(forReadingFrom: data) else {
            return nil
        }
        decoder.requiresSecureCoding = true
        decoder.decodingFailurePolicy = .setErrorAndReturn
        decoder.setClass(ProjectionRecord.self, forClassName: "_SBSystemStatusStatusBarOverridesArchiveRecord")
        decoder.setClass(ProjectionBarData.self, forClassName: "STStatusBarData")
        decoder.setClass(ProjectionCellular.self, forClassName: "STStatusBarDataCellularEntry")
        let record = decoder.decodeObject(of: ProjectionRecord.self, forKey: NSKeyedArchiveRootObjectKey)
        decoder.finishDecoding()
        guard decoder.error == nil, let bar = record?.bar else {
            return nil
        }
        return bar
    }

    @objc(OsmiumStrictStatusRecord)
    private final class StrictRecord: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        let bar: StrictBarData?
        required init?(coder: NSCoder) {
            bar = coder.decodeObject(of: StrictBarData.self, forKey: "statusBarData")
            _ = coder.decodeObject(of: [NSSet.self, NSString.self], forKey: "suppressedBackgroundActivityIdentifiers")
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumStrictStatusBarData)
    private final class StrictBarData: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        required init?(coder: NSCoder) {
            _ = coder.decodeObject(of: StrictCellularEntry.self, forKey: "cellularEntry")
            _ = coder.decodeObject(of: StrictCellularEntry.self, forKey: "secondaryCellularEntry")
            _ = coder.decodeObject(of: StrictStringEntry.self, forKey: "timeEntry")
            _ = coder.decodeObject(of: StrictStringEntry.self, forKey: "shortTimeEntry")
            _ = coder.decodeObject(of: StrictBatteryEntry.self, forKey: "mainBatteryEntry")
            _ = coder.decodeObject(of: StrictWifiEntry.self, forKey: "wifiEntry")
            _ = coder.decodeObject(of: StrictStringEntry.self, forKey: "backNavigationEntry")
            _ = coder.decodeObject(of: StrictBaseEntry.self, forKey: "vpnEntry")
            _ = coder.decodeObject(of: StrictLocationEntry.self, forKey: "locationEntry")
            _ = coder.decodeObject(of: StrictBaseEntry.self, forKey: "rotationLockEntry")
            _ = coder.decodeObject(of: StrictBaseEntry.self, forKey: "alarmEntry")
            _ = coder.decodeObject(of: StrictBoolEntry.self, forKey: "ringerSilenceEntry")
            _ = coder.decodeObject(of: StrictQuietModeEntry.self, forKey: "quietModeEntry")
            _ = coder.decodeObject(of: StrictBluetoothEntry.self, forKey: "bluetoothEntry")
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumStrictCellularEntry)
    private final class StrictCellularEntry: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        required init?(coder: NSCoder) {
            _ = coder.decodeObject(of: NSString.self, forKey: "string")
            _ = coder.decodeObject(of: NSString.self, forKey: "crossfadeString")
            _ = coder.decodeObject(of: NSString.self, forKey: "badgeString")
            _ = coder.decodeObject(of: NSString.self, forKey: "suffixString")
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumStrictStringEntry)
    private final class StrictStringEntry: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        required init?(coder: NSCoder) {
            _ = coder.decodeObject(of: NSString.self, forKey: "stringValue")
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumStrictBatteryEntry)
    private final class StrictBatteryEntry: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        required init?(coder: NSCoder) {
            _ = coder.decodeObject(of: NSString.self, forKey: "detailString")
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumStrictWifiEntry)
    private final class StrictWifiEntry: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        required init?(coder: NSCoder) {
            _ = coder.decodeObject(of: NSString.self, forKey: "string")
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumStrictBaseEntry)
    private final class StrictBaseEntry: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        required init?(coder: NSCoder) {}
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumStrictLocationEntry)
    private final class StrictLocationEntry: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        required init?(coder: NSCoder) {}
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumStrictBoolEntry)
    private final class StrictBoolEntry: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        required init?(coder: NSCoder) {}
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumStrictQuietModeEntry)
    private final class StrictQuietModeEntry: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        required init?(coder: NSCoder) {
            _ = coder.decodeObject(of: NSString.self, forKey: "focusName")
            _ = coder.decodeObject(of: NSString.self, forKey: "imageName")
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumStrictBluetoothEntry)
    private final class StrictBluetoothEntry: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        required init?(coder: NSCoder) {
            _ = coder.decodeObject(of: StrictBatteryEntry.self, forKey: "batteryEntry")
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    #if os(iOS)
    @objc(OsmiumLiveSystemStatusRecord)
    private final class LiveSystemStatusRecord: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        nonisolated(unsafe) static var statusBarDataClass: AnyClass?

        let statusBarData: AnyObject?
        let suppressed: NSSet?

        required init?(coder: NSCoder) {
            if let cls = Self.statusBarDataClass {
                statusBarData = coder.decodeObject(of: [cls], forKey: "statusBarData") as AnyObject?
            } else {
                statusBarData = nil
            }
            suppressed = coder.decodeObject(
                of: [NSSet.self, NSString.self],
                forKey: "suppressedBackgroundActivityIdentifiers"
            ) as? NSSet
        }

        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }
    #endif

    @objc(OsmiumProjectionStatusRecord)
    private final class ProjectionRecord: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        let bar: ProjectionBarData?
        required init?(coder: NSCoder) {
            bar = coder.decodeObject(of: ProjectionBarData.self, forKey: "statusBarData")
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumProjectionStatusBarData)
    private final class ProjectionBarData: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        let primary: ProjectionCellular?
        let secondary: ProjectionCellular?
        required init?(coder: NSCoder) {
            primary = coder.decodeObject(of: ProjectionCellular.self, forKey: "cellularEntry")
            secondary = coder.decodeObject(of: ProjectionCellular.self, forKey: "secondaryCellularEntry")
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }

    @objc(OsmiumProjectionStatusCellular)
    private final class ProjectionCellular: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        let name: String?
        let badge: String?
        required init?(coder: NSCoder) {
            name = coder.decodeObject(of: NSString.self, forKey: "string") as String?
            badge = coder.decodeObject(of: NSString.self, forKey: "badgeString") as String?
        }
        func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.featureUnsupported)) }
    }
}
