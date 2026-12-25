// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (StatusBarStore.swift, PortableSettings.swift, StatusBar.m).
import Foundation

@_silgen_name("osmium_statusbar_override_data_size")
private func osmium_statusbar_override_data_size() -> Int

@_silgen_name("osmium_statusbar_encode_classic")
private func osmium_statusbar_encode_classic(
    _ inPacket: UnsafePointer<UInt8>,
    _ inLen: Int,
    _ outBuf: UnsafeMutablePointer<UInt8>,
    _ outCap: Int
) -> Int

@_silgen_name("osmium_statusbar_decode_classic")
private func osmium_statusbar_decode_classic(
    _ rawBlob: UnsafePointer<UInt8>,
    _ rawLen: Int,
    _ outPacket: UnsafeMutablePointer<UInt8>,
    _ outCap: Int
) -> Int32

public enum StatusBarClassicCodec {
    private static let packetSize = 876

    public static var nativeStructSize: Int {
        osmium_statusbar_override_data_size()
    }

    public static func encode(_ config: StatusBarConfig) throws -> Data {
        var packet = [UInt8](repeating: 0, count: packetSize)
        writeLE32(config.carrierOn ? 1 : 0, to: &packet, at: 0)
        writeLE32(config.secondaryCarrierOn ? 1 : 0, to: &packet, at: 4)
        writeLE32(config.carrierBadgeOn ? 1 : 0, to: &packet, at: 8)
        writeLE32(config.secondaryCarrierBadgeOn ? 1 : 0, to: &packet, at: 12)
        writeLE32(config.timeOn ? 1 : 0, to: &packet, at: 16)
        writeLE32(config.batteryOn ? 1 : 0, to: &packet, at: 20)
        writeLE32(Int32(config.battery), to: &packet, at: 24)
        writeLE32(config.gsmOn ? 1 : 0, to: &packet, at: 28)
        writeLE32(Int32(config.gsmBars), to: &packet, at: 32)
        writeLE32(config.secondaryGsmOn ? 1 : 0, to: &packet, at: 36)
        writeLE32(Int32(config.secondaryGsmBars), to: &packet, at: 40)
        writeLE32(config.wifiOn ? 1 : 0, to: &packet, at: 44)
        writeLE32(Int32(config.wifiBars), to: &packet, at: 48)
        writeLE32(config.breadcrumbOn ? 1 : 0, to: &packet, at: 52)

        writeCString(config.carrier, to: &packet, at: 56, capacity: 100)
        writeCString(config.secondaryCarrier, to: &packet, at: 156, capacity: 100)
        writeCString(config.carrierBadge, to: &packet, at: 256, capacity: 100)
        writeCString(config.secondaryCarrierBadge, to: &packet, at: 356, capacity: 100)
        writeCString(config.time, to: &packet, at: 456, capacity: 64)
        writeCString(config.breadcrumb, to: &packet, at: 520, capacity: 256)

        let expectedSize = nativeStructSize
        var output = Data(count: expectedSize)
        let written = packet.withUnsafeBufferPointer { inPtr in
            output.withUnsafeMutableBytes { outRaw in
                guard let baseIn = inPtr.baseAddress,
                      let baseOut = outRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return osmium_statusbar_encode_classic(baseIn, inPtr.count, baseOut, expectedSize)
            }
        }
        guard written == expectedSize else {
            throw SystemTweaksError.validationFailed("Classic statusBarOverrides struct encoding failed.")
        }
        return output
    }

    public static func describe(_ data: Data) -> StatusBarClassicDescription {
        let expected = nativeStructSize
        guard data.count == expected else {
            return StatusBarClassicDescription(valid: false, size: data.count, expectedSize: expected)
        }
        var packet = [UInt8](repeating: 0, count: packetSize)
        let ok = data.withUnsafeBytes { inRaw in
            packet.withUnsafeMutableBufferPointer { outPtr in
                guard let baseIn = inRaw.bindMemory(to: UInt8.self).baseAddress,
                      let baseOut = outPtr.baseAddress else {
                    return Int32(0)
                }
                return osmium_statusbar_decode_classic(baseIn, data.count, baseOut, outPtr.count)
            }
        }
        guard ok == 1 else {
            return StatusBarClassicDescription(valid: false, size: data.count, expectedSize: expected)
        }
        return StatusBarClassicDescription(
            valid: true,
            size: data.count,
            expectedSize: expected,
            overrideServiceString: readLE32(packet, at: 0) != 0,
            serviceString: readCString(packet, at: 56, capacity: 100),
            serviceCrossfadeString: readCString(packet, at: 776, capacity: 100),
            overrideSecondaryServiceString: readLE32(packet, at: 4) != 0,
            secondaryServiceString: readCString(packet, at: 156, capacity: 100),
            overridePrimaryServiceBadgeString: readLE32(packet, at: 8) != 0,
            primaryServiceBadgeString: readCString(packet, at: 256, capacity: 100),
            overrideSecondaryServiceBadgeString: readLE32(packet, at: 12) != 0,
            secondaryServiceBadgeString: readCString(packet, at: 356, capacity: 100),
            overrideTimeString: readLE32(packet, at: 16) != 0,
            timeString: readCString(packet, at: 456, capacity: 64),
            overrideBatteryCapacity: readLE32(packet, at: 20) != 0,
            batteryCapacity: readLE32(packet, at: 24),
            overrideGSMBars: readLE32(packet, at: 28) != 0,
            gsmBars: readLE32(packet, at: 32),
            overrideSecondaryGSMBars: readLE32(packet, at: 36) != 0,
            secondaryGSMBars: readLE32(packet, at: 40),
            overrideWiFiBars: readLE32(packet, at: 44) != 0,
            wifiBars: readLE32(packet, at: 48),
            overrideBreadcrumb: readLE32(packet, at: 52) != 0,
            breadcrumbTitle: readCString(packet, at: 520, capacity: 256)
        )
    }

