# Change Log

## 10.2.1

### Fixes in 10.2.1

* **Cookies of other sites:** On an app with a `User` in its container, the `token` cookie signed a socket in without `allowedOrigins`, so that another site could open one as your user. It is ignored there too, also if a middleware is still reading its JWT, and `authenticate` is no longer a `409`. Nor does a user that a middleware registered get the roles of that cookie, which could be of another user
* **Users found by a middleware:** A `User` or a `Future<User>` that a middleware registers for the upgrade request, as by an API key, is the socket's user. A JWT of another user signed the socket in as that user. `authenticate` as another user is a `409`
* **Signing in after a logout:** A socket that a handler signed out with `AngelAuth.logout` can sign in again, as any user, and then renew its JWT
* **Expiry:** A socket is closed when the JWT it is signed in with now expires, also after a handler signs it in or logs it out, which had no effect on it
* **Reconnecting:** A client whose last sign-in is newer than its `authToken` reconnects with the JWT of that sign-in, not with `authToken`, which may be of an earlier user. Once that JWT expires, or the server refuses it, the client uses `authToken` again if it is of the same user, or else stays signed out until you set another
* **Untyped `AngelAuth`:** `authenticate` signs the socket in. The client was sent `authenticated`, but every check was a `401`
* **Stack traces:** With `sendErrors: true`, clients are sent the message of an error, and no longer its stack trace
* **Deleted users:** A `deserializer` that throws a `404`, as the `read` of a service does, makes `authenticate` a `401`, so the client does not send that JWT again
* **Messages that are not JSON:** They are a `400`, where they were a `500`
* **Several headers of a name:** An upgrade request with more than one `Authorization` header is a `400`, and, with `allowedOrigins`, one with more than one `Origin` header a `403`. They were a `500`
* **Client services:** An event that the `deserializer` of a service cannot read is an error of its stream, as `onCreated`. It was an uncaught error, which ends a command-line app: listen with `onError`
* **Relative URLs:** In a browser, `WebSockets('/ws')` connects to the host of the page. It tried a host named `ws`
* **Blocked popups:** `authenticateViaPopup` gives a `401` if the browser blocks the popup, where it never ended
* **Closing a client:** `close` closes its HTTP client too
* **Dependencies:** Requires `angel3_auth` 10.4.0

## 10.2.0

### Breaking changes in 10.2.0

* **Breaking:** Annotations such as `@RequireRole('admin')` and `@Middleware([...])` now guard WebSocket actions, on a `WebSocketController`, a service, or their methods. They were ignored. A guard must return `true` for the action to run; otherwise the socket is sent the error
* **Breaking:** Annotations run against the socket's upgrade request, not the action. Middleware that reads the body or the query, such as `validate(schema)`, refuses every action: move it to a service hook, which gets the action's data. See the README
* **Breaking:** When a socket's JWT expires, the server closes it with `jwtExpiredCloseCode` (`4001`), and the client reconnects. Sockets used to stay signed in while connected. To keep a socket open, sign in again before the JWT expires; a renewal still being handled then is waited for
* **Breaking:** Events with a filter are no longer passed to other nodes through `synchronizationChannel`, which sent them to all of their sockets, ignoring the filter. For other nodes, leave out the filter, or call `batchEvent` with an event that every socket may receive
* **Breaking:** An expired JWT, or one issued to another IP address, is refused with a `401` instead of a `403`, as over HTTP
* **Breaking:** The browser client signs in with an `authenticate` action after it connects, instead of putting the token in the URL, which servers and proxies log. Pass `tokenInUrl: true` for a server that checks the JWT during the upgrade, such as with `requireAuthentication`
* **Breaking:** A server that does not sign sockets in, as with `allowAuth: false` or without `AngelAuth`, answers that sign-in with a `403`, which fires `onError` once per token. To stop the sign-in, override `jwtOnConnect` to return `null`

### New in 10.2.0

* **Signing in on connect:** `jwtOnConnect` sets the JWT that a client sends in an `authenticate` action when it connects; the browser client sends `authToken`. A JWT the server refuses with a `401`, `403` or `409` is not sent again
* **Guards of actions:** Guards run in a scope of the socket's container that holds the `WebSocketAction`, so what they register applies to that action only. What handlers register stays for the socket's later actions
* **Client address:** `WebSocketContext.ip` is the client's address, which `AngelAuth.enforceIp` checks the JWT against
* **Closing sockets:** `closeClients` closes all sockets, waiting up to `closeTimeout` (5 seconds by default) for each client. `WebSocketContext.close` takes a code and a reason
* **Reconnect timeout:** `reconnectTimeout` (5 seconds by default) is the least time a reconnect attempt waits for its socket. Attempts used to time out after `reconnectInterval`, so with a short interval a client could fail to reconnect to a slow server
* **Dependencies:** Requires `angel3_auth` 10.3.0, `angel3_container` 10.2.0 and `angel3_framework` 10.5.0

