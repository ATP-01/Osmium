import Foundation

public actor JSONJournalStore: JournalStoreProtocol {
    private let paths: StoragePaths

    public init(paths: StoragePaths) {
        self.paths = paths
    }

    public func save(_ journal: WriteTransactionJournal) async throws {
        try paths.ensureDirectoriesExist()
        let url = journalFileURL(for: journal.id)
        let data = try AtomicFileIO.makeEncoder().encode(journal)
        try AtomicFileIO.writeAtomically(data, to: url)
    }

    public func journal(id: UUID) async throws -> WriteTransactionJournal? {
        let url = journalFileURL(for: id)
        let fm = FileManager()
        guard fm.fileExists(atPath: url.path) else {
            return nil
        }
        let data = try Data(contentsOf: url, options: .uncached)
        return try AtomicFileIO.makeDecoder().decode(WriteTransactionJournal.self, from: data)
    }

    public func allJournals() async throws -> [WriteTransactionJournal] {
        let fm = FileManager()
        guard fm.fileExists(atPath: paths.journalDirectory.path) else {
            return []
        }
        let urls = try fm.contentsOfDirectory(
            at: paths.journalDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let decoder = AtomicFileIO.makeDecoder()
        var journals: [WriteTransactionJournal] = []
        for url in urls where url.pathExtension == "json" {
            let data = try Data(contentsOf: url, options: .uncached)
            let decoded = try decoder.decode(WriteTransactionJournal.self, from: data)
            journals.append(decoded)
        }
        return journals.sorted { $0.createdAt > $1.createdAt }
    }

    public func incompleteJournals() async throws -> [WriteTransactionJournal] {
        try await allJournals()
            .filter { $0.phase.isIncomplete }
            .sorted { $0.createdAt < $1.createdAt }
    }

    public func blockedJournals() async throws -> [WriteTransactionJournal] {
        try await allJournals()
            .filter { $0.needsManualResolution }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    public func blockedJournal(for assetID: String) async throws -> WriteTransactionJournal? {
        try await blockedJournals().first { $0.assetID == assetID }
    }

    private func journalFileURL(for id: UUID) -> URL {
        paths.journalDirectory.appendingPathComponent("\(id.uuidString).json")
    }
}
