//
//  BinaryInspector.swift
//  Osmium
//
//  Mach-O binary parser (adapted and hardened from Regitela's MachOViewer.swift),
//  custom JavaScript inspector runtime (adapted from WQ Files' WQInspector.h/.m),
//  and POSIX/header file metadata inspector.
//

import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import JavaScriptCore
import UniformTypeIdentifiers

// MARK: - Hardened Mach-O Parser (Regitela MachOViewer.swift)

public enum MachOParser {
    public static let maxFatArchitectures: UInt32 = 40
    public static let maxLoadCommands: UInt32 = 10_000
    public static let maxSignatureBlobs: UInt32 = 64

    public static func isMachO(_ head: Data) -> Bool {
        guard head.count >= 8 else { return false }
        let reader = SliceReader(data: head, base: 0, limit: head.count)
        if let magic = reader.u32le(0), magic == 0xFEED_FACF || magic == 0xFEED_FACE {
            return true
        }
        // Java class files share 0xCAFEBABE; their class version field is much larger than an arch count.
        if let fat = reader.u32be(0), fat == 0xCAFE_BABE || fat == 0xCAFE_BABF,
           let count = reader.u32be(4), (1...maxFatArchitectures).contains(count) {
            return true
        }
        return false
    }

    public static func parse(_ data: Data) -> [MachOSlice]? {
        try? inspect(data).slices
    }

    public static func inspect(_ data: Data) throws -> MachOInspectionReport {
        guard data.count >= 8 else {
            throw EditorError.invalidMachO("File is too short to contain a Mach-O header (\(data.count) bytes).")
        }
        let reader = SliceReader(data: data, base: 0, limit: data.count)
        guard let firstBE = reader.u32be(0) else {
            throw EditorError.invalidMachO("Unable to read Mach-O magic.")
        }

        if firstBE == 0xCAFE_BABE || firstBE == 0xCAFE_BABF {
            let is64 = firstBE == 0xCAFE_BABF
            guard let count = reader.u32be(4), count >= 1, count <= maxFatArchitectures else {
                throw EditorError.invalidMachO("Invalid or unsupported FAT Mach-O architecture count.")
            }
            let entrySize = is64 ? 32 : 20
            var slices: [MachOSlice] = []
            var warnings: [String] = []

            for index in 0..<Int(count) {
                let (entryOffset, entryOverflow) = 8.addingReportingOverflow(index * entrySize)
                guard !entryOverflow, entryOffset + entrySize <= data.count else {
                    warnings.append("FAT architecture table truncated at entry \(index).")
                    break
                }
                let rawOffset: UInt64?
                let rawSize: UInt64?
                if is64 {
                    rawOffset = reader.u64be(entryOffset + 8)
                    rawSize = reader.u64be(entryOffset + 16)
                } else {
                    rawOffset = reader.u32be(entryOffset + 8).map(UInt64.init)
                    rawSize = reader.u32be(entryOffset + 12).map(UInt64.init)
                }
                guard let offset = rawOffset, let size = rawSize else {
                    warnings.append("FAT slice \(index) has unreadable bounds.")
                    continue
                }
                let (endOffset, endOverflow) = offset.addingReportingOverflow(size)
                guard !endOverflow,
                      endOffset <= UInt64(data.count),
                      offset <= UInt64(Int.max),
                      size <= UInt64(Int.max),
                      endOffset <= UInt64(Int.max)
                else {
                    warnings.append("FAT slice \(index) range [\(offset), +\(size)) exceeds file size \(data.count).")
                    continue
                }
                let sliceReader = SliceReader(data: data, base: Int(offset), limit: Int(endOffset))
                if let slice = parseThin(sliceReader) {
                    slices.append(slice)
                } else {
                    warnings.append("FAT slice \(index) does not contain a valid thin Mach-O header.")
                }
            }
            guard !slices.isEmpty else {
                throw EditorError.invalidMachO(
                    warnings.first ?? "FAT Mach-O archive contains no valid slices."
                )
            }
            return MachOInspectionReport(isFat: true, slices: slices, warnings: warnings)
        }

        guard let slice = parseThin(reader) else {
            throw EditorError.invalidMachO("File does not start with a supported Mach-O header.")
        }
        return MachOInspectionReport(isFat: false, slices: [slice], warnings: slice.warnings)
    }

