# Change Log

## 10.4.0

### Breaking changes in 10.4.0

* **Breaking:** `requireAuthentication` and the role and permission checks no longer let every `OPTIONS` request through, which ran a handler of `app.all` without a login. A CORS preflight is answered with an empty `204`; any other `OPTIONS` request needs an allowed user. Run `cors()` before the checks, and put an `OPTIONS` handler of your own before them
* **Breaking:** On a `HookedService` that wraps another, the hooks of the inner one see the request when `restrictToOwner` reads a record to check its owner, where they saw an internal call. A user who may not `read` there can no longer `modify`, `update` or `remove` their own records: allow them to `read`, or put `restrictToOwner` on the inner service. If those hooks hide the owner field from clients, a user's own records are a `404`: put it on the inner service. The hooks of a service inside a `service.map` still see an internal call
* **Breaking:** `logout` leaves the request without a user: a handler after it that reads the user, and every check, gets a `401`, or fails, where it had the user who logged out. Read the user before `logout`. This includes the injected `AuthToken`, and a user that a middleware registered as a factory or a `Future<User>`, but not one of a type other than that of `AngelAuth`, as of an API key: `requireAuthentication<ApiClient>()` still passes. An untyped `AngelAuth` cannot tell these apart, so a user that a middleware registered may stay: use an `AngelAuth<User>`
* **Breaking:** A singleton or factory of the `User` type in the container of the app is no longer taken for the user of a request: it passed checks without a JWT, and a login with a wrong password got a JWT. If such a factory works out the user of each request, register the user in the container of the request instead, as in a middleware. `restrictToOwner` and `associateCurrentUser` are a `401` too
* **Breaking:** If a `tokenCallback` logs the user out and returns `null`, `authenticate` is a `401`, or redirects to `failureRedirect`. The answer was a `200` with a JWT that worked, `callback` was given it too, and `onLogin` was told of the login. If it signs another user in, the answer has the user and JWT of that one
* **Breaking:** An empty `jwtKey` throws an `ArgumentError`: anyone could forge the JWTs of such an app, as of one whose environment variable was not set. A key of fewer than 32 characters is warned about
* **Breaking:** `POST /auth/token` sets no `token` cookie for a JWT sent in a form, or in the query without a JSON body: another site could sign a visitor in to its own account so. The answer still has the new JWT. Send it as JSON to get the cookie. `authenticate` sets none either when it renews a JWT of the query, for a user a handler has read before
* **Breaking:** `login` of a token that has expired, or, with `enforceIp`, is of another IP address, is a `401`: it signed the user in for that request. `AuthToken.validate` checks only the signature
* **Breaking:** A token whose `lifeSpan` is below 0, other than `-1`, has expired, where it was valid for ever: as one of the time left of a subscription that has ended. Such a `jwtLifeSpan` or `maxRenewedLifeSpan` throws an `ArgumentError`

### New in 10.4.0

* **`renewPayload`:** The payload of a renewed JWT, by `POST /auth/token` or `authenticate`, given the user and the old token. Set it if you keep roles in the JWT: without it, the payload is kept, so a role taken away stays in every JWT that is renewed

* **`maxRenewedLifeSpan`:** The longest lifespan of a renewed JWT, in milliseconds; `jwtLifeSpan` by default, and `-1` for no limit. Raise it to keep a longer `lifeSpan` that a `tokenCallback` sets, as for "remember me"

* **Signing a connection in:** `AngelAuth.signIn` makes a user and a token those of a request, in place of any it has. `currentUser` gives the user a request has already, without reading its JWT, `currentToken` its token, and `isLoggedOut` tells whether it was logged out. `onSessionChange` fires when any of them changes. `angel3_websocket` 10.2.1 needs them

### Fixes in 10.4.0

