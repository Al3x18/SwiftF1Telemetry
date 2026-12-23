import Foundation
import Testing
@testable import SwiftF1Telemetry

private let indexRequest = HTTPRequest(url: URL(string: "https://livetiming.formula1.com/static/2024/Index.json")!, timeout: 10)

private actor ArchiveStub: HTTPClient {
    var headers: [String?] = []
    let status: Int

    init(_ status: Int = 401) { self.status = status }

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        let header = request.headers["Authorization"]
        headers.append(header)
        return HTTPResponse(statusCode: header == "Bearer fresh" ? 200 : status, headers: [:], body: Data())
    }
}

private actor Provider {
    var calls: [Bool] = []
    func token(refresh: Bool) async throws -> String {
        calls.append(refresh)
        try await Task.sleep(for: .milliseconds(5))
        return refresh ? "fresh" : "old"
    }
}

private func archive(_ auth: F1Authentication, _ stub: ArchiveStub) -> ArchiveHTTPClient {
    ArchiveHTTPClient(transport: stub, tokens: TokenManager(authentication: auth) { _, _ in
        Issue.record("Unexpected native login")
        throw F1AuthenticationError.signInFailed
    })
}

@Test func concurrentRejectionsShareOneRefresh() async throws {
    let provider = Provider()
    let stub = ArchiveStub()
    let client = archive(.provider { try await provider.token(refresh: $0) }, stub)
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<20 {
            group.addTask {
                let response = try await client.execute(indexRequest)
                #expect(response.statusCode == 200)
            }
        }
        try await group.waitForAll()
    }
    #expect(await provider.calls == [false, true])
    let headers = await stub.headers
    #expect(headers.first == "Bearer old")
    #expect(headers.filter { $0 == "Bearer fresh" }.count == 20)
}

@Test func repeatedUnauthorizedStopsAfterOneRenewal() async {
    let stub = ArchiveStub()
    let client = archive(.provider { _ in "rejected" }, stub)
    await #expect(throws: F1AuthenticationError.invalidToken) { try await client.execute(indexRequest) }
    #expect(await stub.headers.count == 2)
}

@Test func fixedTokenNeverRetriedAndEnvironmentPrefersToken() async {
    let stub = ArchiveStub()
    let auth = F1Authentication.fromEnvironment { ["F1_USERNAME": "test", "F1_PASSWORD": "fake", "F1_TOKEN": "old"] }
    let client = archive(auth, stub)
    await #expect(throws: F1AuthenticationError.invalidToken) { try await client.execute(indexRequest) }
    #expect(await stub.headers == ["Bearer old"])
}

@Test func deniedAccessDoesNotTriggerSignIn() async {
    let stub = ArchiveStub(403)
    let client = archive(.provider { _ in "old" }, stub)
    await #expect(throws: F1AuthenticationError.forbidden) { try await client.execute(indexRequest) }
    #expect(await stub.headers.count == 1)
}

@Test func archiveRejectsForeignOriginAndUnsafeHeaders() async {
    let stub = ArchiveStub()
    let client = archive(.token("old"), stub)
    for url in ["http://livetiming.formula1.com/", "https://livetiming.formula1.com.invalid/",
                "https://livetiming.formula1.com:444/"] {
        await #expect(throws: F1TelemetryError.self) {
            try await client.execute(HTTPRequest(url: URL(string: url)!, timeout: 10))
        }
    }
    await #expect(throws: F1AuthenticationError.invalidToken) {
        try await archive(.token("a\r\nb"), stub).execute(indexRequest)
    }
    #expect(await stub.headers.isEmpty)
}

