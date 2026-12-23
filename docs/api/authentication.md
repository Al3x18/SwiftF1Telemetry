# F1 TV authentication

You can create `F1Client()` without signing in. The first request for protected archive data needs an F1 TV **subscription token**. A complete cache hit needs no login. SwiftF1Telemetry 0.5.0 can obtain the token for you or accept one you already have.

## How it works

With an active F1 TV Access, Pro or Premium subscription, you can sign in with the account email and password. F1 returns an OAuth access token containing a separate `subscriptionToken` value. The library extracts that value and sends it to the timing archive in the HTTP `Authorization` header as a bearer token. Your password is used for sign-in only.

If another system already handles sign-in, supply **only the raw subscription token** to `.token`, `.provider` or `F1_TOKEN`. Leave out the `Bearer ` prefix. Passing the entire OAuth access token or an app-specific API key will not work. A token still represents the subscriber who obtained it.

Native sign-in follows the [FastF1 account flow](https://github.com/theOehrly/Fast-F1/blob/v3.10.0/docs/api_reference/accounts_auth.rst) using OAuth authorization code with [PKCE](https://www.rfc-editor.org/rfc/rfc7636). It runs in Swift without Python. Changes to the F1 sign-in form can affect the flow independently of package updates.

## Choose a method

| Your situation | Configuration | Who replaces an expired or rejected token? | Across app launches |
| --- | --- | --- | --- |
| Your app can request the password on demand | [`.account`](#apps) | The client signs in again when needed | Optional Keychain token on Apple platforms |
| You already have the email and password in memory | [`.credentials`](#apps) | The client reuses the supplied credentials | Same optional token storage. The app supplies credentials again when rebuilding this configuration |
| You already have one subscription token | [`.token`](#fixed-token) | You create a new client with a valid token | Your app supplies the token |
| Your app manages token renewal | [`.provider`](#renewable-provider) | The client asks your provider for a fresh token | Your provider manages storage |

For scripts and servers, [environment variables](#cli-and-servers) select a fixed token or native sign-in. Use [the same telemetry code](#load-telemetry) with any of these clients.

## Apps

Use one client per user. Prefer `.account` if you want to avoid asking for a password every time the app opens. Supply a function that can prompt the user or read from your secure credential store. Avoid capturing the password in the closure.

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

If you already have both fields from a sign-in screen, use the convenience initializer. This example keeps the token in memory for the lifetime of the client.

```swift
import SwiftF1Telemetry

func makeInMemoryClient(email: String, password: String) -> F1Client {
    var config = F1Client.Configuration.default
    config.authentication = .credentials(username: email, password: password)
    return F1Client(configuration: config)
}
```

Both forms use the same native flow. `.credentials` retains the password in memory for automatic sign-in. Logout releases the client's references. Discard configuration copies that still contain credentials. Swift strings do not guarantee memory wiping.

```mermaid
flowchart TD
    A[Archive request] --> B{Usable token in memory or Keychain?}
    B -->|Yes| E[Send subscription token to archive]
    B -->|No| C[Sign in with email and password]
    C --> D[Extract subscription token from OAuth access token]
    D --> F[Keep in memory and optionally save to Keychain]
    F --> E
```

### When the app reopens

By default, native sign-in keeps the subscription token in memory. With `persistToken: true`, the result depends on the [target platform](../platform-support.md#token-storage-by-platform). The package never writes the password to disk.

#### Apple Keychain

1. Recreate the client with the same username and `persistToken: true`. With `.account`, pass the password callback without invoking it.
2. On the first network request, the client can reuse a valid Keychain token without calling the callback. If the token is missing or expired, the client asks for the password and signs in.
3. If the archive rejects a token with HTTP 401, the client discards it and can sign in again. If the app cannot supply a password, prompt the user when appropriate. HTTP 403 does not trigger sign-in.

Apple clients use a device-only data protection Keychain entry accessible while unlocked. If a Keychain operation fails, the client can throw `.storageFailed`.

#### Without Apple Keychain

When Swift cannot import the `Security` module, as on Linux, `persistToken: true` still allows native sign-in. The client keeps the token in memory only. The absence of the module alone causes no `.storageFailed` error, and the package creates no fallback token file.

For example, a long-running Linux service can reuse one client per user. The first protected download signs in, and later requests reuse the token. On expiry or HTTP 401, the client can sign in again if credentials are available. A new client, even in the same process, cannot recover the previous client's token from storage. After a restart, make credentials available again before the first protected download.

If your service needs to reuse a token across restarts, supply a [fixed token](#fixed-token) at startup or use a [renewable provider](#renewable-provider) backed by your own secure store. Your service manages storage and deletion for these options. The [telemetry cache](#cache-and-errors) can still persist on disk independently of the token.

## External tokens

### Fixed token

Use this for a short-lived task when you already have a valid subscription token. The client never asks for a password.

```swift
import SwiftF1Telemetry

func makeTokenClient(subscriptionToken: String) -> F1Client {
    var config = F1Client.Configuration.default
    config.authentication = .token(subscriptionToken)
    return F1Client(configuration: config)
}
```

```mermaid
flowchart TD
    A[App supplies subscription token] --> B{Known to be expired?}
    B -->|Yes| C[Return invalidToken]
    B -->|No| D[Send token to archive]
    D -->|HTTP 401| C
    D -->|Success| E[Return data]
    C --> F[App obtains a new token and creates a new client]
```

### Renewable provider

Use this when an existing service can obtain new subscription tokens. Supply two async functions from your app. The first looks up a token for the current user. The second obtains a fresh one and updates any storage your app manages.

```swift
import SwiftF1Telemetry

func makeProviderClient(
    userID: String,
    readToken: @escaping @Sendable () async throws -> String?,
    renewToken: @escaping @Sendable () async throws -> String
) -> F1Client {
    var config = F1Client.Configuration.default
    config.providerCacheIdentifier = userID
    config.authentication = .provider { forceRefresh in
        if !forceRefresh, let existing = try await readToken() {
            return existing
        }
        return try await renewToken()
    }
    return F1Client(configuration: config)
}
```

```mermaid
flowchart TD
    A[First token request] --> B[Call provider with forceRefresh false]
    B --> C{Known to be expired?}
    C -->|No| D[Send token to archive]
    C -->|Yes| E[Call provider with forceRefresh true]
    D -->|HTTP 401| E
    D -->|Success| F[Return data]
    E --> G[Send fresh token to archive]
    G -->|Success| F
    G -->|HTTP 401| H[Return invalidToken]
```

The client reuses a token in memory and shares concurrent token requests on the same client. It checks the JWT expiry when present. For opaque tokens, it relies on the archive to reject an invalid token. When `forceRefresh` is true, bypass your stored token. Returning the rejected value again can cause another 401. Only one authentication retry is allowed per archive request. HTTP 403 never triggers renewal.

Use a stable, opaque, nonsecret `userID` for telemetry cache reuse. Configuration diagnostics redact `providerCacheIdentifier`. This identifier does not authenticate the user.

## Load telemetry

Pass the client returned by any example above to this function. Reuse it across requests for the same user. A successful client initializer alone does not confirm that sign-in succeeded.

```swift
import SwiftF1Telemetry

func monzaSampleCount(client: F1Client) async throws -> Int? {
    let session = try await client.session(year: 2024, meeting: "Monza", session: .qualifying)
    guard let lap = try await session.fastestLap(driver: "16") else { return nil }
    let trace = try await session.telemetry(for: lap)
    return trace.samples.count
}
```

## CLI and servers

Inject secrets into the process environment through your secret manager. Run `swift run f1-cli 2024 Monza Q LEC` or use `F1Client()`. The package does not read `.env` files.

The default `.environment` setting selects a source at client creation, in this order.

1. A nonempty `F1_TOKEN` selects a fixed subscription token. An expired token still takes precedence. Remove the variable and recreate the client to use native sign-in.
2. `F1_USERNAME` selects native sign-in. The client reads `F1_PASSWORD` on demand. Create a new client when the username changes.
3. Without either, the client makes anonymous requests. Use `.anonymous` to ignore all environment credentials explicitly. Protected downloads still require authentication.

## Security and distribution

- **iOS apps** — Keep credentials and tokens out of source code, build settings shipped with the app and bundled files. Use the user's own account. On account changes, sign out, discard the previous user's sessions and displayed data, and create a fresh client. See the [SwiftUI example](../swiftui-integration.md).
- **Backends** — Isolate each user's client, token storage and telemetry cache. Avoid changing process-wide environment variables per request. Keep secrets out of command arguments, logs, analytics and error reports. Never send a shared login or bearer token to app installations.
- **Both** — Anyone with a valid [bearer token](https://www.rfc-editor.org/rfc/rfc6750#section-5.3) may be able to use it. Treat it as a secret even if the password remains private.
- **Distribution** — Review [F1 TV subscription terms, section 9.2](https://www.formula1.com/en/information/f1-tv-subscription-terms.384sQqjslhQ2Rhm1LdKgfD) before distributing an app or serving telemetry to others. The terms restrict account sharing, redistribution and use of timing data outside the supplied platform. Individual sign-in or a backend does not itself grant distribution rights.

## Sign out

```swift
import SwiftF1Telemetry

func signOut(client: F1Client) async throws {
    try await client.logout(clearCache: true)
}
```

Use `logout()` to keep cached telemetry. Logout cancels active downloads and pending retries for this client. Each new archive attempt checks authorization. Requests already sent to F1 cannot be recalled.

Both forms disable further archive reads by this client and its sessions, cancel pending login and release the client's credential source. Discard previously returned data separately. Local logout does not revoke the token on the F1 server or clear credentials supplied by the app. Create a new client to sign in again.

For native clients configured with `persistToken: true`, logout invalidates other clients with the same setting and username in this process, even on platforms without Keychain. On Apple platforms it also deletes the Keychain entry. The static `try F1Authentication.removeStoredToken(username: email)` has the same effect on these logins. Handle `.storageFailed` and retry deletion when Keychain access becomes available. For clients using the default `persistToken: false`, call `logout()` on each instance.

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