    private static func parseThin(_ r: SliceReader) -> MachOSlice? {
        guard let magic = r.u32le(0), magic == 0xFEED_FACF || magic == 0xFEED_FACE,
              let cpuType = r.u32le(4),
              let cpuSubtype = r.u32le(8),
              let fileType = r.u32le(12),
              let ncmds = r.u32le(16),
              let sizeofcmds = r.u32le(20),
              let flags = r.u32le(24)
        else {
            return nil
        }

        let headerSize = magic == 0xFEED_FACF ? 32 : 28
        guard r.length >= headerSize else { return nil }

        var slice = MachOSlice()
        slice.cpu = cpuName(cpuType, cpuSubtype)
        slice.fileType = fileTypeName(fileType)
        slice.flags = flagNames(flags)

        if ncmds > maxLoadCommands {
            slice.warnings.append("Load command count \(ncmds) clamped to \(maxLoadCommands).")
        }
        if UInt64(headerSize) + UInt64(sizeofcmds) > UInt64(r.length) {
            slice.warnings.append("Declared load command bytes (\(sizeofcmds)) exceed slice size (\(r.length)).")
        }

        var offset = headerSize
        let commandCap = Int(min(ncmds, maxLoadCommands))
        for index in 0..<commandCap {
            guard let cmd = r.u32le(offset), let rawSize = r.u32le(offset + 4) else {
                slice.warnings.append("Load command \(index) header truncated at offset \(offset).")
                break
            }
            guard rawSize >= 8, rawSize <= UInt32(Int.max) else {
                slice.warnings.append("Load command \(index) has invalid size \(rawSize) at offset \(offset).")
                break
            }
            let size = Int(rawSize)
            let (nextOffset, overflow) = offset.addingReportingOverflow(size)
            guard !overflow, nextOffset <= r.length else {
                slice.warnings.append("Load command \(index) extends past end of slice at offset \(offset).")
                break
            }

            switch cmd {
            case 0x19, 0x1: // LC_SEGMENT_64, LC_SEGMENT
                let is64 = cmd == 0x19
                let minLen = is64 ? 72 : 56
                if size < minLen {
                    slice.warnings.append("Truncated segment command at offset \(offset).")
                } else {
                    let name = r.string(offset + 8, max: 16) ?? ""
                    let vmSize = is64 ? r.u64le(offset + 32) : r.u32le(offset + 28).map(UInt64.init)
                    slice.segments.append(MachOSegment(name: name, vmSize: vmSize ?? 0))
                }

            case 0xC, 0x8000_0018, 0x8000_001F, 0x20, 0x8000_0023, 0xD:
                if let nameOffset = r.u32le(offset + 8),
                   nameOffset >= 24,
                   Int(nameOffset) < size,
                   let path = r.string(offset + Int(nameOffset), max: size - Int(nameOffset)) {
                    if cmd == 0xD {
                        slice.installName = path
                    } else {
                        let kind: String?
                        switch cmd {
                        case 0x8000_0018: kind = "weak"
                        case 0x8000_001F: kind = "re-export"
                        case 0x20: kind = "lazy"
                        case 0x8000_0023: kind = "upward"
                        default: kind = nil
                        }
                        slice.libraries.append(
                            MachOLibrary(path: path, version: version(r.u32le(offset + 16) ?? 0), kind: kind)
                        )
                    }
                } else {
                    slice.warnings.append("Malformed dylib command at offset \(offset).")
                }

            case 0x8000_001C: // LC_RPATH
                if let pathOffset = r.u32le(offset + 8),
                   pathOffset >= 12,
                   Int(pathOffset) < size,
                   let path = r.string(offset + Int(pathOffset), max: size - Int(pathOffset)) {
                    slice.rpaths.append(path)
                } else {
                    slice.warnings.append("Malformed LC_RPATH command at offset \(offset).")
                }

            case 0x1B: // LC_UUID
                if size >= 24, let bytes = r.bytes(offset + 8, 16) {
                    let hex = bytes.map { String(format: "%02X", $0) }.joined()
                    slice.uuid = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
                        let start = hex.index(hex.startIndex, offsetBy: range.lowerBound)
                        let end = hex.index(hex.startIndex, offsetBy: range.upperBound)
                        return String(hex[start..<end])
                    }.joined(separator: "-")
                }

            case 0x32: // LC_BUILD_VERSION
                if size >= 20 {
                    slice.platform = r.u32le(offset + 8).map(platformName)
                    slice.minOS = r.u32le(offset + 12).map(version)
                    slice.sdk = r.u32le(offset + 16).map(version)
                }

            case 0x25, 0x24, 0x2F, 0x30: // LC_VERSION_MIN_*
                if slice.platform == nil && size >= 16 {
                    let platforms: [UInt32: String] = [0x25: "iOS", 0x24: "macOS", 0x2F: "tvOS", 0x30: "watchOS"]
                    slice.platform = platforms[cmd]
                    slice.minOS = r.u32le(offset + 8).map(version)
                    slice.sdk = r.u32le(offset + 12).map(version)
                }

            case 0x21, 0x2C: // LC_ENCRYPTION_INFO(_64)
                if size >= 20 {
                    slice.encrypted = (r.u32le(offset + 16) ?? 0) != 0
                }

            case 0x1D: // LC_CODE_SIGNATURE
                if size >= 16,
                   let dataOffset = r.u32le(offset + 8),
                   let dataSize = r.u32le(offset + 12) {
                    let end = UInt64(dataOffset) + UInt64(dataSize)
                    if end <= UInt64(r.length), dataOffset <= UInt32(Int.max), dataSize <= UInt32(Int.max) {
                        slice.signature = parseSignature(r, at: Int(dataOffset), size: Int(dataSize), warnings: &slice.warnings)
                    } else {
                        slice.warnings.append("LC_CODE_SIGNATURE payload [\(dataOffset), +\(dataSize)) exceeds slice bounds.")
                    }
                }

            default:
                break
            }

            offset = nextOffset
        }