@Test func discoveryReportsMissingCredentialsAndSkipsLoginOnCacheHit() async throws {
    let stub = ArchiveStub()
    let cache = MockCacheStore()
    let backend = DefaultBackend(httpClient: archive(.anonymous, stub), cacheStore: cache, configuration: .default)
    await #expect(throws: F1AuthenticationError.missingCredentials) { try await backend.availableYears() }
    await #expect(throws: F1AuthenticationError.missingCredentials) { try await backend.availableEvents(in: 2024) }
    #expect(await stub.headers == [nil, nil])
    try await cache.save(Data(#"{"Year":2024,"Meetings":[]}"#.utf8), for: CacheKey(yearIndex: 2024))
    let cached = DefaultBackend(
        httpClient: archive(.credentials(username: "test", password: "fake"), stub),
        cacheStore: cache, configuration: .default
    )
    #expect(try await cached.availableEvents(in: 2024).isEmpty)
    #expect(await stub.headers.count == 2)
}

@Test func optionalDataPreservesAuthenticationFailures() async throws {
    await #expect(throws: F1AuthenticationError.invalidToken) {
        try await optionalArchiveData(allowForbidden: true) { () -> String in throw F1AuthenticationError.invalidToken }
    }
    let historical = try await optionalArchiveData(allowForbidden: true) { () -> String in throw F1AuthenticationError.forbidden }
    #expect(historical == nil)
}

func mockJWT(_ claims: [String: Any]) throws -> String {
    "header." + (try JSONSerialization.data(withJSONObject: claims)).base64URL + ".signature"
}

@Test func expiredJWTIsReplacedBeforeDownload() async throws {
    let expired = try mockJWT(["exp": 1])
    let stub = ArchiveStub()
    let client = archive(.provider { refresh in refresh ? "fresh" : expired }, stub)
    _ = try await client.execute(indexRequest)
    #expect(await stub.headers == ["Bearer fresh"])
    await #expect(throws: F1AuthenticationError.invalidToken) {
        try await archive(.token(expired), stub).execute(indexRequest)
    }
}

private final class FakeStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    func read() -> String? { lock.withLock { token } }
    func save(_ value: String) { lock.withLock { token = value } }
    func remove() { lock.withLock { token = nil } }
}

@Test func nativeLoginPersistsOnlyUnexpiredTokensAndReusesAcrossClients() async throws {
    let store = FakeStore()
    store.save(try mockJWT(["exp": 1]))
    let fresh = try mockJWT(["exp": Date().timeIntervalSince1970 + 300])
    let auth = F1Authentication.credentials(username: "test", password: "fake", persistToken: true)
    let first = TokenManager(authentication: auth, store: store) { user, password in
        #expect(user == "test" && password == "fake")
        return fresh
    }
    _ = try await first.token()
    #expect(store.read() == fresh)
    let next = TokenManager(authentication: .account(username: "test", persistToken: true) {
        Issue.record("Unexpected password request")
        return ""
    }, store: store) { _, _ in throw F1AuthenticationError.signInFailed }
    let saved = try await next.token()
    let token = try #require(saved)
    #expect(token.value == fresh)
    try await next.reject(token)
    #expect(store.read() == nil)
}

@Test func diagnosticsRedactAuthenticationDetails() {
    var configuration = F1Client.Configuration.default
    for auth in [F1Authentication.token("private-token"), .credentials(username: "private-name", password: "private-password")] {
        configuration.authentication = auth
        var output = String(reflecting: configuration)
        dump(configuration, to: &output)
        #expect(!output.contains("private-"))
    }
}

private actor SuspendedLogin {
    private var resumeLogin: CheckedContinuation<String, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func waitUntilStarted() async {
        if resumeLogin == nil { await withCheckedContinuation { started = $0 } }
    }

    func signIn() async -> String {
        await withCheckedContinuation {
            resumeLogin = $0
            started?.resume()
            started = nil
        }
    }

    func finish(_ token: String) {
        resumeLogin?.resume(returning: token)
        resumeLogin = nil
    }
}

@Test func cancellationAndLogoutCannotRestoreToken() async throws {
    for logout in [true, false] {
        let store = FakeStore()
        let login = SuspendedLogin()
        let auth = F1Authentication.credentials(username: UUID().uuidString, password: "fake", persistToken: true)
        let manager = TokenManager(authentication: auth, store: store) { _, _ in await login.signIn() }
        let call = Task { try await manager.token() }
        await login.waitUntilStarted()
        if logout { try await manager.logout() } else { call.cancel() }
        await login.finish(try mockJWT(["exp": Date().timeIntervalSince1970 + 300]))
        await #expect(throws: (any Error).self) { try await call.value }
        #expect(store.read() == nil)
        if logout {
            await #expect(throws: F1AuthenticationError.signedOut) { try await manager.token() }
        }
    }
}

