import Foundation
import Crypto

/// Serialize Keychain transactions across clients in this process. No network
/// operation or application callback runs under the lock.
final class AccountTokens: @unchecked Sendable {
    private static let registry = Registry()
    private final class Registry: @unchecked Sendable {
        private struct Entry { weak var account: AccountTokens? }
        private let lock = NSLock()
        private var entries: [Data: Entry] = [:]

        func account(for username: String) -> AccountTokens {
            let key = Data(SHA256.hash(data: Data(username.utf8)))
            return lock.withLock {
                if let account = entries[key]?.account { return account }
                entries = entries.filter { $0.value.account != nil }
                let account = AccountTokens()
                entries[key] = Entry(account: account)
                return account
            }
        }
    }

    static func shared(for username: String) -> AccountTokens {
        registry.account(for: username)
    }

    private let lock = NSLock()
    private var generation = UUID()
    var epoch: UUID { lock.withLock { generation } }

    func invalidate(_ store: any TokenStore, epoch: UUID? = nil) throws {
        try lock.withLock {
            if let epoch, epoch != generation { return }
            try store.remove()
            generation = UUID()
        }
    }

    func transaction<T>(epoch: UUID, _ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard epoch == generation else { throw F1AuthenticationError.signedOut }
            return try body()
        }
    }
}

/// A stale client must never delete a newer token or undo an explicit logout.
struct PersistentLogin: Sendable {
    let store: any TokenStore
    let account: AccountTokens
    let epoch: UUID

    init(username: String, store: (any TokenStore)?) {
        self.store = store ?? KeychainTokenStore(username: username)
        account = AccountTokens.shared(for: username)
        epoch = account.epoch
    }

    func validToken(orSave candidate: SubscriptionToken? = nil) throws -> SubscriptionToken? {
        try account.transaction(epoch: epoch) {
            if let value = try store.read() {
                if let token = try? SubscriptionToken(value, requireExpiry: true), !token.expired {
                    return token
                }
                try store.remove()
            }
            if let candidate { try store.save(candidate.value) }
            return candidate
        }
    }

    func reject(_ token: SubscriptionToken) throws {
        try account.transaction(epoch: epoch) {
            if try store.read() == token.value { try store.remove() }
        }
    }
}