        return slice
    }

    private static func parseSignature(
        _ r: SliceReader,
        at start: Int,
        size: Int,
        warnings: inout [String]
    ) -> MachOSignature? {
        guard size >= 12, r.u32be(start) == 0xFADE_0CC0, let count = r.u32be(start + 8) else {
            warnings.append("Code signature SuperBlob header is invalid or truncated.")
            return nil
        }
        var signature = MachOSignature()
        let blobCount = Int(min(count, maxSignatureBlobs))
        for index in 0..<blobCount {
            let entryPos = 12 + index * 8
            guard entryPos + 8 <= size,
                  let type = r.u32be(start + entryPos),
                  let rawBlobOffset = r.u32be(start + entryPos + 4),
                  rawBlobOffset <= UInt32(Int.max),
                  Int(rawBlobOffset) + 8 <= size
            else {
                warnings.append("Code signature blob index \(index) is out of bounds.")
                continue
            }
            let blobOffset = Int(rawBlobOffset)
            let blob = start + blobOffset
            guard let magic = r.u32be(blob),
                  let rawLength = r.u32be(blob + 4),
                  rawLength >= 8,
                  rawLength <= UInt32(Int.max),
                  blobOffset + Int(rawLength) <= size
            else {
                warnings.append("Code signature blob \(index) has invalid length.")
                continue
            }
            let length = Int(rawLength)

            switch (type, magic) {
            case (0, 0xFADE_0C02): // CodeDirectory
                let cdVersion = r.u32be(blob + 8) ?? 0
                signature.adhoc = ((r.u32be(blob + 12) ?? 0) & 0x2) != 0
                if let identOffset = r.u32be(blob + 20), identOffset < UInt32(length) {
                    signature.identifier = r.string(blob + Int(identOffset), max: length - Int(identOffset))
                }
                if cdVersion >= 0x20200,
                   length >= 52,
                   let teamOffset = r.u32be(blob + 48),
                   teamOffset != 0,
                   teamOffset < UInt32(length) {
                    signature.teamID = r.string(blob + Int(teamOffset), max: length - Int(teamOffset))
                }
            case (5, 0xFADE_7171): // XML entitlements
                if length > 8, let bytes = r.bytes(blob + 8, length - 8) {
                    signature.entitlements = String(decoding: bytes, as: UTF8.self)
                }
            case (0x10000, 0xFADE_0B01): // CMS wrapper
                signature.hasCMS = length > 8
            default:
                break
            }
        }
        return signature
    }

    private static func version(_ value: UInt32) -> String {
        let patch = value & 0xFF
        let base = "\(value >> 16).\((value >> 8) & 0xFF)"
        return patch == 0 ? base : base + ".\(patch)"
    }

    private static func cpuName(_ type: UInt32, _ subtype: UInt32) -> String {
        switch type {
        case 0x0100_000C:
            return (subtype & 0xFF) == 2 ? "arm64e" : "arm64"
        case 0x0200_000C: return "arm64_32"
        case 12: return "armv7"
        case 0x0100_0007: return "x86_64"
        case 7: return "i386"
        default: return String(format: "0x%X", type)
        }
    }

    private static func fileTypeName(_ type: UInt32) -> String {
        switch type {
        case 1: return "Object"
        case 2: return "Executable"
        case 6, 9: return "Dynamic Library"
        case 7: return "Dynamic Linker"
        case 8: return "Bundle"
        case 0xA: return "Debug Symbols"
        case 0xB: return "Kernel Extension"
        default: return String(format: "0x%X", type)
        }
    }

    private static func flagNames(_ flags: UInt32) -> [String] {
        let names: [(UInt32, String)] = [
            (0x1, "NOUNDEFS"), (0x4, "DYLDLINK"), (0x80, "TWOLEVEL"), (0x8000, "WEAK_DEFINES"),
            (0x10000, "BINDS_TO_WEAK"), (0x200000, "PIE"), (0x800000, "HAS_TLV_DESCRIPTORS"),
            (0x100_0000, "NO_HEAP_EXECUTION"), (0x200_0000, "APP_EXTENSION_SAFE"), (0x8000_0000, "DYLIB_IN_CACHE")
        ]
        return names.filter { flags & $0.0 != 0 }.map(\.1)
    }

    private static func platformName(_ value: UInt32) -> String {
        let names: [Int: String] = [
            1: "macOS", 2: "iOS", 3: "tvOS", 4: "watchOS", 5: "bridgeOS", 6: "Mac Catalyst",
            7: "iOS Simulator", 8: "tvOS Simulator", 9: "watchOS Simulator", 10: "DriverKit",
            11: "visionOS", 12: "visionOS Simulator"
        ]
        return names[Int(value)] ?? "\(value)"
    }

    private struct SliceReader {
        let data: Data
        let base: Int
        let limit: Int

        var length: Int { max(0, limit - base) }

        func bytes(_ offset: Int, _ count: Int) -> Data? {
            guard offset >= 0, count >= 0 else { return nil }
            let (start, overflow1) = base.addingReportingOverflow(offset)
            let (end, overflow2) = start.addingReportingOverflow(count)
            guard !overflow1, !overflow2, start >= base, end <= limit, end <= data.count else {
                return nil
            }
            let from = data.startIndex + start
            return data[from..<(from + count)]
        }

        func u32le(_ offset: Int) -> UInt32? {
            bytes(offset, 4).map { $0.reversed().reduce(0) { ($0 << 8) | UInt32($1) } }
        }

        func u64le(_ offset: Int) -> UInt64? {
            bytes(offset, 8).map { $0.reversed().reduce(0) { ($0 << 8) | UInt64($1) } }
        }

        func u32be(_ offset: Int) -> UInt32? {
            bytes(offset, 4).map { $0.reduce(0) { ($0 << 8) | UInt32($1) } }
        }

        func u64be(_ offset: Int) -> UInt64? {
            bytes(offset, 8).map { $0.reduce(0) { ($0 << 8) | UInt64($1) } }
        }

        func string(_ offset: Int, max: Int) -> String? {
            guard max > 0, offset >= 0 else { return nil }
            let available = length - offset
            guard available > 0 else { return nil }
            guard let raw = bytes(offset, min(max, available)) else { return nil }
            let prefix = raw.prefix { $0 != 0 }
            return String(decoding: prefix, as: UTF8.self)
        }
    }
}

