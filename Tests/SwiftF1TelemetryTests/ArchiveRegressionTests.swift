import Foundation
import Testing
@testable import SwiftF1Telemetry

private actor RetryTransport: HTTPClient {
    let firstRequest = AsyncStream.makeStream(of: Void.self)
    let stall: Bool
    var attempts = 0

    init(stall: Bool = false) { self.stall = stall }

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        attempts += 1
        #expect(request.headers["Authorization"] == "Bearer synthetic")
        if attempts == 1 {
            firstRequest.continuation.yield()
            firstRequest.continuation.finish()
            if stall { try await Task.sleep(for: .seconds(5)) }
            return HTTPResponse(statusCode: 503, headers: [:], body: Data())
        }
        return HTTPResponse(statusCode: 200, headers: [:], body: Data())
    }
}

private let index = HTTPRequest(url: URL(string: "https://livetiming.formula1.com/static/2024/Index.json")!, timeout: 1)

@Test(arguments: [false, true])
func logoutStopsScheduledRetriesAndActiveRequests(stall: Bool) async throws {
    let tokens = TokenManager(authentication: .token("synthetic")) { _, _ in "" }
    let transport = RetryTransport(stall: stall)
    let client = ArchiveHTTPClient(transport: transport, tokens: tokens, retryPolicy: RetryPolicy(maxRetries: 1))
    let pending = Task { try await client.execute(index) }
    for await _ in transport.firstRequest.stream { break }
    // Allow the 503 to reach the retry delay. The other case is still in the transport.
    if !stall { try await Task.sleep(for: .milliseconds(10)) }
    try await tokens.logout()
    await #expect(throws: F1AuthenticationError.signedOut) { try await pending.value }
    #expect(await transport.attempts == 1)
}

@Test func activeClientStillRetriesTransientArchiveErrors() async throws {
    let tokens = TokenManager(authentication: .token("synthetic")) { _, _ in "" }
    let transport = RetryTransport()
    let client = ArchiveHTTPClient(transport: transport, tokens: tokens,
                                   retryPolicy: RetryPolicy(maxRetries: 1, baseDelayNanoseconds: 0))
    #expect(try await client.execute(index).statusCode == 200)
    #expect(await transport.attempts == 2)
}

@Test func configurationRedactsProviderIDWithoutChangingCacheIdentity() {
    var config = F1Client.Configuration.default
    let label = "private-user@example.invalid"
    config.providerCacheIdentifier = label
    config.authentication = .provider { _ in "secret-token" }
    #expect(config.providerCacheIdentifier == label)
    var diagnostics = String(reflecting: config) + String(describing: config)
    dump(config, to: &diagnostics)
    dump(F1Client(configuration: config), to: &diagnostics)
    #expect(!diagnostics.contains(label))
    #expect(!diagnostics.contains("secret-token"))
}

@Test func cacheAccountingEvictionAndLogoutIgnoreUnrelatedFiles() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let foreign = ["notes.json", "other.txt", "swiftf1-test.json", String(repeating: "a", count: 40) + ".json"]
    for name in foreign {
        try Data("unrelated".utf8).write(to: root.appendingPathComponent(name))
    }
    let folder = root.appendingPathComponent(CacheKey(yearIndex: 2018).filename)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let link = root.appendingPathComponent(CacheKey(yearIndex: 2019).filename)
    try fm.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("notes.json"))

    let cache = DiskCacheStore(directory: root, maxSizeInBytes: 4)
    let key = CacheKey(yearIndex: 2024)
    try await cache.save(Data("large".utf8), for: key)
    #expect(try await cache.data(for: key) == nil)
    try await cache.save(Data("data".utf8), for: key)
    #expect(try await cache.totalSizeInBytes() == 4)
    #expect(try await cache.data(for: CacheKey(yearIndex: 2019)) == nil)

    var config = F1Client.Configuration.default
    config.authentication = .anonymous
    config.cacheMode = .noCache
    config.cacheDirectory = root
    try await F1Client(configuration: config).logout(clearCache: true)
    #expect(try await cache.totalSizeInBytes() == 0)
    #expect(!fm.fileExists(atPath: root.appendingPathComponent(key.filename).path))
    #expect(fm.fileExists(atPath: folder.path))
    #expect(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    for name in foreign {
        #expect(try Data(contentsOf: root.appendingPathComponent(name)) == Data("unrelated".utf8))
    }
}

@Test func legacyPayloadIsAdoptedOnlyForTheRequestedKey() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let store = DiskCacheStore(directory: root, maxSizeInBytes: nil)
    let key = CacheKey(yearIndex: 2020)
    let legacy = root.appendingPathComponent(key.legacyFilename)
    let payload = Data("legacy".utf8)
    try payload.write(to: legacy)
    try await store.removeAll()
    #expect(fm.fileExists(atPath: legacy.path))
    #expect(try await store.data(for: key) == payload)
    #expect(!fm.fileExists(atPath: legacy.path))
    #expect(try await store.totalSizeInBytes() == payload.count)
    try await store.removeAll()
    #expect(try await store.data(for: key) == nil)
}
