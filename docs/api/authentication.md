# F1 TV authentication

The official timing archive requires an active F1 TV Access, Pro or Premium subscription. The native Swift client follows the [FastF1 account flow](https://github.com/theOehrly/Fast-F1/blob/v3.10.0/docs/api_reference/accounts_auth.rst) and uses OAuth authorization code with [PKCE](https://www.rfc-editor.org/rfc/rfc7636). It has no Python dependency. The account site's configuration and sign-in form can change independently of this package.

## CLI and servers

Set `F1_USERNAME` and `F1_PASSWORD` in the process environment using your secret manager. Run `swift run f1-cli 2024 Monza Q LEC` or create an ordinary `F1Client()`. The package does not read .env files. Avoid passing credentials as command arguments, logging them or including them in an app bundle.

The default `.environment` setting reads the environment at client creation. A nonempty `F1_TOKEN` takes precedence over credentials. Supply the raw subscription token without a Bearer prefix. Remove that variable to enable native sign-in. Without a token or username the client makes anonymous requests. Set `.anonymous` explicitly to ignore all environment credentials.

## Apps

Use a separate client for each user. Explicit configuration replaces the environment settings.

```swift
import SwiftF1Telemetry

func makeClient(email: String, password: String) -> F1Client {
    var config = F1Client.Configuration.default
    config.authentication = .credentials(username: email, password: password)
    return F1Client(configuration: config)
}
```

This keeps the credentials in memory while the configuration, client or sessions need them. To supply a password only on demand and persist the subscription token across launches, use a password provider.

```swift
func makePersistentClient(
    email: String, readPassword: @escaping @Sendable () async throws -> String
) -> F1Client {
    var config = F1Client.Configuration.default
    config.authentication = .account(username: email, persistToken: true, password: readPassword)
    return F1Client(configuration: config)
}
```

Persistence is opt-in. Apple clients use the data protection Keychain with a device-only entry accessible while unlocked. Apps need access to the Keychain. An unavailable Keychain throws `.storageFailed`. Platforms without Security keep the token in memory. Passwords are never written by the package.

For local sign-out, stop outstanding requests, release sessions and clients, and call `try F1Authentication.removeStoredToken(username: email)`. This removes the stored token only. Use separate cache directories per account or clear the telemetry cache on sign-out. `clearCache()` does not remove Keychain entries.

## External tokens

Use `config.authentication = .token(subscriptionToken)` for a fixed subscription token. For renewable tokens, use a provider.

```swift
config.authentication = .provider { forceRefresh in
    try await tokenService.subscriptionToken(forceRefresh: forceRefresh)
}
```

The example assumes an app-provided token service. The client uses JWT expiry when present. Opaque external tokens are reused until rejected. On expiry or HTTP 401, a renewable provider receives `true`. Concurrent requests on the same client share the sign-in task. The archive request is retried once with a new token. A fixed token cannot be renewed. HTTP 403 never triggers a new sign-in.

## Cache and errors

A cache hit needs no authentication. Opening a session in the current year still requires the latest season index. Historical sessions can be reopened offline when every required dataset and the season index are cached.

Catch `F1AuthenticationError` separately from `F1TelemetryError`. A missing login, failed sign-in, missing subscription, rejected token or denied resource is reported to the caller. Historical `SessionData.json` files can return 403 independently of authentication, so that single optional file retains its fallback.

## Integration tests

The default suite uses simulated authorization responses. The optional tests below contact F1.

- `SWIFTF1_TEST_LOGIN_FORM=1 swift test --filter liveF1SignInForm` reads the login form and stops before submitting credentials.
- `SWIFTF1_TEST_ARCHIVE=1 swift test --filter liveAuthenticatedTelemetry` requires configured credentials or a token and downloads Monza 2024 qualifying telemetry with caching disabled.