* **Preflights of `forceBasicAuth`:** It answers a CORS preflight with an empty `204`, as the other checks do, where it was a `401`. `cors()` answers one first, unless `preflightContinue` is set
* **Users that are `null`:** With a nullable `User` type, `null` registered in the container of a request is no user. It passed `requireAuthentication` without a JWT, and a login with the right password was a `401`. Nor is there a user if a factory of the request throws a `401`, or if a `Future` of the user that the app finds itself gives `null`
* **Users found by a middleware:** A `Future<User>` in the container of the request is its user for `requireAuthentication`, the checks and the hooks, before that of a JWT. Checks were a `401` without a JWT. `findUser` looks for it, for code that calls `currentUser` before any check. It goes before the user of the JWT also if a handler read the `AuthToken` first, and a JWT of another user then does not count. One registered after another that found no user is asked too. If a login begins while it is looked up, code waiting for it does not get the user of that login unless it is accepted. `authenticate` renews the JWT of that user, not of the one whose JWT was read
* **Users found by a middleware, after a login:** A handler that injects the `User`, or reads the `Future<User>`, gets the user who logged in. If a middleware had registered a `Future<User>`, it got the user of that, or its `401`, while the checks saw the user who logged in
* **Injecting a registered user:** If a middleware registered a `User`, a handler with a `User` parameter gets that one, as the checks do. With `MirrorsReflector`, it got the user of the JWT, or a `401` without one. `makeAsync<AuthToken>()` is a `401` if the JWT is of another user
* **Roles of a user who signs in again:** If a handler registered its own object for the user of a socket, the socket gets the roles of its new JWT, where it kept those of that object, also after they were taken away
* **Roles during a login:** In a `tokenCallback`, `req.authorities` is of the user who signs in. It was of the user of the JWT the request came with, or a `401` without one
* **Roles of a registered user:** A user that a handler registered no longer gets the roles of another user's JWT, or of a token given to `login`: a check is a `401`
* **Renewed JWTs:** `POST /auth/token` keeps the lifespan of a JWT shorter than `jwtLifeSpan`, where it became the default; a longer one still does. `authenticate`, for a user who is signed in already, does the same, and keeps the JWT's payload
* **`exp` claims:** A JWT whose `exp` is before its `iat` is a `401`, where it was valid for ever, as is one whose `exp` is not a number
* **Refused logins:** A `tokenCallback` that throws leaves the request as it was before the login, if you catch the error: the refused user is no longer in its container, passes no check, and gets no `token` cookie of a `login` in the callback, nor are `onLogin` and `onLogout` told of what the callback did. A `token` cookie that the app set itself is kept, also if the callback calls `logout`
* **Logging in with a token of your own:** If a `tokenCallback` calls `login` with its own token for the same user, the answer and `callback` get the JWT of that token, as the cookie does. They got another, of the default lifespan and without its payload
* **`login` with a token without an IP address:** With `enforceIp`, the JWT gets the IP address of the request. The login succeeded, but every request after it was a `401`
* **`protectCookie`:** A cookie with only an `expires` keeps it, where it got a `Max-Age` of the JWT's lifespan, which browsers go by
* **Several `token` cookies:** A browser sends an old one too after a change of `cookieDomain` or `cookiePath`: one that can sign its user in now goes before one that cannot. Every request was a `401`, also after another login. Of several that can, the one issued last counts, where a user who had just signed in could still be the previous one
* **Logins that `callback` refuses:** If the `callback` of `AngelAuthOptions` throws, the login is refused, as by a `tokenCallback`. The answer was the error, but with a cookie that worked, and `onLogin` was told. It is now told once the `callback` is done, so also after one that streams. What it did to the response is undone too, as it may have given the JWT away: also headers such as `Retry-After`, which an error handler can set. One that throws after it has begun to send its answer is too late: the login stands
* **Logins whose answer fails:** If `deserializer` throws while it loads the user of the JSON answer, the login is refused, without a cookie. The answer was that error, but with a cookie that worked, and `onLogin` was told
* **Several `Authorization` headers:** They are a `400`, where they were a `500`
* **Unreadable login forms:** With `LocalAuthStrategy`, malformed JSON is a `400`, and a body that is too large a `413`, where they were a `401`, as of a wrong password. An empty body still is, and `forceBasic` still asks for a password
* **Very long lifespans:** A token of a `lifeSpan` that ends after the year 275760 ends then, where it had expired already, or threw an error. An infinite `jwtLifeSpan` throws an `ArgumentError`
* **`AuthToken.parse`:** An `iat` or `exp` that is no date is a `401`, where it threw a `RangeError` or an `UnsupportedError`
* **Keys beyond Latin-1:** A `jwtKey` with such characters is warned about, as only the low byte of each counts
* **`login` with a payload that is not JSON:** The error it throws leaves the request as it was. If a handler caught it, the request was signed in, without a cookie
* **Login after `logout`:** In the same request, `authenticate` checks the credentials, where it answered with the user who logged out, and the new user is of that request too. So does one that is still running during the `logout`: the checks and the `token` cookie have the same user after both, and a user who signs in after the `logout` stays
* **The `token` cookie:** It lasts as long as its JWT, also if a `tokenCallback` changed the `lifeSpan`, and 400 days if only that JWT never expires. With a `reviveGracePeriod`, it lasts that much longer, so that a browser can renew the expired JWT. A cookie that has expired, or is of another key or IP address, gives way to a JWT in the query, or in the body of `POST /auth/token`, unless only the cookie can still be renewed, and `forceBasicAuth` asks for a password, also if the user of the cookie was deleted. A login after a `logout`, or another login, in the same request sets it
* **Logging out while a session store is down:** `logout` succeeds, and expires the `token` cookie, if a factory of the user that a middleware registered throws an error, which it logs. It failed with that error, so the browser stayed signed in. `onLogout` is told of the user of the JWT, if a handler had read it
* **Deleted users:** A `deserializer` that throws a `404`, as the `read` of a service does, makes a JWT a `401`, and `login` and `loginById` a `403`
* **JWTs still being read:** If a handler does not wait for the `AuthToken`, a JWT read during a `logout` no longer signs the request in again, nor does one read during a login replace the new JWT in the answer. Handlers waiting for it get the user who has signed in since, unless that login may still be refused, or a `401`. `ignoreRequestJwt` also stops a JWT that is still being read. After a refused login, the request still has the user and roles of its JWT
* **Untyped `AngelAuth`:** A login with a `tokenCallback` no longer fails with a `500`, and a subclass of an untyped `AngelAuth` can be configured
* **Payloads:** A JWT's payload may hold nested maps of any key type
* **Local strategy:** `forceBasic` accepts Basic credentials without `allowBasic`
* **`ExternalAuthOptions`:** Equal options have equal hash codes
* **Dependencies:** Requires `angel3_container` 10.3.0 and `angel3_framework` 10.6.0