@Test func oldRejectionCannotDeleteNewerTokenAcrossClients() async throws {
    let store = FakeStore()
    let auth = F1Authentication.credentials(username: UUID().uuidString, password: "fake", persistToken: true)
    let old = try mockJWT(["exp": Date().timeIntervalSince1970 + 300])
    let fresh = try mockJWT(["exp": Date().timeIntervalSince1970 + 600])
    store.save(old)
    let first = TokenManager(authentication: auth, store: store) { _, _ in throw F1AuthenticationError.signInFailed }
    let second = TokenManager(authentication: auth, store: store) { _, _ in fresh }
    let a = try #require(try await first.token())
    let b = try #require(try await second.token())
    try await second.reject(b)
    #expect(try await second.token()?.value == fresh)
    try await first.reject(a)
    #expect(store.read() == fresh)
    #expect(try await first.token()?.value == fresh)
    try await second.logout()
    #expect(store.read() == nil)
    await #expect(throws: F1AuthenticationError.signedOut) { try await first.token() }
}

@Test func logoutOfAnotherClientPreventsLateCommit() async throws {
    let store = FakeStore()
    let login = SuspendedLogin()
    let auth = F1Authentication.credentials(username: UUID().uuidString, password: "fake", persistToken: true)
    let first = TokenManager(authentication: auth, store: store) { _, _ in await login.signIn() }
    let second = TokenManager(authentication: auth, store: store) { _, _ in "" }
    let call = Task { try await first.token() }
    await login.waitUntilStarted()
    try await second.logout()
    await login.finish(try mockJWT(["exp": Date().timeIntervalSince1970 + 300]))
    await #expect(throws: F1AuthenticationError.signedOut) { try await call.value }
    #expect(store.read() == nil)
}

@Test func nestedDiagnosticsDoNotExposeTokensOrCredentials() async throws {
    var config = F1Client.Configuration.default
    let token = "private-subscription"
    let manager = TokenManager(authentication: .provider { _ in token }) { _, _ in "" }
    let issued = try await manager.token()
    var output = ""
    for auth in [F1Authentication.token(token), .credentials(username: "private-name", password: "private-password")] {
        config.authentication = auth
        dump(F1Client(configuration: config), to: &output)
        dump(auth.source, to: &output)
    }
    dump(manager, to: &output)
    dump(issued, to: &output)
    dump(HTTPRequest(url: indexRequest.url, headers: ["Authorization": token], body: Data(token.utf8), timeout: 1), to: &output)
    dump(HTTPResponse(statusCode: 200, headers: ["Set-Cookie": token], body: Data(token.utf8)), to: &output)
    #expect(!output.contains("private-"))
}

@Test func accountCachesAreIsolatedAndLogoutDisablesOldClient() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var config = F1Client.Configuration.default
    config.cacheDirectory = root
    let key = CacheKey(yearIndex: 2024)
    let payload = Data(#"{"Year":2024,"Meetings":[]}"#.utf8)
    let a = F1Authentication.credentials(username: "a", password: "fake")
    let b = F1Authentication.credentials(username: "b", password: "fake")
    let dir = a.cacheDirectory(in: root, namespace: nil)
    #expect(dir != b.cacheDirectory(in: root, namespace: nil))
    #expect(dir != root)
    let provider = F1Authentication.provider { _ in "fake" }
    #expect(provider.cacheDirectory(in: root, namespace: "one") != provider.cacheDirectory(in: root, namespace: "two"))
    let disk = DiskCacheStore(directory: dir, maxSizeInBytes: nil)
    try await disk.save(payload, for: key)
    config.authentication = .anonymous
    try await F1Client(configuration: config).clearCache()
    config.authentication = b
    #expect(try await F1Client(configuration: config).cacheSizeInMB() == 0)
    config.authentication = a
    let client = F1Client(configuration: config)
    #expect(try await client.availableEvents(in: 2024).isEmpty)
    try await client.logout()
    await #expect(throws: F1AuthenticationError.signedOut) { try await client.availableEvents(in: 2024) }
    #expect(try await disk.data(for: key) == payload)
    try await client.logout(clearCache: true)
    #expect(try await disk.data(for: key) == nil)
}