// MARK: - Custom JavaScript Inspector Runtime (WQInspector.m)

private typealias JSCShouldTerminateFn = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
private typealias JSCSetTimeLimitFn = @convention(c) (JSContextGroupRef?, Double, JSCShouldTerminateFn?, UnsafeMutableRawPointer?) -> Void

private func jscAlwaysTerminate(_ ctx: JSContextRef?, _ context: UnsafeMutableRawPointer?) -> Bool {
    true
}

private func jscReleaseNSData(_ bytes: UnsafeMutableRawPointer?, _ deallocatorContext: UnsafeMutableRawPointer?) {
    guard let deallocatorContext else { return }
    Unmanaged<NSData>.fromOpaque(deallocatorContext).release()
}

private final class InspectorWatchdogLookup: @unchecked Sendable {
    static let shared = InspectorWatchdogLookup()
    let setTimeLimit: JSCSetTimeLimitFn?

    private init() {
        // RTLD_DEFAULT on Apple platforms is (void *)-2.
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        if let sym = dlsym(rtldDefault, "JSContextGroupSetExecutionTimeLimit") {
            self.setTimeLimit = unsafeBitCast(sym, to: JSCSetTimeLimitFn.self)
        } else {
            self.setTimeLimit = nil
        }
    }
}

private final class InspectorExceptionBox: @unchecked Sendable {
    var text: String?
}

private final class InspectorLogBox: @unchecked Sendable {
    var lines: [String] = []
}

public enum CustomInspectorRuntime {
    public static let maxInputBytes = 8 * 1024 * 1024
    public static let maxDataBytes = 4 * 1024 * 1024
    public static let maxScriptBytes = 1024 * 1024
    public static let maxSections = 100
    public static let maxRows = 5000
    public static let maxTextLength = 20_000
    public static let maxLogLines = 200
    public static let maxPlistNodesForScript = 500_000
    public static let maxPlistDepth = 64

    public static func loadInspector(at folderURL: URL) throws -> CustomInspectorDescriptor {
        let manifestURL = try resolveRegularFile(in: folderURL, rawName: "manifest.json")
        let manifestData = try Data(contentsOf: manifestURL)
        guard !manifestData.isEmpty, manifestData.count <= 64 * 1024,
              let json = try? JSONSerialization.jsonObject(with: manifestData, options: []),
              let manifest = json as? [String: Any]
        else {
            throw EditorError.inspectorInvalidManifest("manifest.json is not a JSON object (or larger than 64 KB).")
        }

        guard let name = manifest["name"] as? String, !name.isEmpty, name.count <= 80 else {
            throw EditorError.inspectorInvalidManifest("manifest.json needs a \"name\" of 1 to 80 characters.")
        }
        guard let apiNum = manifest["api"] as? NSNumber,
              CFGetTypeID(apiNum as CFTypeRef) != CFBooleanGetTypeID(),
              apiNum.intValue == 1
        else {
            throw EditorError.inspectorInvalidManifest("manifest.json needs \"api\": 1.")
        }

        var cleanedExtensions: [String] = []
        if let rawExts = manifest["extensions"] as? [Any] {
            let trimSet = CharacterSet(charactersIn: ". ")
            for item in rawExts {
                guard let str = item as? String else { continue }
                let clean = str.lowercased().trimmingCharacters(in: trimSet)
                if !clean.isEmpty && !cleanedExtensions.contains(clean) {
                    cleanedExtensions.append(clean)
                }
            }
        }
        guard !cleanedExtensions.isEmpty else {
            throw EditorError.inspectorInvalidManifest("manifest.json needs \"extensions\", e.g. [\"json\"] or [\"*\"].")
        }

        let scriptRaw = manifest["script"] ?? "inspect.js"
        let scriptURL = try resolveRegularFile(in: folderURL, rawName: scriptRaw)

        let dataURL: URL?
        if let explicitData = manifest["data"] {
            dataURL = try resolveRegularFile(in: folderURL, rawName: explicitData)
        } else {
            dataURL = try? resolveRegularFile(in: folderURL, rawName: "data.json")
        }

        var desc: String?
        if let rawDesc = manifest["description"] as? String, !rawDesc.isEmpty {
            desc = rawDesc.count > 300 ? String(rawDesc.prefix(300)) : rawDesc
        }

        return CustomInspectorDescriptor(
            name: name,
            folderURL: folderURL,
            scriptURL: scriptURL,
            dataURL: dataURL,
            inspectorDescription: desc,
            extensions: cleanedExtensions
        )
    }

