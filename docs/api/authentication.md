# F1 TV authentication

The official timing archive requires an active F1 TV Access, Pro or Premium subscription. The native Swift client follows the [FastF1 account flow](https://github.com/theOehrly/Fast-F1/blob/v3.10.0/docs/api_reference/accounts_auth.rst) and uses OAuth authorization code with [PKCE](https://www.rfc-editor.org/rfc/rfc7636). It has no Python dependency. The account site's configuration and sign-in form can change independently of this package.

F1 TV authentication is available starting with version `0.5.0`.

## CLI and servers

Set `F1_USERNAME` and `F1_PASSWORD` in the process environment using your secret manager. Run `swift run f1-cli 2024 Monza Q LEC` or create an ordinary `F1Client()`. The package does not read .env files. Avoid passing credentials as command arguments, logging them or including them in an app bundle.

The default `.environment` setting selects the account or token at client creation and reads the password on demand. A change of username requires a new client. A nonempty `F1_TOKEN` takes precedence over credentials. Supply the raw subscription token without a Bearer prefix. Remove that variable to enable native sign-in. Without a token or username the client makes anonymous requests. Set `.anonymous` explicitly to ignore all environment credentials.

## Apps

Use one client per user. Prefer a password provider that reads from your secure credential store only when a new login is needed. Avoid capturing the password in the provider.

```swift
import SwiftF1Telemetry

func makePersistentClient(
    email: String, readPassword: @escaping @Sendable () async throws -> String
) -> F1Client {
    var config = F1Client.Configuration.default
    config.authentication = .account(username: email, persistToken: true, password: readPassword)
    return F1Client(configuration: config)
}
```

Persistence is opt-in. Apple clients use the data protection Keychain with a device-only entry accessible while unlocked. Apps need access to the Keychain. An unavailable Keychain throws `.storageFailed`. Platforms without Security keep the token in memory. Passwords are never written by the package.

The convenience API `.credentials(username:password:persistToken:)` retains the password for automatic reauthentication. Logout releases the client's references. Discard any configuration copies that still contain credentials. Swift strings do not guarantee memory wiping.

## Sign out

```swift
try await client.logout(clearCache: true)
```

Use `logout()` to keep cached telemetry. Logout cancels active downloads and pending retries for this client. Each new archive attempt checks authorization. Requests already sent to F1 cannot be recalled.

Both forms disable further archive reads by this client and its sessions, cancel pending login and release the client's credential source. Discard previously returned data separately. Local logout does not revoke the token on the F1 server or clear credentials supplied by the app. Create a new client to sign in again.

For persistent accounts, logout also deletes the stored token and invalidates other persistent clients sharing that username in the process. The static `try F1Authentication.removeStoredToken(username: email)` has the same effect on persistent logins. Use instance logout for in-memory clients. Handle `.storageFailed` and retry deletion when Keychain access becomes available.

## External tokens

Use `config.authentication = .token(subscriptionToken)` for a fixed subscription token. For renewable tokens, use a provider.

```swift
config.providerCacheIdentifier = userID
config.authentication = .provider { forceRefresh in
    try await tokenService.subscriptionToken(forceRefresh: forceRefresh)
}
```

The example assumes an app-provided token service and an opaque user ID. Configuration diagnostics redact `providerCacheIdentifier`. Use a stable, nonsecret account identifier. The client uses JWT expiry when present. Opaque external tokens are reused until rejected. On expiry or HTTP 401, a renewable provider receives `true`. Concurrent requests on the same client share the sign-in task. The archive request is retried once with a new token. A fixed token cannot be renewed. HTTP 403 never triggers a new sign-in.

## Cache and errors

Use a dedicated cache directory. Cleanup, eviction and size reporting only consider regular files named `swiftf1-<40 lowercase hexadecimal digits>.json` in the current scope. Reserve this filename format for the library. Subdirectories and symbolic links are excluded. The `.noCache` option bypasses automatic reads and writes during archive requests. It does not disable explicit cleanup.

- Native accounts and fixed tokens get separate hashed subdirectories. Rotating a fixed token changes the cache scope.
- Provider clients need a distinct, stable `providerCacheIdentifier` per user for cache reuse. Without one, each client gets a new directory.
- Anonymous clients retain the original root directory. Version 0.5.0 renames a legacy file to the new format only when its exact cache key is requested. Unused legacy files are excluded from cleanup and size reporting. When retiring a shared installation, review those files separately before handing it to a new user.

Cache limits and size reporting apply per scope. The telemetry cache is separate from Keychain storage. Clearing telemetry leaves persisted tokens intact.

A cache hit needs no authentication. Opening a session in the current year still requires the latest season index. Historical sessions can be reopened offline when every required dataset and the season index are cached.

Catch `F1AuthenticationError` separately from `F1TelemetryError`. A missing login, failed sign-in, missing subscription, rejected token or denied resource is reported to the caller. A 403 on optional metadata, tyre data, heartbeat or driver enrichment can yield partial results. A 401 still propagates after any permitted renewal. Required data and name lookups propagate access failures. Distinguish `.offline`, `.timedOut` and `.serviceUnavailable` from `.signInFailed` before prompting for credentials. A signed-out client throws `.signedOut`.

## Integration tests

The default suite uses simulated authorization responses. The first two optional tests contact F1.

- `SWIFTF1_TEST_LOGIN_FORM=1 swift test --filter liveF1SignInForm` reads the login form and stops before submitting credentials.
- `SWIFTF1_TEST_ARCHIVE=1 swift test --filter liveAuthenticatedTelemetry` requires configured credentials or a token and downloads Monza 2024 qualifying telemetry with caching disabled. It also checks qualifying driver lists for Monza 2018–2021 and session access after logout.
- Set `SWIFTF1_TEST_KEYCHAIN=1` in an Apple test host with Keychain access to run `liveKeychainLifecycle`. It uses a unique fake account and removes its test entry.
