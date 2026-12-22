import Foundation

/// One sign-in per client, even when several streams need a new token at once.
actor TokenManager {
    private let source: F1Authentication.Source
    private let store: (any TokenStore)?
    private let login: @Sendable (String, String) async throws -> String
    private var current: SubscriptionToken?
    private var pending: Task<SubscriptionToken, Error>?
    private var needsRefresh = false

    init(authentication: F1Authentication, store: (any TokenStore)? = nil,
         login: @escaping @Sendable (String, String) async throws -> String) {
        let source: F1Authentication.Source
        if case .environment = authentication.source {
            source = F1Authentication.fromEnvironment(ProcessInfo.processInfo.environment).source
        } else {
            source = authentication.source
        }
        self.source = source
        if case let .account(username, true, _) = source {
            self.store = store ?? KeychainTokenStore(username: username)
        } else {
            self.store = nil
        }
        self.login = login
    }

    func token() async throws -> SubscriptionToken? {
        if case .anonymous = source { return nil }
        if let current, !current.expired { return current }
        if let pending { return try await pending.value }
        let task = Task {
            defer { pending = nil }
            let token = try await obtainToken(refresh: needsRefresh || current != nil)
            current = token
            needsRefresh = false
            return token
        }
        pending = task
        return try await task.value
    }

    func reject(_ token: SubscriptionToken) throws {
        if case .fixed = source { throw F1AuthenticationError.invalidToken }
        // A late 401 must not invalidate a newer generation.
        guard current?.generation == token.generation else { return }
        current = nil
        needsRefresh = true
        try store?.remove()
    }

    private func obtainToken(refresh: Bool) async throws -> SubscriptionToken {
        do {
            let token: SubscriptionToken
            switch source {
            case .fixed(let value):
                token = try SubscriptionToken(value)
            case .provider(let load):
                let supplied = try SubscriptionToken(await load(refresh))
                token = supplied.expired && !refresh ? try SubscriptionToken(await load(true)) : supplied
            case .account(let username, _, let password):
                if !refresh, let value = try store?.read() {
                    if let saved = try? SubscriptionToken(value, requireExpiry: true), !saved.expired {
                        return saved
                    }
                    try store?.remove()
                }
                token = try SubscriptionToken(await login(username, password()), requireExpiry: true)
                if !token.expired { try store?.save(token.value) }
            case .anonymous, .environment:
                throw F1AuthenticationError.missingCredentials
            }
            guard !token.expired else { throw F1AuthenticationError.invalidToken }
            return token
        } catch let error as F1AuthenticationError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw F1AuthenticationError.providerFailed
        }
    }
}