    public static func discoverInspectors(in rootURL: URL) -> InspectorDiscoveryReport {
        let fm = FileManager()
        let entries = (try? fm.contentsOfDirectory(atPath: rootURL.path)) ?? []
        var found: [CustomInspectorDescriptor] = []
        var problems: [String] = []

        for entry in entries {
            if entry.hasPrefix(".") { continue }
            let candidate = rootURL.appendingPathComponent(entry, isDirectory: true)
            var st = stat()
            let isDir = candidate.withUnsafeFileSystemRepresentation { ptr -> Bool in
                guard let ptr else { return false }
                return Darwin.lstat(ptr, &st) == 0 && POSIXFileIO.isDirectory(st)
            }
            if !isDir { continue }
            do {
                found.append(try loadInspector(at: candidate))
            } catch {
                problems.append("\(entry): \(error.localizedDescription)")
            }
        }

        found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return InspectorDiscoveryReport(inspectors: found, problems: problems)
    }

    public static func run(
        descriptor: CustomInspectorDescriptor,
        bytes: Data,
        truncated: Bool,
        fileName: String,
        fileSize: UInt64,
        timeLimit: TimeInterval = 2.0
    ) throws -> InspectorExecutionResult {
        guard let setTimeLimit = InspectorWatchdogLookup.shared.setTimeLimit else {
            throw EditorError.inspectorUnavailable(
                "JavaScriptCore execution time limit symbol is unavailable on this OS."
            )
        }

        let scriptData = try readCapped(at: descriptor.scriptURL, limit: maxScriptBytes)
        guard scriptData.count <= maxScriptBytes,
              let script = String(data: scriptData, encoding: .utf8)
        else {
            throw EditorError.inspectorScriptError("The script cannot be read as UTF-8 text (or exceeds 1 MB).")
        }

        let referenceData: Any
        if let dataURL = descriptor.dataURL {
            let raw = try readCapped(at: dataURL, limit: maxDataBytes)
            guard raw.count <= maxDataBytes,
                  let parsed = try? JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed)
            else {
                throw EditorError.inspectorScriptError("\(dataURL.lastPathComponent) is not valid JSON (or exceeds 4 MB).")
            }
            referenceData = parsed
        } else {
            referenceData = NSNull()
        }

        let group = JSContextGroupCreate()
        setTimeLimit(group, timeLimit, jscAlwaysTerminate, nil)
        guard let globalCtx = JSGlobalContextCreateInGroup(group, nil) else {
            JSContextGroupRelease(group)
            throw EditorError.inspectorUnavailable("Failed to allocate JavaScriptCore context.")
        }
        guard let context = JSContext(jsGlobalContextRef: globalCtx) else {
            JSGlobalContextRelease(globalCtx)
            JSContextGroupRelease(group)
            throw EditorError.inspectorUnavailable("Failed to bridge JavaScriptCore context.")
        }
        JSGlobalContextRelease(globalCtx)
        JSContextGroupRelease(group)

        let exceptionBox = InspectorExceptionBox()
        context.exceptionHandler = { _, exception in
            if exceptionBox.text != nil { return }
            // Set sentinel first so a throwing toString()/line getter cannot recurse.
            exceptionBox.text = "exception"
            guard let exception else { return }
            let line = exception.forProperty("line")
            let text = exception.toString() ?? ""
            if !text.isEmpty {
                if let line, line.isNumber, let lineText = line.toString() {
                    exceptionBox.text = "\(text) (line \(lineText))"
                } else {
                    exceptionBox.text = text
                }
            }
        }

        let logBox = InspectorLogBox()
        let consoleObj = JSValue(newObjectIn: context)
        let logBlock: @convention(block) () -> Void = {
            if logBox.lines.count >= maxLogLines { return }
            let args = (JSContext.currentArguments() as? [JSValue]) ?? []
            let parts = args.map { value -> String in
                value.isString ? (value.toString() ?? "") : valueText(value)
            }
            var unusedCapped = false
            logBox.lines.append(capText(parts.joined(separator: " "), capped: &unusedCapped))
        }
        consoleObj?.setObject(unsafeBitCast(logBlock, to: AnyObject.self), forKeyedSubscript: "log" as NSString)
        context.setObject(consoleObj, forKeyedSubscript: "console" as NSString)

        // Construct `input` object.
        let inputObj = JSValue(newObjectIn: context)
        inputObj?.setObject(fileName, forKeyedSubscript: "name" as NSString)
        inputObj?.setObject((fileName as NSString).pathExtension.lowercased(), forKeyedSubscript: "extension" as NSString)
        inputObj?.setObject(NSNumber(value: fileSize), forKeyedSubscript: "size" as NSString)
        inputObj?.setObject(NSNumber(value: truncated), forKeyedSubscript: "truncated" as NSString)

        var typedArrayException: JSValueRef?
        let typedArrayRef: JSObjectRef?
        if bytes.isEmpty {
            typedArrayRef = JSObjectMakeTypedArray(context.jsGlobalContextRef, kJSTypedArrayTypeUint8Array, 0, &typedArrayException)
        } else {
            let retainedData = NSData(data: bytes)
            let unmanaged = Unmanaged.passRetained(retainedData)
            let created = JSObjectMakeTypedArrayWithBytesNoCopy(
                context.jsGlobalContextRef,
                kJSTypedArrayTypeUint8Array,
                UnsafeMutableRawPointer(mutating: retainedData.bytes),
                retainedData.length,
                jscReleaseNSData,
                unmanaged.toOpaque(),
                &typedArrayException
            )
            if created == nil || typedArrayException != nil {
                unmanaged.release()
                typedArrayRef = nil
            } else {
                typedArrayRef = created
            }
        }
        if let typedArrayRef, typedArrayException == nil {
            inputObj?.setObject(JSValue(jsValueRef: typedArrayRef, in: context), forKeyedSubscript: "bytes" as NSString)
        } else {
            inputObj?.setObject(JSValue(nullIn: context), forKeyedSubscript: "bytes" as NSString)
        }

