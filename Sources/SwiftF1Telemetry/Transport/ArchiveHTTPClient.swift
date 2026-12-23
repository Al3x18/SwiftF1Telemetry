import Foundation

struct ArchiveHTTPClient: HTTPClient {
    let transport: any HTTPClient
    let tokens: TokenManager

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard request.url.hasSecureOrigin("livetiming.formula1.com") else {
            throw F1TelemetryError.invalidResponse(description: "Unexpected archive origin.")
        }
        for attempt in 0...1 {
            let token = try await tokens.token()
            try Task.checkCancellation()
            var headers = request.headers
            if let token { headers["Authorization"] = "Bearer " + token.value }
            let response = try await transport.execute(HTTPRequest(
                url: request.url, method: request.method, headers: headers, body: request.body, timeout: request.timeout
            ))
            try await tokens.checkActive()
            switch response.statusCode {
            case 401:
                guard let token else { throw F1AuthenticationError.missingCredentials }
                try await tokens.reject(token)
                guard attempt == 0 else { throw F1AuthenticationError.invalidToken }
            case 403:
                throw F1AuthenticationError.forbidden
            default:
                return response
            }
        }
        throw F1AuthenticationError.invalidToken
    }
}
