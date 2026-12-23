import Foundation

struct HTTPRequest: Sendable {
    let url: URL
    let method: String
    let headers: [String: String]
    let body: Data?
    let timeout: TimeInterval

    init(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }
}

struct HTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data
}

protocol HTTPClient: Sendable {
    func execute(_ request: HTTPRequest) async throws -> HTTPResponse
}

// A nested dump of a client or transport must not include request bodies,
// bearer headers, URL queries, response cookies or subscription tokens.
protocol Redacted: CustomReflectable, CustomDebugStringConvertible {}
extension Redacted {
    var customMirror: Mirror { Mirror(self, children: [:]) }
    var debugDescription: String { "\(Self.self)(redacted)" }
}

extension HTTPRequest: Redacted {}
extension HTTPResponse: Redacted {}
extension SubscriptionToken: Redacted {}
extension TokenClaims: Redacted {}
extension KeychainTokenStore: Redacted {}
extension F1Authentication.Source: Redacted {}