        if let utf8Text = decodeUTF8Text(bytes: bytes, truncated: truncated) {
            inputObj?.setObject(utf8Text, forKeyedSubscript: "text" as NSString)
        } else {
            inputObj?.setObject(JSValue(nullIn: context), forKeyedSubscript: "text" as NSString)
        }

        var plistCut = false
        if let plainPlist = parsePlainPlistForScript(bytes: bytes, truncated: truncated, cut: &plistCut) {
            inputObj?.setObject(plainPlist, forKeyedSubscript: "plist" as NSString)
        } else {
            inputObj?.setObject(JSValue(nullIn: context), forKeyedSubscript: "plist" as NSString)
        }
        inputObj?.setObject(NSNumber(value: !plistCut), forKeyedSubscript: "plistComplete" as NSString)

        let dataValue = JSValue(object: referenceData, in: context)

        let started = CFAbsoluteTimeGetCurrent()
        _ = context.evaluateScript(script, withSourceURL: descriptor.scriptURL)

        var jsResult: JSValue?
        if exceptionBox.text == nil {
            let fn = context.objectForKeyedSubscript("inspect")
            let isFunction: Bool
            if let fn, fn.isObject,
               let objRef = JSValueToObject(context.jsGlobalContextRef, fn.jsValueRef, nil) {
                isFunction = JSObjectIsFunction(context.jsGlobalContextRef, objRef)
            } else {
                isFunction = false
            }
            if !isFunction {
                exceptionBox.text = "The script does not define function inspect(input, data)."
            } else if let inputObj, let dataValue {
                jsResult = fn?.call(withArguments: [inputObj, dataValue])
            }
        }

        if let errText = exceptionBox.text {
            if wasTerminated(errText) {
                throw EditorError.inspectorTimedOut(timeLimit)
            }
            throw EditorError.inspectorScriptError(errText)
        }

        guard let jsResult else {
            throw EditorError.inspectorScriptError("inspect() returned no result.")
        }