@Test func logoutReleasesPasswordSourceEvenWhenClientIsRetained() async throws {
    final class Secret: Sendable { let value = "private" }
    weak var weakSecret: Secret?
    let client: F1Client
    do {
        let secret = Secret()
        weakSecret = secret
        var config = F1Client.Configuration.default
        config.authentication = .account(username: "test") { secret.value }
        client = F1Client(configuration: config)
    }
    #expect(weakSecret != nil)
    try await client.logout()
    #expect(weakSecret == nil)
    await #expect(throws: F1AuthenticationError.signedOut) { try await client.availableYears() }
}

@Test func cancellingOneWaiterDoesNotCancelSharedLogin() async throws {
    let login = SuspendedLogin()
    let auth = F1Authentication.provider { _ in
        let value = await login.signIn()
        try Task.checkCancellation()
        return value
    }
    let manager = TokenManager(authentication: auth) { _, _ in "" }
    let first = Task { try await manager.token() }
    await login.waitUntilStarted()
    let second = Task { try await manager.token() }
    while await manager.waiterCount < 2 { await Task.yield() }
    first.cancel()
    await login.finish("shared")
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(try await second.value?.value == "shared")
}

private struct PartialArchive: HTTPClient {
    let optionalFailure: F1AuthenticationError
    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        if request.url.lastPathComponent == "TimingData.jsonStream" {
            return HTTPResponse(statusCode: 200, headers: [:], body: Data("timing".utf8))
        }
        throw optionalFailure
    }
}

@Test func historicalOptionalStreamsCanBeForbiddenButNotUnauthorized() async throws {
    let ref = SessionRef(year: 2018, meeting: "Monza", sessionType: .qualifying,
                         backendIdentifier: "test", archivePath: "test/")
    func backend(_ failure: F1AuthenticationError) -> DefaultBackend {
        DefaultBackend(httpClient: PartialArchive(optionalFailure: failure),
                       cacheStore: MockCacheStore(), configuration: .default)
    }
    let data = try await backend(.forbidden).fetchTimingData(for: ref)
    let timing = try JSONDecoder().decode(RawTimingEnvelope.self, from: data)
    #expect(timing.timingDataStream == "timing")
    #expect(timing.timingAppDataStream == nil && timing.heartbeatStream == nil)
    await #expect(throws: F1AuthenticationError.invalidToken) {
        try await backend(.invalidToken).fetchTimingData(for: ref)
    }
}

#if canImport(Security)
@Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTF1_TEST_KEYCHAIN"] == "1"))
func liveKeychainLifecycle() async throws {
    let username = UUID().uuidString + "@example.invalid"
    let store = KeychainTokenStore(username: username)
    defer { try? store.remove() }
    let auth = F1Authentication.credentials(username: username, password: "fake", persistToken: true)
    let manager = TokenManager(authentication: auth) { _, _ in throw F1AuthenticationError.signInFailed }
    let value = try mockJWT(["exp": Date().timeIntervalSince1970 + 300])
    try store.save(value)
    let old = try #require(try await manager.token())
    #expect(old.value == value)
    let newer = try mockJWT(["exp": Date().timeIntervalSince1970 + 600])
    try store.save(newer)
    try await manager.reject(old)
    #expect(try store.read() == newer)
    try F1Authentication.removeStoredToken(username: username)
    #expect(try store.read() == nil)
    await #expect(throws: F1AuthenticationError.signedOut) { try await manager.token() }
}
#endif
