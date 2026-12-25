// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (BinaryPlist.swift) — minimal binary property-list writer with NSKeyedArchiver UID support.
import Foundation

public enum BPValue: Sendable {
    case dict([(String, BPValue)])
    case array([BPValue])
    case string(String)
    case int(Int)
    case bool(Bool)
    case uid(Int)
}

public enum BinaryPlistEncoder {
    public static func encode(_ root: BPValue) -> Data {
        var nodes: [BPValue] = []
        var refs: [[Int]] = []

        func register(_ value: BPValue) -> Int {
            let index = nodes.count
            nodes.append(value)
            refs.append([])
            switch value {
            case .dict(let pairs):
                var childRefs: [Int] = []
                childRefs.reserveCapacity(pairs.count * 2)
                for (key, _) in pairs { childRefs.append(register(.string(key))) }
                for (_, child) in pairs { childRefs.append(register(child)) }
                refs[index] = childRefs
            case .array(let items):
                refs[index] = items.map { register($0) }
            default:
                break
            }
            return index
        }

        let top = register(root)
        let refSize = nodes.count < 256 ? 1 : 2

        func beBytes(_ value: Int, _ count: Int) -> [UInt8] {
            var out: [UInt8] = []
            out.reserveCapacity(count)
            for shift in stride(from: (count - 1) * 8, through: 0, by: -8) {
                out.append(UInt8((value >> shift) & 0xFF))
            }
            return out
        }

        func marker(_ base: UInt8, _ count: Int) -> [UInt8] {
            if count < 15 { return [base | UInt8(count)] }
            if count < 65536 {
                return [base | 0x0F, 0x11, UInt8((count >> 8) & 0xFF), UInt8(count & 0xFF)]
            }
            return [
                base | 0x0F, 0x12,
                UInt8((count >> 24) & 0xFF),
                UInt8((count >> 16) & 0xFF),
                UInt8((count >> 8) & 0xFF),
                UInt8(count & 0xFF)
            ]
        }

        var body = Data("bplist00".utf8)
        var offsets: [Int] = []
        offsets.reserveCapacity(nodes.count)

        for (index, node) in nodes.enumerated() {
            offsets.append(body.count)
            switch node {
            case .dict:
                let childRefs = refs[index]
                let count = childRefs.count / 2
                body.append(contentsOf: marker(0xD0, count))
                for ref in childRefs {
                    body.append(contentsOf: beBytes(ref, refSize))
                }
            case .array:
                let childRefs = refs[index]
                body.append(contentsOf: marker(0xA0, childRefs.count))
                for ref in childRefs {
                    body.append(contentsOf: beBytes(ref, refSize))
                }
            case .string(let text):
                if text.unicodeScalars.allSatisfy({ $0.isASCII }) {
                    let bytes = Array(text.utf8)
                    body.append(contentsOf: marker(0x50, bytes.count))
                    body.append(contentsOf: bytes)
                } else {
                    let units = Array(text.utf16)
                    body.append(contentsOf: marker(0x60, units.count))
                    for unit in units {
                        body.append(UInt8((unit >> 8) & 0xFF))
                        body.append(UInt8(unit & 0xFF))
                    }
                }
            case .int(let value):
                let v = max(0, value)
                if v < 0x100 {
                    body.append(contentsOf: [0x10, UInt8(v)])
                } else if v < 0x10000 {
                    body.append(0x11)
                    body.append(contentsOf: beBytes(v, 2))
                } else if v < 0x1_0000_0000 {
                    body.append(0x12)
                    body.append(contentsOf: beBytes(v, 4))
                } else {
                    body.append(0x13)
                    body.append(contentsOf: beBytes(v, 8))
                }
            case .bool(let value):
                body.append(value ? 0x09 : 0x08)
            case .uid(let value):
                let bytes: [UInt8]
                if value < 0x100 {
                    bytes = [UInt8(value)]
                } else if value < 0x1_0000 {
                    bytes = beBytes(value, 2)
                } else if value < 0x1_0000_0000 {
                    bytes = beBytes(value, 4)
                } else {
                    bytes = beBytes(value, 8)
                }
                body.append(0x80 | UInt8(bytes.count - 1))
                body.append(contentsOf: bytes)
            }
        }

        let offsetTableOffset = body.count
        let offsetSize = offsetTableOffset < 0x100 ? 1 : (offsetTableOffset < 0x10000 ? 2 : 4)
        let table: [UInt8] = offsets.flatMap { beBytes($0, offsetSize) }

        var trailer = Data(repeating: 0, count: 6)
        trailer.append(UInt8(offsetSize))
        trailer.append(UInt8(refSize))
        trailer.append(contentsOf: beBytes(nodes.count, 8))
        trailer.append(contentsOf: beBytes(top, 8))
        trailer.append(contentsOf: beBytes(offsetTableOffset, 8))

        var out = body
        out.append(contentsOf: table)
        out.append(trailer)
        return out
    }
}
