import Foundation

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

// Claims are hints for local expiry and token extraction only. F1 validates the token.
struct TokenClaims: Decodable {
    let exp: TimeInterval?
    let subscriptionToken: String?

    static func decode(_ jwt: String) throws -> Self {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw F1AuthenticationError.invalidToken }
        var encoded = parts[1].replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded),
              let claims = try? JSONDecoder().decode(Self.self, from: data) else {
            throw F1AuthenticationError.invalidToken
        }
        return claims
    }
}

struct SubscriptionToken: Sendable {
    let value: String
    let expiry: Date?
    let generation = UUID()

    init(_ value: String, requireExpiry: Bool = false) throws {
        guard !value.isEmpty, value.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw F1AuthenticationError.invalidToken
        }
        self.value = value
        expiry = try? TokenClaims.decode(value).exp.map(Date.init(timeIntervalSince1970:))
        if requireExpiry && expiry == nil { throw F1AuthenticationError.invalidToken }
    }

    var expired: Bool { (expiry?.timeIntervalSinceNow ?? .infinity) <= 0 }
}
