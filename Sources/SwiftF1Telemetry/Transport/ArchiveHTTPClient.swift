import Foundation

struct ArchiveHTTPClient: HTTPClient {
    let transport: any HTTPClient
    let tokens: TokenManager
    let retryPolicy: RetryPolicy

    init(transport: any HTTPClient, tokens: TokenManager, retryPolicy: RetryPolicy = RetryPolicy(maxRetries: 0)) {
        self.transport = transport
        self.tokens = tokens
        self.retryPolicy = retryPolicy
    }

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard request.url.hasSecureOrigin("livetiming.formula1.com") else {
            throw F1TelemetryError.invalidResponse(description: "Unexpected archive origin.")
        }
        return try await tokens.withActiveDownload { try await download(request) }
    }

    private func download(_ request: HTTPRequest) async throws -> HTTPResponse {
        var retries = 0
        var renewed = false
        while true {
            // Reauthorize every attempt, including a retry after a transient network failure.
            let token = try await tokens.token()
            var headers = request.headers
            if let token { headers["Authorization"] = "Bearer " + token.value }
            try Task.checkCancellation()
            do {
                let response = try await transport.execute(HTTPRequest(
                    url: request.url, method: request.method, headers: headers, body: request.body, timeout: request.timeout
                ))
                try await tokens.checkActive()
                switch response.statusCode {
                case 200...299:
                    return response
                case 401:
                    guard let token else { throw F1AuthenticationError.missingCredentials }
                    try await tokens.reject(token)
                    guard !renewed else { throw F1AuthenticationError.invalidToken }
                    renewed = true
                case 403:
                    throw F1AuthenticationError.forbidden
                default:
                    throw F1TelemetryError.networkFailure(description: "HTTP \(response.statusCode) for \(request.url.absoluteString)")
                }
            } catch let error as F1AuthenticationError {
                throw error
            } catch {
                try Task.checkCancellation()
                guard retries < retryPolicy.maxRetries else {
                    throw F1TelemetryError.networkFailure(description: String(describing: error))
                }
                retries += 1
                try await Task.sleep(nanoseconds: retryPolicy.delay(forAttempt: retries))
            }
        }
    }
}