### Fixes in 10.2.0

* **Signing in:** A socket is signed in with the JWT of its upgrade request, from the `Authorization` header or, with `allowTokenInQuery`, the query. It was never read. The `token` cookie counts only if `allowedOrigins` is set, as browsers also send it to sockets that other sites open
* **Signing in:** Actions sent right after `authenticate` wait for it. They could run first, without a user
* **Signing in:** A socket can sign in again as the same user, such as with a refreshed JWT, which updates its user and roles. Signing in as another user, or again on a socket that a handler signed in before the upgrade, is a `409`. Both were a `500`
* **Signing in:** On an app without `AngelAuth`, signing in is a `403`, not a `500`
* **Signing in:** A user that `serializer` cannot encode, such as one with a `DateTime`, is logged and sent as an empty map. The socket was signed in, but the client got a `500`
* **Reconnecting:** A client that reconnects signs in again, with `authToken` if it has changed, before it sends the actions queued meanwhile, which used to run without a user. `logout` closes the socket, so the client reconnects signed out, without waiting, also with `reconnectOnClose: false`
* **Connecting:** Calling `connect` while a connection is in progress waits for that connection, up to the call's own timeout. Each call used to open a socket, so events arrived twice
* **Connection errors:** An error on a client's socket fires `onWebSocketChannelException`, which never fired, and the client reconnects. The error was uncaught, and the client kept the dead socket
* **Results:** The socket that creates, modifies, updates or removes a record is sent the result, as over HTTP, also when the service does not broadcast it, with `doNotBroadcast`, or its filter leaves it out, or a later hook's call of the same method is sent to it. It was sent nothing
* **Controllers:** An error in a `WebSocketController`'s `onData` or `onDisconnect` is logged, and `onData`'s sent to the socket, as for `onAction`. It was uncaught, and could stop the server
* **IP addresses:** With `AngelAuth.enforceIp`, the JWT is checked against the client's address. It was checked against `127.0.0.1`, which refused every client but local ones
* **Roles:** The role checks and service hooks of `angel3_auth` find a socket's user when it is a `Map` or a subclass of `User`. They answered `401`
* **Queries:** Connecting with a query string that cannot be decoded is a `400`
* **Requests:** A socket's request is closed when the socket closes, after `onDisconnect` (for `closeTimeout` at most), or when the upgrade or `handleConnect` fails, so that its `shutdownHooks` run. A `handleConnect` that throws is logged, and its socket closed
* **Logging:** A socket that closes while it signs in is no longer logged as a failed authentication
* **Shutdown:** An app's sockets are closed, with code `1000`, when it shuts down. They were left open, and kept the process running. The shutdown waits for their requests to close, after `onDisconnect`, also of sockets still in `handleConnect`, which get no `onConnection`
* **Event filters:** A `ws:filter` on the service that `app.use` returns, one on the service inside it, and one in a call's `params` all apply: a socket is sent the event only if each allows it. The first was ignored, and so was a call's if the service had one
* **Event errors:** A filter that throws, or an event or result that cannot be encoded, is logged, and not sent. It no longer fails the service call, whose change was already made, nor sends its socket a `500`
* **README:** It shows a filter that works, and explains who is sent events by default and what `allowedOrigins` protects against

## 10.1.0

### Changes in 10.1.0

* **SDK:** Requires Dart 3.14 or later, where it required 3.13

## 10.0.1

### Fixes in 10.0.1

* **Events:** An action whose `data` is not a JSON object, which `socket.on[...]` does not give to its listeners, is logged as a warning when one listens to it, where it was dropped without a word
* **Docs:** The README tells how to handle actions without a controller, with `onConnection`, `socket.onAction` and `socket.send`, and the format of an action

## 10.0.0

### Breaking changes in 10.0.0

* **Breaking:** No longer uses `dart:mirrors`, so a server can be compiled with `dart compile exe`. `@ExposeWs` methods are found through the app's reflector, such as a `StaticReflector`; without one, register handlers with the new `exposeWs` in `configureWs`
* **Breaking:** The streams of `AngelWebSocket`, `WebSocketContext`, the clients and their services are broadcast streams: events are not kept for later listeners, so memory no longer grows without bound, and several `WebSocketController`s can share sockets
* **Breaking:** WebSockets over HTTP/2 are refused with `501 Not Implemented`

### Fixes in 10.0.0

