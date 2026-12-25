// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (GestaltDocument.swift, SystemSettingsStore.swift) — Copyright (C) 2026 huamidev (GPL-3.0-only)
import CoreFoundation
import Foundation

public enum PlistValueKind: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case string = "String"
    case integer = "Integer"
    case real = "Real"
    case boolean = "Boolean"
    case data = "Data"
    case array = "Array"
    case dictionary = "Dictionary"
    case date = "Date"

    public var id: String { rawValue }

    public static func detect(_ value: Any) -> Self {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .boolean
            }
            return CFNumberIsFloatType(unsafeBitCast(number, to: CFNumber.self)) ? .real : .integer
        }
        if value is Date { return .date }
        if value is Data { return .data }
        if value is [String: Any] { return .dictionary }
        if value is [Any] { return .array }
        return .string
    }

    public func parse(_ text: String) throws -> Any {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .string:
            return text
        case .integer:
            if let value = Int64(trimmed) { return NSNumber(value: value) }
            guard let value = UInt64(trimmed) else {
                throw SystemTweaksError.invalidValue("Enter a valid whole number.")
            }
            return NSNumber(value: value)
        case .real:
            guard let value = Double(trimmed), value.isFinite else {
                throw SystemTweaksError.invalidValue("Enter a finite decimal number.")
            }
            return NSNumber(value: value)
        case .boolean:
            switch trimmed.lowercased() {
            case "true", "1": return NSNumber(value: true)
            case "false", "0": return NSNumber(value: false)
            default:
                throw SystemTweaksError.invalidValue("Use true or false for a Boolean value.")
            }
        case .date:
            let pattern = #"^[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:[Zz]|[+-][0-9]{2}:?[0-9]{2})$"#
            guard trimmed.range(of: pattern, options: .regularExpression) != nil else {
                throw SystemTweaksError.invalidValue("Enter an ISO 8601 date, such as 2026-11-09T12:00:00Z.")
            }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let value = formatter.date(from: trimmed) { return value }
            formatter.formatOptions = [.withInternetDateTime]
            guard let value = formatter.date(from: trimmed) else {
                throw SystemTweaksError.invalidValue("Enter an ISO 8601 date, such as 2026-11-09T12:00:00Z.")
            }
            return value
        case .data:
            guard let value = Data(base64Encoded: trimmed.filter { !$0.isWhitespace }) else {
                throw SystemTweaksError.invalidValue("Enter valid Base64 data.")
            }
            return value
        case .array, .dictionary:
            let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\">\(text)</plist>"
            guard let value = try? PropertyListSerialization.propertyList(from: Data(xml.utf8), options: [], format: nil),
                  (self == .array && value is [Any]) || (self == .dictionary && value is [String: Any]) else {
                throw SystemTweaksError.invalidValue("Enter an XML plist array or dictionary fragment.")
            }
            return value
        }
    }

    public func text(for value: Any) -> String {
        switch self {
        case .boolean:
            return (value as? NSNumber)?.boolValue == true ? "true" : "false"
        case .date:
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return (value as? Date).map { formatter.string(from: $0) } ?? ""
        case .data:
            return (value as? Data)?.base64EncodedString() ?? ""
        case .array, .dictionary:
            guard let data = try? PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0),
                  let xml = String(data: data, encoding: .utf8),
                  let start = xml.range(of: "<plist version=\"1.0\">"),
                  let end = xml.range(of: "</plist>", options: .backwards) else {
                return ""
            }
            return String(xml[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        default:
            return String(describing: value)
        }
    }

    public static func valuesEqual(_ a: Any, _ b: Any) -> Bool {
        let kind = detect(a)
        guard kind == detect(b) else { return false }
        switch kind {
        case .dictionary:
            guard let left = a as? [String: Any], let right = b as? [String: Any], left.count == right.count else {
                return false
            }
            return left.allSatisfy { key, value in
                right[key].map { valuesEqual(value, $0) } ?? false
            }
        case .array:
            guard let left = a as? [Any], let right = b as? [Any], left.count == right.count else {
                return false
            }
            return zip(left, right).allSatisfy { valuesEqual($0.0, $0.1) }
        case .integer:
            guard let left = a as? NSNumber, let right = b as? NSNumber else { return false }
            return left.compare(right) == .orderedSame
        case .real:
            guard let left = (a as? NSNumber)?.doubleValue,
                  let right = (b as? NSNumber)?.doubleValue else { return false }
            return left == right || (left.isNaN && right.isNaN)
        case .boolean:
            return (a as? NSNumber)?.boolValue == (b as? NSNumber)?.boolValue
        case .data:
            return (a as? Data) == (b as? Data)
        case .date:
            return (a as? Date) == (b as? Date)
        case .string:
            return (a as? String) == (b as? String)
        }
    }
}

