import Foundation
import Observation

@MainActor
@Observable
public final class WriteValidationViewModel {
    private let container: AppContainer

    public let relativePath: String
    public private(set) var asset: Asset
    public private(set) var originalText: String = ""
    public var draftText: String = ""
    public private(set) var snapshot: FileSnapshot = .absent
    public private(set) var versions: [VersionRecord] = []
    public private(set) var blockedJournal: WriteTransactionJournal?

    public private(set) var isLoading = false
    public private(set) var isWriting = false
    public private(set) var pendingDiff: TextDiff?
    public private(set) var lastReceipt: WriteReceipt?
    public var errorMessage: String?

    private var activeIdempotencyKey: String?

    public init(relativePath: String, container: AppContainer) {
        self.relativePath = relativePath
        self.asset = Asset.validationFile(relativePath: relativePath)
        self.container = container
    }

    public var isNewFile: Bool {
        !snapshot.existed
    }

    public var hasUnsavedChanges: Bool {
        isNewFile || draftText != originalText
    }

    public var isBlocked: Bool {
        blockedJournal != nil
    }

    public func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let loaded = try await container.writeValidationUseCase.loadFile(relativePath: relativePath)
            asset = loaded.asset
            originalText = loaded.text
            draftText = loaded.text
            snapshot = loaded.snapshot
            versions = loaded.versions
            blockedJournal = loaded.blockedJournal
            activeIdempotencyKey = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func revertDraft() {
        draftText = originalText
        activeIdempotencyKey = nil
    }

    public func prepareReview() async -> Bool {
        errorMessage = nil
        do {
            let diff = try await container.writeValidationUseCase.previewDiff(
                relativePath: relativePath,
                newText: draftText
            )
            pendingDiff = diff
            activeIdempotencyKey = UUID().uuidString
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    public func commitWrite() async -> Bool {
        guard !isWriting else { return false }
        isWriting = true
        errorMessage = nil
        defer { isWriting = false }

        let key = activeIdempotencyKey ?? UUID().uuidString
        activeIdempotencyKey = key

        do {
            let plan = WritePlan(
                idempotencyKey: key,
                asset: asset,
                relativePath: relativePath,
                expectedBaseExisted: snapshot.existed,
                expectedBaseHash: snapshot.sha256,
                newContent: Data(draftText.utf8)
            )
            let receipt = try await container.writeValidationUseCase.writeFile(plan: plan)
            lastReceipt = receipt
            pendingDiff = nil
            await container.refreshAll()
            await load()
            return true
        } catch {
            errorMessage = error.localizedDescription
            await container.refreshAll()
            return false
        }
    }
}
