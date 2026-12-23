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

    init(timeout: TimeInterval) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        self.session = URLSession(configuration: configuration)
    }

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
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

        return HTTPResponse(
            statusCode: httpResponse.statusCode,
            headers: httpResponse.allHeaderFields.reduce(into: [:]) { partialResult, pair in
                partialResult[String(describing: pair.key)] = String(describing: pair.value)
            },
            body: data
        )
    }
}