        exceptionBox.text = nil
        let deadline = started + 2.0 * timeLimit
        var timedOut = false
        let validated = try validateResult(
            jsResult,
            deadline: deadline,
            timedOut: &timedOut,
            log: logBox.lines,
            inputCut: plistCut
        )
        if timedOut || (exceptionBox.text.map(wasTerminated) == true) {
            throw EditorError.inspectorTimedOut(timeLimit)
        }
        if let getterError = exceptionBox.text {
            throw EditorError.inspectorScriptError(getterError)
        }
        return validated
    }

    // MARK: - Private Inspector Helpers

    private static func resolveRegularFile(in folderURL: URL, rawName: Any) throws -> URL {
        guard let name = rawName as? String,
              !name.isEmpty,
              !name.contains("/"),
              name != ".",
              name != ".."
        else {
            throw EditorError.inspectorInvalidManifest("\"\(rawName)\" is not a valid file name in the inspector folder.")
        }
        let candidate = folderURL.appendingPathComponent(name)
        var st = stat()
        let ok = candidate.withUnsafeFileSystemRepresentation { ptr -> Bool in
            guard let ptr else { return false }
            return Darwin.lstat(ptr, &st) == 0 && POSIXFileIO.isRegularFile(st)
        }
        guard ok else {
            throw EditorError.inspectorInvalidManifest("\(name) is missing or not a regular file.")
        }
        return candidate
    }

    private static func readCapped(at url: URL, limit: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: limit + 1) ?? Data()
    }

    private static func decodeUTF8Text(bytes: Data, truncated: Bool) -> String? {
        if let str = String(data: bytes, encoding: .utf8) {
            return str
        }
        if truncated {
            for cut in 1...3 where cut < bytes.count {
                if let str = String(data: bytes.prefix(bytes.count - cut), encoding: .utf8) {
                    return str
                }
            }
        }
        return nil
    }

    private static func parsePlainPlistForScript(bytes: Data, truncated: Bool, cut: inout Bool) -> Any? {
        cut = false
        guard !truncated, bytes.count >= 8 else { return nil }
        let isBinary = bytes.prefix(7).elementsEqual("bplist0".utf8)
        let headText = String(data: bytes.prefix(min(bytes.count, 1024)), encoding: .utf8) ?? ""
        guard isBinary || headText.contains("<plist") else { return nil }
        guard let plist = try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil) else {
            return nil
        }
        var budget = maxPlistNodesForScript
        var deep = false
        let plain = convertToPlain(plist, depth: 0, budget: &budget, deep: &deep)
        cut = (budget == 0 || deep)
        return plain
    }

    private static func convertToPlain(_ value: Any, depth: Int, budget: inout Int, deep: inout Bool) -> Any {
        if depth > maxPlistDepth {
            deep = true
            return NSNull()
        }
        if budget == 0 { return NSNull() }
        budget -= 1

        if value is String || value is NSNumber { return value }
        if let date = value as? Date {
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return fmt.string(from: date)
        }
        if let data = value as? Data {
            return data.base64EncodedString()
        }
        if let array = value as? NSArray {
            var out: [Any] = []
            for item in array {
                if budget == 0 { break }
                out.append(convertToPlain(item, depth: depth + 1, budget: &budget, deep: &deep))
            }
            return out
        }
        if let dict = value as? NSDictionary {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                if budget == 0 { break }
                out[String(describing: k)] = convertToPlain(v, depth: depth + 1, budget: &budget, deep: &deep)
            }
            return out
        }
        return String(describing: value)
    }

    private static func capText(_ text: String, capped: inout Bool) -> String {
        let ns = text as NSString
        if ns.length <= maxTextLength { return text }
        capped = true
        let cutRange = ns.rangeOfComposedCharacterSequence(at: maxTextLength)
        return ns.substring(to: cutRange.location) + "…"
    }

    private static func valueText(_ value: JSValue?) -> String {
        guard let value, !value.isUndefined, !value.isNull else { return "—" }
        if value.isString { return value.toString() ?? "" }
        if value.isBoolean { return value.toBool() ? "true" : "false" }
        if value.isNumber { return value.toString() ?? "" }
        if let jsonObj = value.context?.objectForKeyedSubscript("JSON"),
           let stringified = jsonObj.invokeMethod("stringify", withArguments: [value]),
           stringified.isString {
            return stringified.toString() ?? ""
        }
        return value.toString() ?? ""
    }

    private static func wasTerminated(_ exceptionText: String) -> Bool {
        exceptionText.hasSuffix("JavaScript execution terminated.")
    }

    private static func validateResult(
        _ result: JSValue,
        deadline: CFAbsoluteTime,
        timedOut: inout Bool,
        log: [String],
        inputCut: Bool
    ) throws -> InspectorExecutionResult {
        guard result.isObject && !result.isArray else {
            throw EditorError.inspectorScriptError("inspect() must return an object with \"sections\".")
        }
        var capped = false
        var title: String?
        if let titleVal = result.forProperty("title"), !titleVal.isUndefined, !titleVal.isNull {
            guard titleVal.isString else {
                throw EditorError.inspectorScriptError("\"title\" must be a string.")
            }
            title = capText(titleVal.toString() ?? "", capped: &capped)
        }

        guard let sectionsVal = result.forProperty("sections"), sectionsVal.isArray else {
            throw EditorError.inspectorScriptError("inspect() must return an object with \"sections\".")
        }
        var sectionCount = Int(sectionsVal.forProperty("length")?.toUInt32() ?? 0)
        if sectionCount > maxSections {
            sectionCount = maxSections
            capped = true
        }

        var sections: [InspectorSection] = []
        var totalRows = 0

        for i in 0..<sectionCount {
            if CFAbsoluteTimeGetCurrent() > deadline {
                timedOut = true
                return InspectorExecutionResult(title: nil, sections: [], log: log, capped: false, inputCut: inputCut)
            }
            guard let sVal = sectionsVal.atIndex(i), sVal.isObject && !sVal.isArray else {
                throw EditorError.inspectorScriptError("Section \(i + 1) is not an object.")
            }

            var secTitle: String?
            if let st = sVal.forProperty("title"), !st.isUndefined, !st.isNull {
                guard st.isString else {
                    throw EditorError.inspectorScriptError("The title of section \(i + 1) must be a string.")
                }
                secTitle = capText(st.toString() ?? "", capped: &capped)
            }

            var secText: String?
            if let tx = sVal.forProperty("text"), !tx.isUndefined, !tx.isNull {
                guard tx.isString else {
                    throw EditorError.inspectorScriptError("The text of section \(i + 1) must be a string.")
                }
                secText = capText(tx.toString() ?? "", capped: &capped)
            }

            var secRows: [InspectorRow] = []
            let rowsVal = sVal.forProperty("rows")
            var declaredRowCount = 0
            if let rowsVal, !rowsVal.isUndefined, !rowsVal.isNull {
                guard rowsVal.isArray else {
                    throw EditorError.inspectorScriptError("The rows of section \(i + 1) must be an array.")
                }
                declaredRowCount = Int(rowsVal.forProperty("length")?.toUInt32() ?? 0)
                for j in 0..<declaredRowCount {
                    if totalRows >= maxRows {
                        capped = true
                        break
                    }
                    if CFAbsoluteTimeGetCurrent() > deadline {
                        timedOut = true
                        return InspectorExecutionResult(title: nil, sections: [], log: log, capped: false, inputCut: inputCut)
                    }
                    guard let rVal = rowsVal.atIndex(j), rVal.isObject && !rVal.isArray else {
                        throw EditorError.inspectorScriptError("Row \(j + 1) of section \(i + 1) is not an object.")
                    }
                    let labelVal = rVal.forProperty("label")
                    let rawLabel = (labelVal == nil || labelVal!.isUndefined || labelVal!.isNull)
                        ? ""
                        : valueText(labelVal)
                    let label = capText(rawLabel, capped: &capped)
                    let value = capText(valueText(rVal.forProperty("value")), capped: &capped)
                    secRows.append(InspectorRow(label: label, value: value))
                    totalRows += 1
                }
            }

            if secRows.isEmpty && secText == nil && secTitle == nil && totalRows >= maxRows && declaredRowCount > 0 {
                continue
            }
            if secRows.isEmpty && secText == nil && secTitle == nil {
                throw EditorError.inspectorScriptError("Section \(i + 1) has no title, rows, or text.")
            }
            sections.append(InspectorSection(title: secTitle, rows: secRows, text: secText))
        }

        return InspectorExecutionResult(
            title: title,
            sections: sections,
            log: log,
            capped: capped,
            inputCut: inputCut
        )
    }
}

