//
//  BytePatchModels.swift
//  Osmium
//
//  Domain models for generation-verified hex reading, search, and fixed-length
//  in-place byte patching.
//

import Foundation

public struct BytePatchRun: Sendable, Equatable, Hashable {
    public let offset: UInt64
    public let data: Data

    public init(offset: UInt64, data: Data) {
        self.offset = offset
        self.data = data
    }
}

public struct BytePatchPlan: Sendable, Equatable {
    public let expectedGeneration: FileGenerationStamp
    public let runs: [BytePatchRun]
    public let totalChangedBytes: Int

    public init(
        expectedGeneration: FileGenerationStamp,
        runs: [BytePatchRun],
        totalChangedBytes: Int
    ) {
        self.expectedGeneration = expectedGeneration
        self.runs = runs
        self.totalChangedBytes = totalChangedBytes
    }
}

public struct BytePatchReceipt: Sendable, Equatable {
    public let newGeneration: FileGenerationStamp
    public let patchedByteCount: Int
    public let appliedRuns: [BytePatchRun]
    public let commitReceipt: EditorCommitReceipt?

    public init(
        newGeneration: FileGenerationStamp,
        patchedByteCount: Int,
        appliedRuns: [BytePatchRun],
        commitReceipt: EditorCommitReceipt? = nil
    ) {
        self.newGeneration = newGeneration
        self.patchedByteCount = patchedByteCount
        self.appliedRuns = appliedRuns
        self.commitReceipt = commitReceipt
    }
}

public struct HexPageData: Sendable, Equatable {
    public let offset: UInt64
    public let bytes: Data
    public let generation: FileGenerationStamp

    public init(offset: UInt64, bytes: Data, generation: FileGenerationStamp) {
        self.offset = offset
        self.bytes = bytes
        self.generation = generation
    }
}

public struct HexSearchResult: Sendable, Equatable {
    public let foundOffset: UInt64?
    public let searchedFrom: UInt64
    public let generation: FileGenerationStamp

    public init(foundOffset: UInt64?, searchedFrom: UInt64, generation: FileGenerationStamp) {
        self.foundOffset = foundOffset
        self.searchedFrom = searchedFrom
        self.generation = generation
    }
}

public protocol BytePatchProtocol: Sendable {
    func captureGeneration(at url: URL) throws -> FileGenerationStamp
    func readRange(
        at url: URL,
        offset: UInt64,
        length: Int,
        expectedGeneration: FileGenerationStamp
    ) throws -> HexPageData
    func search(
        at url: URL,
        needle: Data,
        from offset: UInt64,
        expectedGeneration: FileGenerationStamp,
        isCancelled: (@Sendable () -> Bool)?
    ) throws -> HexSearchResult
    func applyPatch(
        to url: URL,
        plan: BytePatchPlan,
        context: EditorWriteContext?,
        journalBridge: (any EditorJournalBridge)?
    ) async throws -> BytePatchReceipt
}
