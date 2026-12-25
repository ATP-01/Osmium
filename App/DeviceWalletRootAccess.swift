import Foundation

struct DeviceWalletRootAccess: WalletPassesRootAccess {
    let provider: (any WalletPassesRootAccess)?

    func acquireCardsRoot(forWrite: Bool) async throws -> WalletAuthorizedRootLease {
        #if targetEnvironment(simulator)
        throw WalletError.capabilityUnavailable(.simulatorUnsupported)
        #else
        guard let provider else {
            throw WalletError.capabilityUnavailable(.authorizationRequired(detail: "尚未接入已授权的 Wallet 目录。"))
        }
        let lease = try await provider.acquireCardsRoot(forWrite: forWrite)
        guard lease.origin.isRealDevicePassesRoot else {
            await provider.releaseCardsRoot(lease)
            throw WalletError.capabilityUnavailable(.backendUnavailable(detail: "仅支持本机 Wallet 目录。"))
        }
        return lease
        #endif
    }

    func releaseCardsRoot(_ lease: WalletAuthorizedRootLease) async {
        await provider?.releaseCardsRoot(lease)
    }
}
