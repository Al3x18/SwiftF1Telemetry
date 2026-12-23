import Foundation
import Crypto

/// OAuth authorization code with PKCE and PingOne's JSON flow, as used by FastF1.
struct F1TVLogin: Sendable {
    private static let identity = "https://id.formula1.com"
    private let http: any HTTPClient
    private let timeout: TimeInterval
    private let headers: [String: String]

    init(http: any HTTPClient, timeout: TimeInterval, userAgent: String) {
        self.http = http
        self.timeout = timeout
        self.headers = ["User-Agent": userAgent, "Accept-Language": "en-US,en;q=0.9"]
    }

    private struct Form: Decodable {
        struct Links: Decodable {
            struct Next: Decodable { let href: URL }
            let next: Next
        }
        let _links: Links
        let interactionId: String
        let id: String
        let eventName: String
    }

    private struct Result: Decodable {
        struct Authorization: Decodable {
            let code: String
            let state: String
        }
        let status: String
        let authorizeResponse: Authorization?
    }

    private struct Access: Decodable { let access_token: String }

    func signIn(username: String, password: String) async throws -> String {
        guard !username.isEmpty, !password.isEmpty else { throw F1AuthenticationError.missingCredentials }
        do {
            let config = try await request(URL(string: "https://account.formula1.com/scripts/main.min.js")!)
            let script = String(decoding: config, as: UTF8.self)
            let (client, policy) = try Self.configuration(in: script)
            let verifier = Self.randomString(bytes: 64)
            let state = Self.randomString(bytes: 24)
            var authorize = URLComponents(string: Self.identity + "/as/authorize")!
            authorize.queryItems = [
                .init(name: "client_id", value: client),
                .init(name: "acr_values", value: policy),
                .init(name: "response_type", value: "code"),
                .init(name: "response_mode", value: "pi.flow"),
                .init(name: "scope", value: "openid"),
                .init(name: "state", value: state),
                .init(name: "nonce", value: Self.randomString(bytes: 24)),
                .init(name: "code_challenge", value: Data(SHA256.hash(data: Data(verifier.utf8))).base64URL),
                .init(name: "code_challenge_method", value: "S256")
            ]
            guard let url = authorize.url else { throw F1AuthenticationError.invalidResponse }
            let sdk = ["X-Requested-With": "ping-sdk"]
            let decoder = JSONDecoder()
            let form = try decoder.decode(Form.self, from: await request(url, extra: sdk))
            let submit = form._links.next.href
            guard submit.hasSecureOrigin("id.formula1.com"),
                  !form.interactionId.isEmpty, form.interactionId.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw F1AuthenticationError.invalidResponse
            }
            let payload: [String: Any] = [
                "id": form.id, "eventName": form.eventName, "interactionId": form.interactionId,
                "parameters": [
                    "eventType": "submit",
                    "data": ["actionKey": "SIGNIN", "formData": ["username": username, "password": password]]
                ]
            ]
            var fields = sdk
            fields["interactionId"] = form.interactionId
            fields["Content-Type"] = "application/json"
            let data = try await request(submit, extra: fields, body: JSONSerialization.data(withJSONObject: payload))
            let result = try decoder.decode(Result.self, from: data)
            guard result.status == "COMPLETED" else { throw F1AuthenticationError.signInFailed }
            guard let response = result.authorizeResponse, response.state == state, !response.code.isEmpty else {
                throw F1AuthenticationError.invalidResponse
            }

            var exchange = URLComponents()
            exchange.queryItems = [
                .init(name: "grant_type", value: "authorization_code"),
                .init(name: "client_id", value: client),
                .init(name: "code", value: response.code),
                .init(name: "code_verifier", value: verifier)
            ]
            let body = (exchange.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
            let tokens = try await request(
                URL(string: Self.identity + "/as/token")!,
                extra: ["Content-Type": "application/x-www-form-urlencoded"], body: Data(body.utf8)
            )
            let access = try decoder.decode(Access.self, from: tokens)
            guard let token = try TokenClaims.decode(access.access_token).subscriptionToken, !token.isEmpty else {
                throw F1AuthenticationError.subscriptionRequired
            }
            return token
        } catch let error as F1AuthenticationError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw F1AuthenticationError.timedOut
            case .notConnectedToInternet, .networkConnectionLost: throw F1AuthenticationError.offline
            default: throw F1AuthenticationError.serviceUnavailable
            }
        } catch is DecodingError {
            throw F1AuthenticationError.invalidResponse
        } catch {
            // HTTP and decoding errors can carry sensitive response details.
            throw F1AuthenticationError.serviceUnavailable
        }
    }

    // Only read public identifiers. Never execute the script or trust hosts supplied by it.
    static func configuration(in script: String) throws -> (String, String) {
        for object in script.matches(of: /\bdavinci\b["']?\s*:\s*\{([^}]*)\}/) {
            let fields = object.1
            if let client = fields.firstMatch(of: /\bclientId\b["']?\s*:\s*["']([a-zA-Z0-9._-]+)["']/)?.1,
               let policy = fields.firstMatch(of: /\bacrValues\b["']?\s*:\s*["']([a-zA-Z0-9._-]+)["']/)?.1 {
                return (String(client), String(policy))
            }
        }
        throw F1AuthenticationError.invalidResponse
    }

    private func request(_ url: URL, extra: [String: String] = [:], body: Data? = nil) async throws -> Data {
        try Task.checkCancellation()
        let response = try await http.execute(HTTPRequest(
            url: url, method: body == nil ? "GET" : "POST",
            headers: headers.merging(extra) { _, value in value }, body: body, timeout: timeout
        ))
        switch response.statusCode {
        case 200...299: return response.body
        case 408, 504: throw F1AuthenticationError.timedOut
        case 429, 500...599: throw F1AuthenticationError.serviceUnavailable
        case 400, 401, 403:
            throw body == nil ? F1AuthenticationError.serviceUnavailable : F1AuthenticationError.signInFailed
        default: throw F1AuthenticationError.invalidResponse
        }
    }

    private static func randomString(bytes: Int) -> String {
        Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max) }).base64URL
    }
}

extension URL {
    func hasSecureOrigin(_ expectedHost: String) -> Bool {
        scheme == "https" && host == expectedHost && (port == nil || port == 443)
            && user == nil && password == nil
    }
}