## 10.3.0

### Breaking changes in 10.3.0

* **Breaking:** A request without a valid user is refused with a `401` and `WWW-Authenticate: Bearer`, where it was a `403`. This covers `requireAuthentication`, the token revival route, and a JWT that has expired, is of another IP address (with `enforceIp`), or is of a user who no longer exists. A `403` now means a signed-in user who is not allowed, so clients that sign in again on a `403` should do so on a `401`. `login` and `loginById` of an unknown user are still a `403`
* **Breaking:** An app has one `AngelAuth`: configuring a second throws a `StateError`. They used to share the `token` cookie and the revival route. For several kinds of user, give one `User` type roles

### New in 10.3.0

* **Roles and permissions:** `await req.authorities` gives the `Authorities`, the roles and permissions, of a request's user. They come from a user that is `HasAuthorities`, or from `AngelAuth.authoritiesOf`; with neither, a check is a `500`, and never passes. `roleHierarchy` lets a role include others, and `Authorities.fromClaims` reads roles kept in a JWT
* **Route checks:** `requireRole`, `requireAnyRole`, `requireAllRoles`, `requirePermission`, `requireAnyPermission` and `requireThat` answer `401` without a user, and `403` to a user who is not allowed. `angel3_openapi` 10.2.0 lists the roles
* **Controller annotations:** `@RequireRole`, `@RequireAnyRole`, `@RequireAllRoles`, `@RequirePermission` and `@RequireAnyPermission` guard a controller or a method
* **Service hooks:** `restrictToRoles` and `restrictToPermission` guard service methods. `restrictToOwner` limits users to their own records: others' are left out of `index`, and are a `404` elsewhere. `associateCurrentUser` sets the owner of a new record. Server-side calls pass these hooks unless `allowInternal` is `false`
* **Limits of `restrictToOwner`:** It does not check `create`, and does not filter the events of `angel3_websocket`, which go to every client. Records that are not maps need `ownerOf`, and data that is not a map needs `assign`
* **Empty lists:** The checks, hooks and annotations that take a list of roles or permissions throw an `ArgumentError` for an empty one
* **Identity providers:** `RoleMapping` maps the groups of an identity provider to roles, and drops the groups it does not name
* **Ignored JWTs:** `AngelAuth.ignoreRequestJwt` makes the JWT of a request not count, for one that should not be trusted
* **`userType` and `serializeUser`:** `AngelAuth.userType` is its `User` type, for code that signs a user in itself, and `serializeUser` gives a user's ID through an `AngelAuth<dynamic>`, as of `container.make<AngelAuth>()`, where reading `serializer` throws a `TypeError`
* **Dependencies:** Requires `angel3_framework` 10.5.0

### Fixes in 10.3.0

* **Query tokens:** With `allowTokenInQuery`, a query string that cannot be decoded is a `400`
* **`requireAuthentication`:** With `throwError: false`, it returns `false` only if the request has no valid JWT. Other errors, such as a database that is down, are thrown
* **`logout`:** `onLogout` is always given the user of the request's JWT, not only if an earlier handler had read the user
* **Basic credentials:** An empty password is a `401`, not a `400`, and a password may contain line breaks
* **Logging:** `ExternalAuthOptions` logs under its own name, not as `VirtualDirectory`

