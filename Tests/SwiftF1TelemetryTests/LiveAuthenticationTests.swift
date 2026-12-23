import Foundation
import Testing
@testable import SwiftF1Telemetry

// Exercise the real discovery and authorization endpoints without submitting a form.
private actor ReadOnlyLoginProbe: HTTPClient {
    let transport = URLSessionHTTPClient(timeout: 15, retryPolicy: RetryPolicy(maxRetries: 0))
    var reachedForm = false

    func execute(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard request.method == "GET", request.body == nil else {
            reachedForm = request.url.hasSecureOrigin("id.formula1.com")
            throw CancellationError()
        }
        return try await transport.execute(request)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTF1_TEST_LOGIN_FORM"] == "1"))
func liveF1SignInForm() async throws {
    let probe = ReadOnlyLoginProbe()
    let login = F1TVLogin(http: probe, timeout: 15, userAgent: F1Client.Configuration.default.userAgent)
    await #expect(throws: CancellationError.self) {
        try await login.signIn(username: "unused", password: "unused")
    }
    #expect(await probe.reachedForm)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFTF1_TEST_ARCHIVE"] == "1"))
func liveAuthenticatedTelemetry() async throws {
    var configuration = F1Client.Configuration.default
    configuration.cacheMode = .noCache
    let client = F1Client(configuration: configuration)
    let session = try await client.session(year: 2024, meeting: "Monza", session: .qualifying)
    let fastest = try await session.fastestLap(driver: "16")
    let lap = try #require(fastest)
    let telemetry = try await session.telemetry(for: lap)
    #expect(!telemetry.samples.isEmpty)
    for year in [2018, 2019, 2020, 2021] {
        let drivers = try await client.availableDrivers(in: year, event: "Monza", session: .qualifying)
        #expect(!drivers.isEmpty, "Missing drivers for Monza \(year)")
    }
    try await client.logout()
    await #expect(throws: F1AuthenticationError.signedOut) { try await session.laps() }
}
