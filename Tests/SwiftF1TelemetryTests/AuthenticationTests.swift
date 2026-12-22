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
    let auth = F1Authentication.fromEnvironment(["F1_USERNAME": "test", "F1_PASSWORD": "fake", "F1_TOKEN": "old"])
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