## 10.2.0

### Changes in 10.2.0

* **SDK:** Requires Dart 3.14 or later, where it required 3.13

## 10.1.0

### New in 10.1.0

* **Documents:** `requireAuthentication` and `forceBasicAuth` are tagged with a `SecurityRequirement`, so that `angel3_openapi` documents the security of the routes they protect. Requires `angel3_framework` 10.2.0

## 10.0.2

### Fixes in 10.0.2

* **Docs:** The README is rewritten in plain English, with sections on trying several strategies, what a login answers, protecting routes and logging out. Its strategy list sample named a `basic` strategy that was never registered, and its popup sample used an undefined `authOptions`; both now work

## 10.0.1

### Breaking changes in 10.0.1

* **Breaking:** JWTs are issued with `"iss": "angel3_auth"`, where it was `"angel_auth"`. JWTs issued before are still accepted, as `iss` is not checked; update code of your own that checks it
* **Breaking:** The default realm of `forceBasicAuth` is `angel3_auth`, as documented, where it sent `angel_auth`; browsers that remembered Basic credentials for the old realm ask for them once more. Pass `realm: 'angel_auth'` to keep it

### Fixes in 10.0.1

* **Logout:** Once `logout` redirects to `successRedirect`, no handler after it runs
* **Local strategy:** Without valid form credentials, it returns `null`, so that `authenticate` tries the next strategy of a list, as documented. If none is left, `authenticate` answers a 401, or redirects to its `failureRedirect` with a 302. Invalid Basic credentials, and `forceBasic`, still answer a 401
* **`authenticate`:** No strategy runs after one that has answered the request, which wrote to the closed response. The JSON answer of a login no longer serializes the user twice
* **`onLogin`:** It is told of every new accepted login, also one answered by a redirect or a callback. With one `AngelAuth` on several apps, `onLogin` and `onLogout` close with the last app, not the first
* **Basic authentication:** `forceBasicAuth` sends its `WWW-Authenticate: Basic` challenge, a 401, to a request of no JWT, where it was a 403 once `AngelAuth` was configured; a JWT that is not valid, as one that has expired, is still a 403
* **`requireAuthentication`:** Called with `throwError: false`, it returns `false` for a request of no JWT, where it threw a 403
* **`login` and `loginById`:** A user that does not exist is a 403, where it was logged in as `null`. `login` trusts its token, which the caller must have verified, as by `AuthToken.validate`. A request whose user is known already keeps that user; the new one is of the next request
* **`configureServer`:** Configuring an app again with the same instance does nothing, where it threw a `StateError`; another instance of the same user type still throws
* **`ExternalAuthOptions`:** `==` compares `clientSecret` and `redirectUri`, which it compared with themselves
* **Popup page:** `confirmPopupAuthentication` escapes `<` in its script, so an `eventName` of `</script>` cannot end it

## 10.0.0

### Breaking changes in 10.0.0

* **Breaking:** `POST /auth/token` no longer revives expired JWTs, which made a stolen JWT valid for ever. It renews a valid one, or one expired within the new `reviveGracePeriod` (default: none), whose user still exists
* **Breaking:** `jwtLifeSpan` defaults to one day (`AngelAuth.defaultJwtLifeSpan`); `-1` (never expire) is warned about with a fixed `jwtKey`
* **Breaking:** The `token` cookie is `SameSite=Lax` (the new `cookieSameSite`), against CSRF, and is set only when a user logs in or a JWT is revived, not for `Bearer` requests
* **Breaking:** `allowTokenInQuery` defaults to `false`; enable it for the browser WebSocket client of `angel3_websocket`
* **Breaking:** JWTs have standard `iat` and `exp` claims, in seconds; JWTs issued before are still read

### Fixes in 10.0.0

* **Logout:** Expires the `token` cookie, instead of setting it to `""`
* **JWTs:** Signatures are compared in constant time, a malformed JWT is a 401 instead of a server error, and a JWT without an IP keeps none. `Bearer` is matched whole and in any case
* **Local strategy:** With `allowBasic`, form logins work too; a malformed Basic header is a 400, and credentials are read as UTF-8
* **Streams:** `onLogin` and `onLogout` are broadcast streams, so logins are not kept in memory, and both close on shutdown
* **`authenticate`:** Returns once a strategy has answered the request itself, instead of throwing 401
* **Key:** The default `jwtKey` is of random characters, not control characters
* **Tests:** No longer use `MirrorsReflector`; `AngelAuth` needs no reflection
* **Docs:** The README tells how to install and use the package, and how to migrate from 9.x