/// Binary-plist-backed Sendable wrapper that preserves exact plist types
/// (`Boolean` vs `Integer` vs `Real` vs `UInt64` vs `Data` vs `Date` vs collections).
public struct PlistTypedValue: Codable, Sendable, Equatable, Hashable {
    public let kind: PlistValueKind
    public let encodedBox: Data

    public init(rawValue: Any) throws {
        guard PropertyListSerialization.propertyList(["v": rawValue], isValidFor: .binary) else {
            throw SystemTweaksError.invalidPlist("Value is not a valid binary property list object.")
        }
        self.kind = PlistValueKind.detect(rawValue)
        self.encodedBox = try PropertyListSerialization.data(
            fromPropertyList: ["v": rawValue],
            format: .binary,
            options: 0
        )
    }

    public static func boolean(_ value: Bool) -> PlistTypedValue {
        try! PlistTypedValue(rawValue: NSNumber(value: value))
    }

    public static func integer(_ value: Int64) -> PlistTypedValue {
        try! PlistTypedValue(rawValue: NSNumber(value: value))
    }

    public static func unsignedInteger(_ value: UInt64) -> PlistTypedValue {
        try! PlistTypedValue(rawValue: NSNumber(value: value))
    }

    public static func real(_ value: Double) -> PlistTypedValue {
        try! PlistTypedValue(rawValue: NSNumber(value: value))
    }

    public static func string(_ value: String) -> PlistTypedValue {
        try! PlistTypedValue(rawValue: value)
    }

    public static func data(_ value: Data) -> PlistTypedValue {
        try! PlistTypedValue(rawValue: value)
    }

    public static func date(_ value: Date) -> PlistTypedValue {
        try! PlistTypedValue(rawValue: value)
    }

    public static func array(_ values: [Any]) throws -> PlistTypedValue {
        try PlistTypedValue(rawValue: values)
    }

    public static func dictionary(_ values: [String: Any]) throws -> PlistTypedValue {
        try PlistTypedValue(rawValue: values)
    }

    public func decodeRaw() throws -> Any {
        guard let root = try PropertyListSerialization.propertyList(from: encodedBox, options: [], format: nil) as? [String: Any],
              let value = root["v"] else {
            throw SystemTweaksError.invalidPlist("Corrupt typed plist box.")
        }
        return value
    }

    public var boolValue: Bool? {
        guard kind == .boolean, let num = try? decodeRaw() as? NSNumber else { return nil }
        return num.boolValue
    }

    public var int64Value: Int64? {
        guard kind == .integer, let num = try? decodeRaw() as? NSNumber else { return nil }
        return num.int64Value
    }

    public var doubleValue: Double? {
        guard kind == .real || kind == .integer, let num = try? decodeRaw() as? NSNumber else { return nil }
        return num.doubleValue
    }

    public var stringValue: String? {
        guard kind == .string else { return nil }
        return try? decodeRaw() as? String
    }

    public var formattedDescription: String {
        guard let raw = try? decodeRaw() else { return "<corrupt>" }
        if let bytes = raw as? Data { return "\(bytes.count) bytes" }
        return kind.text(for: raw)
    }

    public static func == (lhs: PlistTypedValue, rhs: PlistTypedValue) -> Bool {
        guard lhs.kind == rhs.kind else { return false }
        if lhs.encodedBox == rhs.encodedBox { return true }
        guard let a = try? lhs.decodeRaw(), let b = try? rhs.decodeRaw() else { return false }
        return PlistValueKind.valuesEqual(a, b)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(encodedBox)
    }
}

/// Explicitly distinguishes a missing key (`.absent`) from a present key whose value is
/// `false`, `0`, `""`, or an empty collection.
public enum OriginalPlistEntry: Codable, Sendable, Equatable, Hashable {
    case absent
    case present(PlistTypedValue)

    public init(rawValue: Any?) throws {
        if let rawValue {
            self = .present(try PlistTypedValue(rawValue: rawValue))
        } else {
            self = .absent
        }
    }

    public var existed: Bool {
        if case .present = self { return true }
        return false
    }

    public var typedValue: PlistTypedValue? {
        if case .present(let value) = self { return value }
        return nil
    }

    public func decodeRaw() throws -> Any? {
        switch self {
        case .absent: return nil
        case .present(let value): return try value.decodeRaw()
        }
    }
}
