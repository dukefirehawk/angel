# Angel3 Authentication

![Pub Version (including pre-releases)](https://img.shields.io/pub/v/angel3_auth?include_prereleases)
[![Null Safety](https://img.shields.io/badge/null-safety-brightgreen)](https://dart.dev/null-safety)
[![Discord](https://img.shields.io/discord/1060322353214660698)](https://discord.gg/3X6bxTUdCM)
[![License](https://img.shields.io/github/license/dart-backend/angel)](https://github.com/dart-backend/angel/tree/master/packages/security/auth/LICENSE)

Authentication for Angel3, inspired by Passport. You register strategies, such as a username and password, and `AngelAuth` signs the user in with them. It issues a JWT, and gives every later request that carries the JWT its user. The [User Guide](https://angel3-docs.dukefirehawk.com/guides/authentication) has more details.

- [Installation](#installation)
- [Strategies](#strategies)
- [Usage](#usage)
  - [Trying several strategies](#trying-several-strategies)
  - [What a login answers](#what-a-login-answers)
  - [Protecting routes](#protecting-routes)
  - [Logging out](#logging-out)
- [Security defaults](#security-defaults)
- [Popup authentication](#popup-authentication)
- [Migrating from 9.x to 10.0.0](#migrating-from-9x-to-1000)

## Installation

In your `pubspec.yaml`:

```yaml
dependencies:
  angel3_auth: ^10.4.0
```

## Strategies

- **Bundled.** `LocalAuthStrategy` checks a username and password, from the form or, with `allowBasic` or `forceBasic`, from an `Authorization: Basic` header.
- **Others.** Strategies such as OAuth2 ([`angel3_auth_client`](https://pub.dev/packages/angel3_auth_client)) and Twitter are separate packages on pub.

## Usage

Read the [User Guide](https://angel3-docs.dukefirehawk.com/guides/authentication) first. Then:

1. Create an `AngelAuth`. Its `serializer` turns a user into an id for the JWT, and its `deserializer` turns that id back into a user.
2. Configure the app with it.
3. Register strategies under names, and route `authenticate` with a name.

```dart
import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';

void main() async {
  var app = Angel();
  var auth = AngelAuth<User>(
    serializer: (user) => user.id ?? '',
    deserializer: (id) => fetchAUserByIdSomehow(id),
  );

  // Reads the JWT of each request, and gives its user to the handlers.
  await app.configure(auth.configureServer);

  auth.strategies['local'] = LocalAuthStrategy((username, password) {
    // Look the user up. Return them if the password is right, or `null`.
    return null;
  });

  app.post('/auth/local', auth.authenticate('local'));

  var http = AngelHttp(app);
  await http.startServer('127.0.0.1', 3000);
}

class User {
  String? id, username, password;
}

Future<User> fetchAUserByIdSomehow(String id) async {
  // Fetch a user somehow...
  throw UnimplementedError();
}
```

`configureServer` also routes `POST /auth/token`, which exchanges a JWT for a new one ([how](#roles-in-a-renewed-jwt)). Configuring the same app again with the same `AngelAuth` does nothing. Configuring it with another `AngelAuth` of the same user type throws.

### Trying several strategies

Give `authenticate` a list of names, or a single comma-separated string such as `'local,basic'`:

```dart
auth.strategies['basic'] =
    LocalAuthStrategy(verifyPasswordSomehow, allowBasic: true);

app.post('/auth/any', auth.authenticate(['local', 'basic']));
```

- The strategies are tried in turn. When one succeeds, the rest are skipped.
- A strategy that fails returns `null`, so the next one is tried.
- A strategy that answers the request itself, such as with a redirect, stops the loop.
- If the last one fails, the answer is a `401 Not Authenticated`, or a redirect to `failureRedirect` if it is given.
- A name that has no strategy throws an `ArgumentError`.

`LocalAuthStrategy` returns `null` when the form has no valid credentials. A body it can't read, such as malformed JSON, is a 400, and one that is too large a 413. Invalid Basic credentials, and `forceBasic`, answer a 401 with a Basic challenge.

### What a login answers

Once a strategy succeeds, `authenticate` issues a JWT and sets the `token` cookie. Then it answers in the first way that applies, from the `AngelAuthOptions` you pass it:

1. **`tokenCallback`**, given the `AuthToken` and the user. If it returns something other than `null`, that is the answer, and `authenticate` sets no `token` cookie, so that a callback can ask for a second factor first: call `auth.login(token, req, res)` in it to set the cookie. Otherwise the login continues, with any changes the callback made to the token, or with the token that it gave `login`, if it called that for the same user.
2. **`callback`**, given the JWT, such as `confirmPopupAuthentication()` (see [Popup authentication](#popup-authentication)).
3. **`successRedirect`**: a redirect to it.
4. **JSON**: `{"data": user, "token": jwt}`, if the request accepts JSON and `canRespondWithJson` is `true`, which is the default.
5. **`true`** otherwise, so that the next handler runs, as for Basic authentication.

`onLogin` tells you of every new login once it is accepted, however it is answered. It is not told of a login that `tokenCallback` or `callback` refuses, nor of a user who was already signed in. With a `callback`, it is told once that has finished, so put a long stream on a route of its own.

To refuse a login, throw from `tokenCallback`. An error of `callback` refuses it too, unless it has begun to send its answer, and with it the cookie; so does one of `deserializer`, which loads the user of the JSON answer. Prefer `tokenCallback`, which runs before there is a JWT to give away: when `callback` throws, the response is put back as it was, so headers that it set, such as `Retry-After`, are lost: set them in an error handler. With `angel3_shelf`, that needs its version 10.1.2: before, text that it wrote is still sent. If you catch the error and go on, the request is as it was before the login: it has the user it had, or the one of its JWT, if any. The callback runs with the request signed in as the user, so what it injects or checks is of the new user. A callback that calls `logout` instead, and returns `null`, refuses the login too, with a 401 or `failureRedirect`, and the request stays logged out. If it signs another user in after that, the response has the user and JWT of that one.

To sign a user in from your own code, use `login` with an `AuthToken` you have verified, for example with `AuthToken.validate`, or `loginById` with a user id. Both throw a 403 if the user doesn't exist. If the request already has a user, it keeps that user, and the new one applies from the next request.

### Protecting routes

A handler gets the request's user with `req.container!.makeAsync<User>()`. A middleware that finds the user itself, as by an API key, can register it in `req.container`, as a `User` or a `Future<User>`: that user goes before the one of a JWT, also if a handler has read the `AuthToken` of the JWT before the first check. If they are different users, the JWT doesn't count from then on. The user's roles need an `AuthToken` of the same user. Such a `Future` may read the JWT, but not `req.authorities`, nor run `authenticate`, which wait for it. After a `logout`, the request has no such user either.

- **`requireAuthentication<User>()`** refuses a request without a user with a 401 and a `WWW-Authenticate: Bearer` challenge. Called with `throwError: false`, it returns `false` instead, for no JWT or one that isn't valid; another error, as a 503 from a deserializer whose database is down, is still thrown.
- **`forceBasicAuth<User>()`** answers a request with no JWT, or with a `token` cookie that signs no one in, with a 401 and a `WWW-Authenticate: Basic` challenge, so a browser asks for a username and password. Its realm is `angel3_auth` by default; pass `realm` for another one.
- **An invalid JWT**, such as one that has expired, one of another IP address with `enforceIp`, or one whose user no longer exists, gets a 401 from both.
- **API documents.** Both are tagged with a `SecurityRequirement` of `angel3_framework`, so the OpenAPI documents of `angel3_openapi` list the security of the routes they protect, of `chain` too.

```dart
app.get('/me', chain([
  requireAuthentication<User>(),
  (req, res) => req.container!.makeAsync<User>(),
]));
```

### Roles and permissions

Routes, controllers and services can require roles or permissions of the user. The checks answer 401 without a user, and 403 to a user without the role or permission, whose body doesn't name it. They answer a CORS preflight with an empty 204, so use `cors()` before them for its headers; any other `OPTIONS` request is checked like the rest.

Give `AngelAuth` the roles of a user in one of two ways. The user type can implement `HasAuthorities`:

```dart
class User implements HasAuthorities {
  final String id;
  @override
  final Set<String> roles;
  @override
  Set<String> get permissions => const {};
  User(this.id, this.roles);
}
```

Or `authoritiesOf` gives them, for a type you can't change, such as a generated ORM model, or for roles kept in the JWT:

```dart
var auth = AngelAuth<User>(
  serializer: (user) => user.id,
  deserializer: users.byId,
  authoritiesOf: (user, token) => Authorities(roles: user.roleNames.toSet()),
  // An admin is also an editor, and an editor a viewer.
  roleHierarchy: RoleHierarchy({'admin': {'editor'}, 'editor': {'viewer'}}),
);
```

Without either, a check throws a `StateError`, a 500: it never lets a request through. With roles from the database, as `deserializer` loads the user on each request, a change of roles applies at once. With `Authorities.fromClaims(token.payload)`, roles kept in the JWT apply until it expires, and a renewed JWT has them too, so a user keeps a role you take away for as long as they renew it. Give `AngelAuth` a `renewPayload` to refresh them ([how](#roles-in-a-renewed-jwt)). Over a WebSocket, the user is loaded once, when the socket signs in, so its roles stay as they were then until it reconnects.

**Routes:** `requireRole`, `requireAnyRole`, `requireAllRoles`, `requirePermission`, `requireAnyPermission`, and `requireThat` for any other check:

```dart
app.chain([requireRole('admin')]).get('/admin/users', listUsers);
app.chain([requireAnyRole(['analyst', 'admin'])]).get('/reports', reports);
app.chain([
  requireThat('an editor during office hours', (req, authorities) =>
      authorities.hasRole('editor') && DateTime.now().hour < 18),
]).post('/publish', publish);

// In a handler:
if (!(await req.authorities).hasPermission('posts:publish')) {
  throw AngelHttpException.forbidden();
}
```

**Controllers:** `@RequireRole`, `@RequireAnyRole`, `@RequireAllRoles`, `@RequirePermission` and `@RequireAnyPermission`, on the class or on a method. A method's annotations add to its class's. They are read through the reflector, as `@Expose` is.

```dart
@Expose('/posts')
@RequireRole('editor')
class PostController extends Controller {
  @Expose('/:id', method: 'DELETE')
  @RequirePermission('posts:delete')
  Future<void> remove(String id) => posts.delete(id);
}
```

**Services:** hooks that restrict a service's methods, and its records to their owners:

```dart
final posts = app.use('/api/posts', PostService()) as HookedService;
posts
  ..beforeAll(restrictToRoles(['user']))
  ..beforeAll(restrictToOwner(
    field: 'authorId',
    idOf: (User user) => user.id,
    bypassRoles: ['admin'],
  ))
  ..beforeCreated.listen(
    associateCurrentUser(field: 'authorId', idOf: (User user) => user.id),
  );
```

- `restrictToRoles` and `restrictToPermission` require a role or permission.
- `restrictToOwner` lists only the user's records, answers 404 for another user's record (not 403, so that IDs can't be probed) and for one the service doesn't have, reading it with the call's `params`, and keeps the owner on `modify` and `update`. A user with one of `bypassRoles` isn't limited. Records are read as maps; `ownerOf` reads the owner of another type. To list, it passes the user's ID in the query and also drops any record of another owner from the results, in case the service ignores the query; the hooks after it still run. Records that aren't maps need `ownerOf`, or `index`, `read`, `modify`, `update` and `remove` throw a `StateError`. Data that isn't a map needs `assign`, which sets the owner as `associateCurrentUser`'s does, or `modify` and `update` throw, as a user could otherwise give their record to someone else. It doesn't check `create`: use `associateCurrentUser`. Register it as a `before` hook: as an `after` hook it can still filter `index` and check `read`, lets `create` pass, and throws for `modify`, `update` and `remove`, whose change is already made. On a service made with `service.map`, whose inner service has hooks of its own, those hooks see the read of the record that checks its owner as a call without a request: with `allowInternal: false`, they refuse it with a 403. Put `restrictToOwner` on the inner service there.
- **WebSockets:** `restrictToOwner` limits what the service's methods return, not the events `angel3_websocket` sends. Every connected client receives the `created`, `modified`, `updated` and `removed` events of every record, whoever owns it. Filter them yourself, with a `ws:filter` on the service, or don't expose an owner-restricted service over WebSockets.
- `associateCurrentUser` sets the owner of a new record, overwriting any the client sent.
- Give `idOf` a typed, non-nullable parameter, as `(User user) => user.id`: the hooks look up the user by that type, and throw an `ArgumentError` for an untyped or nullable one. A user whose `idOf` is `null` gets a 403. IDs are compared as values, and as text when either is a number or a string, so a user ID of `'7'` owns a record of `7`, and a `UuidValue` a record of its text. The query of `index` is compared by the service, `MapService` strictly, so let `idOf` return the ID in the type the records store it in, or `index` may list fewer records than `read` returns.
- The checks of a list of roles or permissions throw an `ArgumentError` for an empty list, which would let everyone through or no one.
- Calls without a request, from server code, pass the hooks. Give `allowInternal: false` to refuse them.

**Roles from an identity provider:** map its groups, as SAML's `groups` attribute or an OIDC claim, to roles with `RoleMapping`, when the user signs in. Groups it doesn't name give no role, so a group created at the identity provider can't grant `admin` by its name:

```dart
const mapping = RoleMapping({
  'cn=app-admins,ou=groups,dc=example,dc=com': {'admin'},
  'Engineering': {'editor'},
});
final roles = mapping.rolesOf(assertion.attributes['groups'] ?? const []);
```

**API documents:** the checks list their roles in the `security` of the OpenAPI documents of `angel3_openapi` 10.2.0, with a 403 response. Permissions are listed as roles.

An app has one `AngelAuth`, of one `User` type: a second one throws in `configureServer`. Give one `User` type roles for its kinds of user, such as `staff` and `customer`.

### Logging out

`logout` expires the `token` cookie, tells `onLogout` of the request's user, of its JWT, and redirects to `successRedirect` if you give one. No handler after it runs once it has redirected. Without a `successRedirect`, it goes on to the handlers after it, which answer the request; on a route of its own, it would answer 404. The request has no user and no `AuthToken` after it, so read them before; a login after it signs in the new one. A user of a type other than that of your `AngelAuth`, which the app finds itself, as an `ApiClient` by an API key, isn't logged out. An untyped `AngelAuth` can't tell your users from those, so one that a middleware registered may still pass the checks after `logout`: use an `AngelAuth<User>`.

```dart
app.post('/auth/logout', auth.logout(AngelAuthOptions(successRedirect: '/')));

// Or, answering of a handler after it:
app.post('/api/logout', chain([auth.logout(), (req, res) => {'ok': true}]));
```

A JWT is not revoked. A copy of it stays valid until it expires.

## Security defaults

- **JWT lifetime.** A JWT expires after a day. Set `jwtLifeSpan`, in milliseconds, for another lifetime. `-1` means it never expires, and a warning is logged if you also give a fixed `jwtKey`.
- **The JWT key.** Without a `jwtKey`, a random one is made on each start, so JWTs don't survive a restart and differ between instances. Give a fixed key from a secret to share them: at least 32 random ASCII characters, such as from `openssl rand -hex 32`. A warning is logged for a shorter key, or one with characters beyond Latin-1, and an empty one throws an `ArgumentError`.
- **Renewing.** `POST /auth/token` exchanges a JWT that is still valid for a new one with the same payload, or the one that `renewPayload` returns, [as below](#roles-in-a-renewed-jwt). It keeps its lifespan if that is shorter than `jwtLifeSpan`, and otherwise gets `jwtLifeSpan`. Set `maxRenewedLifeSpan`, in milliseconds, to let longer ones, such as those of a "remember me" login, keep theirs; `-1` sets no limit. An expired JWT is renewed only within `reviveGracePeriod`, which is none by default. The `token` cookie lasts that much longer than its JWT, so that a browser can still renew it; a JWT in the query, or in the body of that request, goes before a cookie that has expired, or is of another key or IP address, unless only the cookie can still be renewed. The user must still exist.
- **The cookie.** The `token` cookie is `HttpOnly`, `Secure` and `SameSite=Lax`; change `SameSite` with `cookieSameSite`. It is set when a user logs in or a JWT is renewed, not for requests that use an `Authorization: Bearer` header. `POST /auth/token` doesn't set it for a JWT that came in a form, or in the query without a JSON body, because another site can send those; the response still has the new JWT. Nor does `authenticate` when it renews a JWT of the query. `logout` expires it.
- **Changing the cookie's domain or path.** If you change `cookieDomain` or `cookiePath`, change the `jwtKey` too, which signs everyone out once. A browser keeps the old cookie beside the new one, and `logout` can't expire it: until its JWT expires, its user is signed in again after a logout. While a browser sends both, the JWT issued last counts.
- **Login forms.** Another site can post a form with its own username and password to your login route, so that a visitor unknowingly uses the attacker's account. `SameSite` doesn't stop that. Put the `CsrfFilter` of [`angel3_security`](https://pub.dev/packages/angel3_security) before the login route if it accepts forms.
- **IP address.** With `enforceIp`, which is on by default, a JWT is refused when it is used from a different IP address than the one it was issued to.
- **The query string.** A JWT in the query (`?token=`) is ignored unless `allowTokenInQuery` is `true`, because query strings end up in logs, browser history and `Referer` headers.
- **Claims.** JWTs have `"iss": "angel3_auth"`, and the standard `iat` and `exp` claims in seconds.

### Roles in a renewed JWT

If you keep roles in the JWT, set `renewPayload` to read them again whenever a JWT is renewed, by `POST /auth/token` or by `authenticate` for a user who is already signed in. It gets the user, as `deserializer` loads them, and the old token:

```dart
var auth = AngelAuth<User>(
  serializer: (user) => user.id,
  deserializer: users.byId,
  authoritiesOf: (user, token) => Authorities.fromClaims(token.payload),
  renewPayload: (user, token) => {
    ...token.payload,
    'roles': user.roleNames.toList(),
  },
);
```

## Popup authentication

Single-page apps often open an OAuth login in a separate window. [`angel3_client`](https://pub.dev/packages/angel3_client) supports this, and works with the `confirmPopupAuthentication` callback of this package:

```dart
Future<void> configureServer(Angel app) async {
  app.get(
    '/auth/facebook',
    auth.authenticate(
      'facebook',
      AngelAuthOptions(callback: confirmPopupAuthentication()),
    ),
  );
}
```

It renders a small HTML page that sends the user's JWT to `window.opener` as a `token` event, and closes the window. Pass `eventName` for another event name. `angel3_client` [exposes the event as a Stream](https://pub.dev/documentation/angel3_client/latest/):

```dart
app.authenticateViaPopup('/auth/google').listen((jwt) {
  // Do something with the JWT
});
```

## Upgrading to 10.4.0

- **`OPTIONS` is checked.** `requireAuthentication` and the role and permission checks let every `OPTIONS` request through, so a handler registered with `app.all` ran without a login. Now they answer a CORS preflight with an empty 204, and any other `OPTIONS` request needs a user who is allowed. Run `cors()` before the checks, as with `app.fallback(cors())`, so that preflights get their headers. If you have an `OPTIONS` handler of your own behind a check, move it before the check.
- **Short-lived JWTs stay short-lived.** `POST /auth/token` gave every JWT the default lifespan. A JWT with a shorter `lifeSpan`, as set in a `tokenCallback`, now keeps it. One with a longer `lifeSpan` still gets the default, unless you raise `maxRenewedLifeSpan`.
- **An empty `jwtKey` is an error.** `AngelAuth(jwtKey: '')` throws an `ArgumentError`, where it started an app whose JWTs anyone could forge. If yours came from an environment variable that isn't set, set it, and treat the JWTs issued until then as untrusted.
- **`authenticate` keeps the payload.** For a user who is already signed in, the new JWT has the payload of the current one, where it was empty. If your `tokenCallback` only adds roles, one taken away stays: set `renewPayload`.
- **`POST /auth/token` sets no cookie for a form.** If your client sends the JWT in a form, or in the query, and relies on the cookie, send it as JSON instead. `authenticate` sets none either when it renews a JWT of the query, for a user who is already signed in.
- **`login` checks the token.** `auth.login` signed a user in with a token that had expired or was issued to another IP address. Now it is a 401. `AuthToken.validate` checks only the signature, so if you call `signIn` with a JWT of a client, check `isExpired()` and `ipAddress` too.
- **A negative `lifeSpan` is expired.** Only `-1` means that a token never expires. Any other negative `lifeSpan`, such as the time left of something that has ended, did too, and now makes a token that has expired. Give one that you calculate as `max(0, left)`, because it can be exactly `-1`. A `jwtLifeSpan` or `maxRenewedLifeSpan` like that throws an `ArgumentError`. JWTs already issued with one still never expire: change the `jwtKey` if you may have issued any.
- **`logout` leaves no user.** Handlers after `logout` had the user who logged out. Now the request has none, and checks answer 401. Read the user in a handler before it, or listen to `onLogout`.
- **A `tokenCallback` that logs out refuses the login.** The response was a 200 with a JWT that worked. Now it is a 401, or a redirect to `failureRedirect`, unless the callback returns an answer of its own.
- **A user in the app's container is no user of a request.** A singleton or factory of your `User` type in `app.container`, such as a `Map` of settings or a guest user, was taken for the user of every request: checks passed without a JWT, and a login with a wrong password got one. It no longer is. If a factory there works out the user of each request, as from a header, or a test signs a user in so, register the user in the container of the request instead:

  ```dart
  app.fallback((req, res) async {
    var user = await findUserOf(req);
    if (user != null) req.container!.registerSingleton<User>(user);
    return true;
  });
  ```

- **`restrictToOwner` around another hooked service.** The read that checks the owner now goes through the inner service's hooks as the user's own, not as an internal call. If those hooks refuse the user a `read`, `modify`, `update` and `remove` of their own records are a 403: allow them to `read`, or put `restrictToOwner` on the inner service. If those hooks remove the owner field from what clients get, every record is a 404, the user's own too: put `restrictToOwner` on the inner service, where it reads the record without those hooks.

## Upgrading to 10.3.0

- **401, not 403.** `requireAuthentication` refuses a request without a user with a 401 and `WWW-Authenticate: Bearer`, where it answered 403. So does any resolution of the user of a request whose JWT has expired, is of another IP address with `enforceIp`, or is of a user who no longer exists, and so does the token revival route (`POST /auth/token`) for a JWT it can't revive. Their 401s ask for a JWT with `WWW-Authenticate: Bearer`, as do those of the role checks and service hooks. A handler that injects the `User` gets the 401 without the header, as it may catch it and go on. A 403 now always means a signed-in user who isn't allowed. Clients that sign in again on a 403 should do so on a 401.
- **One `AngelAuth` per app.** A second `AngelAuth` in an app throws a `StateError` in `configureServer`, whatever its `User` type: the two shared the `token` cookie and the token revival route.

## Migrating from 9.x to 10.0.0

The [CHANGELOG](CHANGELOG.md) lists the breaking changes of each release. These are the ones in 10.0.0 that may need changes in an app:

- **JWT lifetime.** A JWT expires after a day by default (`AngelAuth.defaultJwtLifeSpan`). Pass `jwtLifeSpan`, in milliseconds, for another lifetime. `-1` never expires, and a warning is logged if you also give a fixed `jwtKey`.
- **Renewing JWTs.** `POST /auth/token` renews a JWT that is still valid. It renews an expired one only within `reviveGracePeriod`, which is none by default, and only if its user still exists. Clients that renewed expired JWTs must log in again, unless you give a grace period:

  ```dart
  var auth = AngelAuth<User>(
    serializer: (user) => user.id ?? '',
    deserializer: (id) => fetchAUserByIdSomehow(id),
    reviveGracePeriod: const Duration(days: 7),
  );
  ```

- **Cookie.** The `token` cookie is `SameSite=Lax` (`cookieSameSite`). It is set only when a user logs in or a JWT is renewed, not for requests with an `Authorization: Bearer` header.
- **Token in the query string.** `?token=` is ignored unless `allowTokenInQuery` is `true`. Enable it for the browser WebSocket client of `angel3_websocket`, which cannot send headers.
- **Claims.** JWTs have the standard `iat` and `exp` claims, in seconds. JWTs issued by 9.x are still read.