## 9.1.0

* Require Dart >= 3.13

## 9.0.0

* Require Dart >= 3.12

## 8.4.0

* Require Dart >= 3.8
* Updated `lints` to 6.0.0
* Updated dependencies to the latest release

## 8.3.0

* Require Dart >= 3.6
* Updated `lints` to 5.0.0
* Updated dependencies to the latest release

## 8.2.0

* Require Dart >= 3.3
* Updated `lints` to 4.0.0

## 8.1.1

* Updated repository link

## 8.1.0

* Updated `lints` to 3.0.0

## 8.0.0

* Require Dart >= 3.0
* Upgraded `http` to 1.0.0
* Fixed failed `successRedirect` test case
* Fixed failed `failureRedirect` test case
* Fixed failed `login` test case
* Fixed failed `force basic` test case
* Added `example1` and `example2`

## 7.0.1

* Fixed linter warnings

## 7.0.0

* Require Dart >= 2.17

## 6.0.0

* Require Dart >= 2.16

## 5.0.0

* Skipped release

## 4.1.2

* Fixed `requireAuthentication` to work correctly with null-safety type

## 4.1.1

* Changed `userId` field of `AuthToken` to String type
* Changed `serializer` return value to String type
* Changed `deserializer` input parameter to String type

## 4.1.0

* Updated linter to `package:lints`

## 4.0.5

* Added support for verifier function to return an empty Map instead of null
* Fixed `canRespondWithJson` option to return data in the response body when set to true

## 4.0.4

* Changed `serializer` and `deserializer` parameters to be required
* Fixed HTTP basic authentication
* All 31 unit tests passed

## 4.0.3

* Fixed "failureRedirect" unit test

## 4.0.2

* Added MirrorsReflector to unit test

## 4.0.1

* Updated README

## 4.0.0

* Migrated to support Dart >= 2.12 NNBD

## 3.0.0

* Migrated to work with Dart >= 2.12 Non NNBD

## 2.1.5+1

* Fix error in popup page.

## 2.1.5

* Modify `_apply` to honor an existing `User` over `Future<User>`.

## 2.1.4

* Deprecate `decodeJwt`, in favor of asynchronous injections.

## 2.1.3

* Use `await` on redirects, etc.

## 2.1.2

* Change empty cookie string to have double quotes (thanks @korsvanloon).

## 2.1.1

* Added `scopes` to `ExternalAuthOptions`.

## 2.1.0

* Added `ExternalAuthOptions`.

## 2.0.4

* `successRedirect` was previously explicitly returning a `200`; remove this and allow the default `302`.

## 2.0.3

* Updates for streaming parse of request bodies.

## 2.0.2

* Handle `null` return in `authenticate` + `failureRedirect`.

## 2.0.1

* Add generic parameter to `options` on `AuthStrategy.authenticate`.

## 2.0.0+1

* Meta update to improve Pub score.

## 2.0.0

* Made `AuthStrategy` generic.
* `AngelAuth.strategies` is now a `Map<String, AuthStrategy<User>>`.
* Removed `AuthStrategy.canLogout`.
* Made `AngelAuthTokenCallback` generic.

## 2.0.0-alpha

* Depend on Dart 2 and Angel 2.
* Remove `dart2_constant`.
* Remove `requireAuth`.
* Remove `userKey`, instead favoring generic parameters.

## 1.2.0

* Deprecate `requireAuth`, in favor of `requireAuthentication`.
* Allow configuring of the `userKey`.
* Deprecate `middlewareName`.

## 1.1.1+6

* Fix a small logic bug that prevented `LocalAuthStrategy`
from correctly propagating the authenticated user when
using `Basic` auth.

## 1.1.1+5

* Prevent duplication of cookies.
* Regenerate the JWT if `tokenCallback` is called.

## 1.1.1+4

* Patched `logout` to properly erase cookies
* Fixed checking of expired tokens.

## 1.1.1+3

* `authenticate` returns the current user, if one is present.

## 1.1.1+2

* `_apply` now always sends a `token` cookie.

## 1.1.1+1

* Update `protectCookie` to only send `maxAge` when it is not `-1`.

## 1.1.1

* Added `protectCookie`, to better protect data sent in cookies.

## 1.1.0+2

* `LocalAuthStrategy` returns `true` on `Basic` authentication.

## 1.1.0+1

* Modified `LocalAuthStrategy`'s handling of `Basic` authentication.
