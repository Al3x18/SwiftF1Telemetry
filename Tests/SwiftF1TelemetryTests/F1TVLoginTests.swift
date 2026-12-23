import Foundation
import Testing
@testable import SwiftF1Telemetry

private actor IdentityStub: HTTPClient {
    enum Scenario { case success, maliciousURL, mismatch, denied, noSubscription }

    let scenario: Scenario
    var calls = 0
    var state = ""
    var challenge = ""
    let token: String

    init(_ scenario: Scenario) throws {
        self.scenario = scenario
        token = try mockJWT(["exp": Date().timeIntervalSince1970 + 300])
    }

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        calls += 1
        #expect(request.headers["Authorization"] == nil)
        let data: Data
        switch calls {
        case 1:
            #expect(request.url.absoluteString == "https://account.formula1.com/scripts/main.min.js")
            data = Data(#"davinci:{clientId:"client",registrationAcrValues:"ignored",acrValues:"policy"}"#.utf8)
        case 2:
            #expect(request.url.host == "id.formula1.com")
            #expect(request.url.path == "/as/authorize")
            let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func field(_ key: String) -> String? { items.first { $0.name == key }?.value }
            #expect(field("client_id") == "client")
            #expect(field("acr_values") == "policy")
            #expect(field("response_mode") == "pi.flow")
            #expect(field("code_challenge_method") == "S256")
            state = try #require(field("state"))
            challenge = try #require(field("code_challenge"))
            #expect(challenge.count == 43)
            let host = scenario == .maliciousURL ? "id.formula1.com.evil.invalid" : "id.formula1.com"
            data = Data("""
            {"id":"flow","interactionId":"123","eventName":"login","_links":{"next":{"href":"https://\(host)/submit"}}}
            """.utf8)
        case 3:
            #expect(request.method == "POST")
            #expect(request.url.absoluteString == "https://id.formula1.com/submit")
            #expect(request.headers["interactionId"] == "123")
            let body = try #require(request.body)
            let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            let parameters = object?["parameters"] as? [String: Any]
            let form = parameters?["data"] as? [String: Any]
            #expect(form?["formData"] as? [String: String] == ["username": "test", "password": "fake"])
            let returned = scenario == .mismatch ? "incorrect" : state
            let status = scenario == .denied ? "FAILED" : "COMPLETED"
            data = Data("""
            {"status":"\(status)","authorizeResponse":{"state":"\(returned)","code":"a+b&c"}}
            """.utf8)
        case 4:
            #expect(request.url.absoluteString == "https://id.formula1.com/as/token")
            let body = String(decoding: try #require(request.body), as: UTF8.self)
            #expect(body.contains("code=a%2Bb%26c"))
            #expect(body.contains("code_verifier="))
            let jwt = try mockJWT(scenario == .noSubscription ? [:] : ["subscriptionToken": token])
            data = try JSONSerialization.data(withJSONObject: ["access_token": jwt])
        default:
            Issue.record("Unexpected request")
            throw F1AuthenticationError.invalidResponse
        }
        return HTTPResponse(statusCode: 200, headers: [:], body: data)
    }
}

@Test func nativeSignInExtractsSubscriptionToken() async throws {
    let http = try IdentityStub(.success)
    let login = F1TVLogin(http: http, timeout: 10, userAgent: "Tests")
    let token = try await login.signIn(username: "test", password: "fake")
    #expect(token == http.token)
    #expect(await http.calls == 4)
}

@Test func nativeSignInRejectsInvalidResponses() async throws {
    let cases: [(IdentityStub.Scenario, F1AuthenticationError, Int)] = [
        (.maliciousURL, .invalidResponse, 2), (.mismatch, .invalidResponse, 3),
        (.denied, .signInFailed, 3), (.noSubscription, .subscriptionRequired, 4)
    ]
    for (scenario, error, calls) in cases {
        let http = try IdentityStub(scenario)
        let login = F1TVLogin(http: http, timeout: 10, userAgent: "Tests")
        await #expect(throws: error) { try await login.signIn(username: "test", password: "fake") }
        #expect(await http.calls == calls)
    }
}

private struct LoginFailure: HTTPClient {
    let status: Int?
    let code: URLError.Code?

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        if let code { throw URLError(code) }
        return HTTPResponse(statusCode: status ?? 500, headers: [:], body: Data())
    }
}

@Test func signInTransportFailuresAreNotCredentialErrors() async {
    let cases: [(Int?, URLError.Code?, F1AuthenticationError)] = [
        (nil, .timedOut, .timedOut), (nil, .notConnectedToInternet, .offline),
        (nil, .cannotConnectToHost, .serviceUnavailable), (429, nil, .serviceUnavailable),
        (503, nil, .serviceUnavailable), (504, nil, .timedOut)
    ]
    for (status, code, error) in cases {
        let login = F1TVLogin(http: LoginFailure(status: status, code: code), timeout: 10, userAgent: "Tests")
        await #expect(throws: error) { try await login.signIn(username: "test", password: "fake") }
    }
}

@Test func loginConfigurationHandlesQuotedKeysAndSkipsIncompleteObjects() throws {
    let script = #"davinci:{clientId:x}, "davinci": { 'acrValues' : 'rule', "clientId": "client-123" }"#
    let (client, policy) = try F1TVLogin.configuration(in: script)
    #expect(client == "client-123")
    #expect(policy == "rule")
    #expect(throws: F1AuthenticationError.invalidResponse) {
        try F1TVLogin.configuration(in: #"davinci:{clientId:"x",registrationAcrValues:"y"}"#)
    }
}
