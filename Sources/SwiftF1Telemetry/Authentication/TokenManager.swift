import Foundation

/// A login task only produces a candidate. The actor commits it once, on
/// behalf of a still-active caller, after checking cancellation and logout.
actor TokenManager: CustomReflectable {
    nonisolated var customMirror: Mirror { Mirror(self, children: [:]) }

    private var source: F1Authentication.Source?
    private let persistence: PersistentLogin?
    private let login: @Sendable (String, String) async throws -> String
    private var current: SubscriptionToken?
    private var pending: Task<SubscriptionToken, Error>?
    private var waiters: Set<UUID> = []
    var waiterCount: Int { waiters.count }
    private var downloads: [UUID: Task<HTTPResponse, Error>] = [:]
    private var needsRefresh = false

    init(authentication: F1Authentication, store: (any TokenStore)? = nil,
         login: @escaping @Sendable (String, String) async throws -> String) {
        let source = authentication.resolved.source
        self.source = source
        if case let .account(username, true, _) = source {
            persistence = PersistentLogin(username: username, store: store)
        } else {
            persistence = nil
        }
        self.login = login
    }

    func checkActive() throws {
        if let persistence, persistence.epoch != persistence.account.epoch { deactivate() }
        guard source != nil else { throw F1AuthenticationError.signedOut }
    }

    private func deactivate() {
        source = nil
        for download in downloads.values { download.cancel() }
        downloads.removeAll()
        current = nil
        pending?.cancel()
        pending = nil
        waiters.removeAll()
    }

    /// Register before starting the first attempt so logout also cancels work
    /// already waiting in URLSession or sleeping between attempts.
    func withActiveDownload(_ operation: @escaping @Sendable () async throws -> HTTPResponse) async throws -> HTTPResponse {
        try checkActive()
        try Task.checkCancellation()
        let id = UUID()
        let task = Task { try await operation() }
        downloads[id] = task
        defer { downloads[id] = nil }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        try checkActive()
        try Task.checkCancellation()
        return try result.get()
    }

    func logout() throws {
        deactivate()
        if let persistence {
            try persistence.account.invalidate(persistence.store, epoch: persistence.epoch)
        }
    }

    func token() async throws -> SubscriptionToken? {
        try Task.checkCancellation()
        try checkActive()
        guard let source else { throw F1AuthenticationError.signedOut }
        if case .anonymous = source { return nil }
        if let current, !current.expired { return current }
        if pending == nil, let saved = try persistence?.validToken() {
            current = saved
            return saved
        }

        let refresh = needsRefresh || current != nil
        let task = pending ?? Task {
            try await Self.obtainToken(source, refresh: refresh, login: login)
        }
        pending = task
        let id = UUID()
        waiters.insert(id)
        defer { leave(id) }
        let candidate = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.leave(id) }
        }
        try Task.checkCancellation()
        try checkActive()
        // The first waiter owns the commit. Later waiters must not resurrect
        // a token already rejected by an earlier archive response.
        guard waiters.contains(id) else { return try await token() }
        guard !candidate.expired else { throw F1AuthenticationError.invalidToken }
        let token = try persistence?.validToken(orSave: candidate) ?? candidate
        pending = nil
        waiters.removeAll()
        current = token
        needsRefresh = false
        return token
    }

    private func leave(_ id: UUID) {
        guard waiters.remove(id) != nil, waiters.isEmpty else { return }
        pending?.cancel()
        pending = nil
    }

    func reject(_ token: SubscriptionToken) throws {
        try checkActive()
        if case .fixed = source { throw F1AuthenticationError.invalidToken }
        guard current?.generation == token.generation else { return }
        current = nil
        needsRefresh = true
        try persistence?.reject(token)
    }

    private static func obtainToken(
        _ source: F1Authentication.Source, refresh: Bool,
        login: @Sendable (String, String) async throws -> String
    ) async throws -> SubscriptionToken {
        do {
            try Task.checkCancellation()
            switch source {
            case .fixed(let value):
                return try SubscriptionToken(value)
            case .provider(let load):
                let supplied = try SubscriptionToken(await load(refresh))
                try Task.checkCancellation()
                return supplied.expired && !refresh ? try SubscriptionToken(await load(true)) : supplied
            case .account(let username, _, let password):
                let secret = try await password()
                try Task.checkCancellation()
                return try SubscriptionToken(await login(username, secret), requireExpiry: true)
            case .anonymous, .environment:
                throw F1AuthenticationError.missingCredentials
            }
        } catch let error as F1AuthenticationError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw F1AuthenticationError.providerFailed
        }
    }
}