    private static func writeLE32(_ value: Int32, to buffer: inout [UInt8], at offset: Int) {
        let u = UInt32(bitPattern: value)
        buffer[offset] = UInt8(u & 0xFF)
        buffer[offset + 1] = UInt8((u >> 8) & 0xFF)
        buffer[offset + 2] = UInt8((u >> 16) & 0xFF)
        buffer[offset + 3] = UInt8((u >> 24) & 0xFF)
    }

    private static func readLE32(_ buffer: [UInt8], at offset: Int) -> Int32 {
        let u = UInt32(buffer[offset])
            | (UInt32(buffer[offset + 1]) << 8)
            | (UInt32(buffer[offset + 2]) << 16)
            | (UInt32(buffer[offset + 3]) << 24)
        return Int32(bitPattern: u)
    }

    private static func writeCString(_ string: String, to buffer: inout [UInt8], at offset: Int, capacity: Int) {
        guard capacity > 1 else { return }
        let bytes = Array(string.utf8.prefix(capacity - 1))
        for i in 0..<bytes.count {
            buffer[offset + i] = bytes[i]
        }
        buffer[offset + bytes.count] = 0
    }

    private static func readCString(_ buffer: [UInt8], at offset: Int, capacity: Int) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(capacity)
        for i in 0..<capacity {
            let b = buffer[offset + i]
            if b == 0 { break }
            bytes.append(b)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Manages classic `statusBarOverrides` and iOS 27+ `StatusBarOverrides.archive`
/// through caller-authorized SpringBoard URLs and Osmium transactions.
public actor StatusOverrideEngine: StatusOverrideRepositoryProtocol {
    public nonisolated let activeFormat: StatusOverrideFormat

    private let springBoardDirectoryURL: URL
    private let storageDirectory: URL
    private let executor: AuthorizedFileTransactionExecutor
    private let writeStrategy: AuthorizedWriteStrategy

    public init(
        springBoardDirectoryURL: URL,
        storageDirectory: URL,
        executor: AuthorizedFileTransactionExecutor,
        format: StatusOverrideFormat = .defaultFor(),
        writeStrategy: AuthorizedWriteStrategy = .atomicReplace
    ) {
        self.springBoardDirectoryURL = springBoardDirectoryURL.standardizedFileURL
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.executor = executor
        self.activeFormat = format
        self.writeStrategy = writeStrategy
    }

    public func fileURL(for format: StatusOverrideFormat) -> URL {
        springBoardDirectoryURL.appendingPathComponent(format.fileName, isDirectory: false)
    }

    private var presetsURL: URL {
        storageDirectory.appendingPathComponent("status-presets.json", isDirectory: false)
    }

    private var savedConfigURL: URL {
        storageDirectory.appendingPathComponent("statusBar-config.json", isDirectory: false)
    }

    private func asset(for format: StatusOverrideFormat) -> Asset {
        Asset(
            id: "statusbar:\(format.rawValue)",
            kind: .file,
            logicalKey: fileURL(for: format).path
        )
    }

    public func loadSavedConfig() throws -> StatusBarConfig? {
        guard FileManager().fileExists(atPath: savedConfigURL.path) else { return nil }
        let data = try Data(contentsOf: savedConfigURL)
        return try JSONDecoder().decode(StatusBarConfig.self, from: data)
    }

    public func apply(_ config: StatusBarConfig, previous: StatusBarConfig? = nil) async throws -> StatusOverrideResult {
        let validated = try config.validate(for: activeFormat)
        let prior = previous ?? (try? loadSavedConfig()) ?? StatusBarConfig()

        if validated.removesLastOverride(from: prior) {
            let result = try await restoreActiveOverride()
            try persistSavedConfig(validated)
            return result
        }

        let targetURL = fileURL(for: activeFormat)
        let currentState = try executor.readSnapshot(at: targetURL)
        let payload: Data

        switch activeFormat {
        case .keyedArchive:
            guard validated.hasAnyArchiveOverride else {
                throw SystemTweaksError.validationFailed("Enable at least one status bar override before applying.")
            }
            guard let archiveData = StatusBarArchiveCodec.encode(from: validated) else {
                throw SystemTweaksError.validationFailed("Could not build StatusBarOverrides.archive.")
            }
            if let problem = StatusBarArchiveCodec.validateForSystem(archiveData) {
                throw SystemTweaksError.validationFailed("StatusBarOverrides.archive preflight rejected write: \(problem)")
            }
            payload = archiveData

        case .classicStruct:
            let blob = try StatusBarClassicCodec.encode(validated)
            let desc = StatusBarClassicCodec.describe(blob)
            guard desc.valid else {
                throw SystemTweaksError.validationFailed("Classic statusBarOverrides validation failed.")
            }
            payload = blob
        }

        let format = activeFormat
        let request = AuthorizedWriteRequest(
            asset: asset(for: format),
            targetURL: targetURL,
            targetData: payload,
            expectedBaseSnapshot: currentState.snapshot,
            strategy: writeStrategy,
            note: "Apply status bar overrides (\(format.fileName))",
            postWriteValidator: { rereadData in
                guard let rereadData else {
                    throw SystemTweaksError.writeVerificationFailed("\(format.fileName) missing after write.")
                }
                switch format {
                case .keyedArchive:
                    if let problem = StatusBarArchiveCodec.validateForSystem(rereadData) {
                        throw SystemTweaksError.writeVerificationFailed("Archive readback validation failed: \(problem)")
                    }
                case .classicStruct:
                    let desc = StatusBarClassicCodec.describe(rereadData)
                    guard desc.valid else {
                        throw SystemTweaksError.writeVerificationFailed("Classic struct readback validation failed.")
                    }
                }
            }
        )

        let receipt = try await executor.commit(request)
        try persistSavedConfig(validated)
        return StatusOverrideResult(
            format: activeFormat,
            removed: false,
            receipts: [receipt],
            activation: .respring
        )
    }

    /// Removes only the active format's override file and verifies absence on disk.
    /// On iOS 27+ (`.keyedArchive`), returns `.rebootRequired(forbidsRespring: true)`
    /// because respringing causes SpringBoard to rewrite `systemstatusd`'s cached override.
    public func restoreActiveOverride() async throws -> StatusOverrideResult {
        let receipt = try await removeOverrideFile(format: activeFormat)
        let activation: ActivationRequirement = activeFormat == .keyedArchive
            ? .rebootRequired(forbidsRespring: true)
            : .respring
        return StatusOverrideResult(
            format: activeFormat,
            removed: true,
            receipts: [receipt].compactMap { $0 },
            activation: activation
        )
    }

    /// Stock iOS has neither `statusBarOverrides` nor `StatusBarOverrides.archive`.
    /// Removes both files via Osmium transactions and verifies absence on disk.
    public func restoreAllFormats() async throws -> StatusOverrideResult {
        var receipts: [WriteReceipt] = []
        for format in [StatusOverrideFormat.classicStruct, StatusOverrideFormat.keyedArchive] {
            if let receipt = try await removeOverrideFile(format: format) {
                receipts.append(receipt)
            }
        }
        if FileManager().fileExists(atPath: savedConfigURL.path) {
            try? FileManager().removeItem(at: savedConfigURL)
        }
        let activation: ActivationRequirement = activeFormat == .keyedArchive
            ? .rebootRequired(forbidsRespring: true)
            : .respring
        return StatusOverrideResult(
            format: activeFormat,
            removed: true,
            receipts: receipts,
            activation: activation
        )
    }

    public func loadPresets() async throws -> [StatusBarPreset] {
        guard FileManager().fileExists(atPath: presetsURL.path) else { return [] }
        let data = try Data(contentsOf: presetsURL)
        let decoded = try JSONDecoder().decode([StatusBarPreset].self, from: data)
        return try StatusBarPreset.validateList(decoded, format: activeFormat)
    }

    public func savePresets(_ presets: [StatusBarPreset]) async throws -> [StatusBarPreset] {
        let checked = try StatusBarPreset.validateList(presets, format: activeFormat)
        let data = try JSONEncoder().encode(checked)
        guard data.count <= StatusBarPreset.maxSerializedBytes else {
            throw SystemTweaksError.invalidValue("Status bar presets exceed 2 MB limit.")
        }
        try FileManager().createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        try AtomicFileIO.writeAtomically(data, to: presetsURL)
        return checked
    }

    private func removeOverrideFile(format: StatusOverrideFormat) async throws -> WriteReceipt? {
        let targetURL = fileURL(for: format)
        let currentState = try executor.readSnapshot(at: targetURL)
        guard currentState.snapshot.existed else {
            return nil
        }
        let request = AuthorizedWriteRequest(
            asset: asset(for: format),
            targetURL: targetURL,
            targetData: nil,
            expectedBaseSnapshot: currentState.snapshot,
            strategy: writeStrategy,
            note: "Remove \(format.fileName)",
            postWriteValidator: { rereadData in
                if rereadData != nil {
                    throw SystemTweaksError.writeVerificationFailed("\(format.fileName) still present after restore.")
                }
            }
        )
        return try await executor.commit(request)
    }

    private func persistSavedConfig(_ config: StatusBarConfig) throws {
        try FileManager().createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(config)
        try AtomicFileIO.writeAtomically(data, to: savedConfigURL)
    }
}
