//
//  MediaReaderModels.swift
//  Osmium
//
//  Domain models for generation-validated streaming media reading.
//

import Foundation

public struct MediaStreamDescriptor: Sendable, Equatable, Hashable {
    public let fileName: String
    public let contentType: String
    public let size: UInt64

    public init(fileName: String, contentType: String, size: UInt64) {
        self.fileName = fileName
        self.contentType = contentType
        self.size = size
    }
}

public struct MediaReadChunk: Sendable, Equatable {
    public let offset: UInt64
    public let data: Data
    public let generation: FileGenerationStamp

    public init(offset: UInt64, data: Data, generation: FileGenerationStamp) {
        self.offset = offset
        self.data = data
        self.generation = generation
    }
}

public protocol MediaRangeReaderProtocol: Sendable {
    var size: UInt64 { get }
    var originGeneration: FileGenerationStamp { get }
    func read(offset: UInt64, length: Int) throws -> Data
}