* **Authentication:** Refuses an expired JWT, one of another IP address (with `enforceIp`), and one whose user does not exist, as over HTTP. With `allowAuth: false` it answers `403 Authentication over WebSockets is disabled.`
* **Handshake:** A disallowed origin is refused with `403` before the upgrade, and `allowedProtocols` applies to HTTP/1.1
* **Controllers:** `@ExposeWs` methods and hooks are not HTTP routes; inherited `@ExposeWs` methods are found; actions that come during `onConnect` are handled once it is done
* **`doNotBroadcast`:** Blocks only the providers it is given, and can be passed to `HookedService.before`
* **Client:** Does not reconnect after `close()`, reconnects one attempt at a time, and `connect` reports the real error, sends queued actions, and returns the socket of a connected client. Event names are kept (`todos::created`)
* **Client services:** The `dart:io` client uses the `deserializer`, services close with the client, and `service<Id, Data>` asks for a nullable `Data`
* **Server:** `batchEvent` survives clients leaving, `onClose` fires, non-map data and missing `id`/`eventName` no longer fail an action, `send` uses the `serializer`, and results of services that do not broadcast are sent back. Subclasses of `AngelWebSocket` can be configured
* **Browser:** `authenticateViaPopup` removes its window listener
* **Synchronization:** Errors of the `synchronizationChannel` are logged, where they were uncaught
* **Docs:** The README tells how to install and use the package, and how to migrate from 9.x


## 9.1.0

* Require Dart >= 3.13

## 9.0.0

* Require Dart >= 3.12

## 8.5.0

* Require Dart >= 3.8
* Updated `lints` to 6.0.0
* Updated dependencies to the latest release

## 8.4.0

* Removed deprecated `dart:html`
* Refactored the code to use `package:web`

## 8.3.0

* Require Dart >= 3.6
* Updated `lints` to 5.0.0
* Updated dependencies to the latest release

## 8.2.0

* Require Dart >= 3.3
* Updated `lints` to 4.0.0
* Updated `web_socket_channel` to 3.0.0

## 8.1.1

* Updated repository link

## 8.1.0

* Updated `lints` to 3.0.0
* Fixed linter warnings
* Updated `web_socket_channel` to versions below 2.4.1 temporarily. Starting with 2.4.1, its dependency on `dart:html` has been changed to `package:web` which requires a code refactoring to resolve.

## 8.0.0

* Require Dart >= 3.0

## 7.0.0

* Require Dart >= 2.17

## 6.0.0

* Require Dart >= 2.16

## 5.0.0

* Skipped release

## 4.1.2

* Updated `package:angel3_container`

## 4.1.1

* Fixed issue with type casting
* Changed `app` parameter of `AngelWebSocket` to non-nullable

## 4.1.0

* Updated `package:belatuk_merge_map`
* Updated linter to `package:lints`

## 4.0.1

* Updated README
* Fixed authentication unit test
* Fixed NNBD issues
* All 3 unit tests passed

## 4.0.0

* Migrated to support Dart >= 2.12 NNBD

## 3.0.0

* Migrated to work with Dart >= 2.12 Non NNBD

## 2.0.3

* Remove `WebSocketController.plugin`.
* Remove any unawaited futures.

## 2.0.2

* Update `stream_channel` to `2.0.0`.
* Use `angel_framework^@2.0.0-rc.0`.

## 2.0.1

* Add `reconnectOnClose` and `reconnectinterval` parameters in top-level `WebSockets` constructors.
* Close `WebSocketExtraneousEventHandler`.
* Add onAuthenticated to server-side.

## 2.0.0

* Update to work with `client@2.0.0`.

## 2.0.0-alpha.8

* Support for WebSockets over HTTP/2 (though in practice this doesn't often happen, if ever).

## 2.0.0-alpha.7

* Replace `WebSocketSynchronizer` with `StreamChannel<WebSocketEvent>`.

## 2.0.0-alpha.6

* Explicit import of `import 'package:http/io_client.dart' as http;`

## 2.0.0-alpha.5

* Update `http` dependency.

## 2.0.0-alpha.4

* Remove `package:json_god`.
* Make `WebSocketContext` take any `StreamChannel`.
* Strong typing updates.

## 2.0.0-alpha.3

* Directly import Angel HTTP.

## 2.0.0-alpha.2

* Updated for the next version of `angel_client`.

## 2.0.0-alpha.1

* Refactorings for updated Angel 2 versions.
* Remove `package:dart2_constant`.

## 2.0.0-alpha

* Depend on Dart 2 and Angel 2.

## 1.1.2

* Dart 2 updates.
* Added `handleClient`, which is nice for external implementations
that plug into `AngelWebSocket`.

## 1.1.1

* Deprecated `unwrap`.
* Service streams now pump out `e.data`, rather than the actual event.

## 1.1.0+1

* Added `unwrap`.