// MARK: - Unified BinaryInspector Facade

public struct BinaryInspector: BinaryInspectorProtocol, Sendable {
    public init() {}

    public func isMachO(_ header: Data) -> Bool {
        MachOParser.isMachO(header)
    }

    public func parseMachO(_ data: Data) throws -> MachOInspectionReport {
        try MachOParser.inspect(data)
    }

    public func inspectMachO(at url: URL) throws -> MachOInspectionReport {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try MachOParser.inspect(data)
    }

    public func loadInspector(at folderURL: URL) throws -> CustomInspectorDescriptor {
        try CustomInspectorRuntime.loadInspector(at: folderURL)
    }

    public func discoverInspectors(in rootURL: URL) -> InspectorDiscoveryReport {
        CustomInspectorRuntime.discoverInspectors(in: rootURL)
    }

    public func runInspector(
        _ descriptor: CustomInspectorDescriptor,
        bytes: Data,
        truncated: Bool,
        fileName: String,
        fileSize: UInt64,
        timeLimit: TimeInterval = 2.0
    ) throws -> InspectorExecutionResult {
        try CustomInspectorRuntime.run(
            descriptor: descriptor,
            bytes: bytes,
            truncated: truncated,
            fileName: fileName,
            fileSize: fileSize,
            timeLimit: timeLimit
        )
    }

    public func inspectFileMetadata(at url: URL, computeSHA256: Bool = true) throws -> FileMetadataReport {
        let canonical = POSIXFileIO.canonicalVarURL(url)
        var st = stat()
        let rc: Int32 = canonical.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else {
                errno = EINVAL
                return -1
            }
            return Darwin.lstat(ptr, &st)
        }
        guard rc == 0 else {
            let err = errno
            if err == ENOENT { throw EditorError.fileNotFound(canonical.path) }
            throw EditorError.posixFailure(operation: "lstat", code: err, message: POSIXFileIO.errnoMessage(err))
        }

        let allocatedBytes: UInt64 = st.st_blocks > 0 ? UInt64(st.st_blocks) * 512 : 0
        let modeOctal = String(format: "%04o", st.st_mode & 0o7777)
        let flagNames = Self.bsdFlagNames(st.st_flags)
        let created = Date(timeIntervalSince1970: Double(st.st_birthtimespec.tv_sec) + Double(st.st_birthtimespec.tv_nsec) / 1e9)
        let modified = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        let generation = POSIXFileIO.generationStamp(from: st)

        var head = Data()
        var digestHex: String?
        if POSIXFileIO.isRegularFile(st), let fd = try? POSIXFileIO.openRegularForReading(at: canonical) {
            defer { Darwin.close(fd) }
            head = (try? POSIXFileIO.preadRange(fd: fd, offset: 0, length: 65536, requireExactLength: false)) ?? Data()
            if computeSHA256 {
                var hasher = SHA256()
                var offset: UInt64 = 0
                let chunkSize = 256 * 1024
                while let chunk = try? POSIXFileIO.preadRange(fd: fd, offset: offset, length: chunkSize, requireExactLength: false),
                      !chunk.isEmpty {
                    hasher.update(data: chunk)
                    offset += UInt64(chunk.count)
                    if chunk.count < chunkSize { break }
                }
                digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            }
        }

        let detectedKind = Self.sniffFileKind(url: canonical, head: head)
        return FileMetadataReport(
            url: canonical,
            fileSize: st.st_size >= 0 ? UInt64(st.st_size) : 0,
            allocatedBytes: allocatedBytes,
            permissionsOctal: modeOctal,
            uid: st.st_uid,
            gid: st.st_gid,
            flags: flagNames,
            createdAt: created,
            modifiedAt: modified,
            generation: generation,
            sha256: digestHex,
            detectedKind: detectedKind
        )
    }

    private static func bsdFlagNames(_ value: UInt32) -> [String] {
        let names: [(UInt32, String)] = [
            (UInt32(UF_IMMUTABLE), "uchg"),
            (UInt32(UF_APPEND), "uappnd"),
            (UInt32(UF_HIDDEN), "hidden"),
            (UInt32(UF_NODUMP), "nodump"),
            (UInt32(SF_IMMUTABLE), "schg"),
            (UInt32(SF_APPEND), "sappnd"),
            (UInt32(SF_RESTRICTED), "restricted")
        ]
        return names.filter { value & $0.0 != 0 }.map(\.1)
    }

    private static func sniffFileKind(url: URL, head: Data) -> DetectedFileKind {
        if SQLiteFamilyManager.isSQLiteHeader(head) { return .sqlite }
        if head.count >= 8 && head.prefix(7).elementsEqual("bplist0".utf8) { return .binaryPlist }
        if MachOParser.isMachO(head) { return .machO }
        if MediaReader.opensAsMediaByDefault(fileName: url.lastPathComponent) { return .media }
        if DocumentCodec.looksLikeStoredPlist(head) { return .xmlPlist }
        if head.isEmpty { return .text }
        if !head.contains(0) {
            let trimmed = DocumentCodec.utf8Prefix(head, limit: head.count)
            if String(data: trimmed, encoding: .utf8) != nil { return .text }
        }
        return .binary
    }
}
