import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Reject redirects before URLSession can replay a password POST or a bearer token.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct URLSessionHTTPClient: HTTPClient, Sendable {
    private let session: URLSession
    private let retryPolicy: RetryPolicy

    private let signIn: Bool

    init(timeout: TimeInterval, retryPolicy: RetryPolicy, signIn: Bool = false) {
        self.signIn = signIn
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        self.session = URLSession(configuration: configuration)
        self.retryPolicy = retryPolicy
    }

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        var attempt = 0

        while true {
            do {
                var urlRequest = URLRequest(url: request.url, timeoutInterval: request.timeout)
                urlRequest.httpMethod = request.method
                urlRequest.httpBody = request.body
                for (key, value) in request.headers {
                    urlRequest.setValue(value, forHTTPHeaderField: key)
                }

                let (data, response) = try await session.data(for: urlRequest, delegate: NoRedirects())
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw F1TelemetryError.invalidResponse(description: "Missing HTTPURLResponse")
                }

                // Authentication has its own bounded retry policy.
                guard signIn || (200...299).contains(httpResponse.statusCode) || [401, 403].contains(httpResponse.statusCode) else {
                    throw F1TelemetryError.networkFailure(
                        description: "HTTP \(httpResponse.statusCode) for \(request.url.absoluteString)"
                    )
                }

                return HTTPResponse(
                    statusCode: httpResponse.statusCode,
                    headers: httpResponse.allHeaderFields.reduce(into: [:]) { partialResult, pair in
                        partialResult[String(describing: pair.key)] = String(describing: pair.value)
                    },
                    body: data
                )
            } catch {
                try Task.checkCancellation()
                if signIn { throw error }
                guard attempt < retryPolicy.maxRetries else {
                    throw F1TelemetryError.networkFailure(description: String(describing: error))
                }
                attempt += 1
                try await Task.sleep(nanoseconds: retryPolicy.delay(forAttempt: attempt))
            }
        }
    }
}
