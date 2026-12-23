import Foundation
import Crypto

/// Selects how an F1Client obtains the F1 TV subscription token on a cache miss.
public struct F1Authentication: Sendable, CustomDebugStringConvertible, CustomReflectable {
    public var debugDescription: String { "F1Authentication(redacted)" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    enum Source: Sendable {
        case environment
        case anonymous
        case fixed(String)
        case provider(@Sendable (_ forceRefresh: Bool) async throws -> String)
        case account(String, persist: Bool, password: @Sendable () async throws -> String)
    }

    let source: Source

    /// Reads F1_TOKEN first, then F1_USERNAME and F1_PASSWORD. Defaults to anonymous access.
    public static let environment = Self(source: .environment)

    /// Never use credentials, even when environment variables are present.
    public static let anonymous = Self(source: .anonymous)

    /// Supply the subscription token without the Bearer prefix.
    public static func token(_ value: String) -> Self {
        Self(source: .fixed(value))
    }

    /// The provider is asked for a fresh token after expiry or rejection.
    public static func provider(_ load: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String) -> Self {
        Self(source: .provider(load))
    }

    /// Native F1 TV login. The password stays in memory for subsequent sign-ins.
    public static func credentials(username: String, password: String, persistToken: Bool = false) -> Self {
        account(username: username, persistToken: persistToken) { password }
    }

    /// Obtain the password only when sign-in is necessary. Persistence uses Apple Keychain where available.
    public static func account(
        username: String, persistToken: Bool = false,
        password: @escaping @Sendable () async throws -> String
    ) -> Self {
        Self(source: .account(username, persist: persistToken, password: password))
    }

    /// Invalidate persistent clients for this username in this process and delete the Keychain entry.
    public static func removeStoredToken(username: String) throws {
        try AccountTokens.shared(for: username).invalidate(KeychainTokenStore(username: username))
    }

    var resolved: Self {
        guard case .environment = source else { return self }
        return Self.fromEnvironment { ProcessInfo.processInfo.environment }
    }

    static func fromEnvironment(_ read: @escaping @Sendable () -> [String: String]) -> Self {
        let env = read()
        if let token = env["F1_TOKEN"], !token.isEmpty { return .token(token) }
        guard let username = env["F1_USERNAME"], !username.isEmpty else { return .anonymous }
        // Avoid retaining the environment or copying its password into the client.
        return .account(username: username) {
            let current = read()
            guard current["F1_USERNAME"] == username else { throw F1AuthenticationError.missingCredentials }
            return current["F1_PASSWORD"] ?? ""
        }
    }

    func cacheDirectory(in root: URL, namespace: String?) -> URL {
        let identity: String
        switch source {
        case .anonymous: return root
        case .environment: return resolved.cacheDirectory(in: root, namespace: namespace)
        case .account(let username, _, _): identity = "account:" + username
        case .fixed(let token): identity = "token:" + token
        case .provider: identity = "provider:" + (namespace ?? UUID().uuidString)
        }
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent("accounts", isDirectory: true).appendingPathComponent(digest, isDirectory: true)
    }

}

/// Separate from F1TelemetryError so existing exhaustive switches keep compiling.
public enum F1AuthenticationError: Error, LocalizedError, Equatable, Sendable {
    case missingCredentials
    case signedOut
    case offline
    case timedOut
    case serviceUnavailable
    case signInFailed
    case invalidResponse
    case subscriptionRequired
    case invalidToken
    case forbidden
    case providerFailed
    case storageFailed

    public var errorDescription: String? {
        switch self {
        case .missingCredentials: "F1 TV login required. Set F1_USERNAME and F1_PASSWORD or supply F1_TOKEN."
        case .signedOut: "This client has signed out. Create a new client to sign in."
        case .offline: "No connection to the F1 TV sign-in service."
        case .timedOut: "F1 TV sign-in timed out."
        case .serviceUnavailable: "F1 TV sign-in is unavailable. Try again later."
        case .signInFailed: "F1 TV sign-in failed. Check your credentials and account status."
        case .invalidResponse: "Unexpected F1 TV sign-in response."
        case .subscriptionRequired: "No F1 TV subscription token returned. Check your subscription."
        case .invalidToken: "The F1 TV token is invalid, expired or rejected."
        case .forbidden: "F1 denied access to this resource (HTTP 403)."
        case .providerFailed: "Could not obtain F1 TV credentials or token."
        case .storageFailed: "Could not access the F1 TV token in Keychain."
        }
    }
}
