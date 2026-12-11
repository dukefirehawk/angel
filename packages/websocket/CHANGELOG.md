# Change Log

## 10.1.1

### Fixes in 10.1.1

* **Authentication:** An expired JWT, and one of another IP address (with `enforceIp`), are refused with a 401, as `angel3_auth` 10.3.0 refuses them over HTTP, where they were a 403, so that clients sign in again
* **Authentication:** The user of a socket that signs in is registered as the `User` type of its `AngelAuth`, of `AngelAuth.userType` of `angel3_auth` 10.3.0, which this version requires, as well as of its own type, so that the role checks and service hooks of `angel3_auth` find a user of a `Map` or of a subclass of `User`, where they answered the socket 401
* **Authentication:** A client that reconnects signs its new socket in again, with the JWT the server last sent back, before the actions queued meanwhile, where the new socket was not signed in and its actions ran as of no user. A JWT the server refuses is not kept, and one that it refuses with a 401 on a reconnection, as one that has expired, is not sent again; one it fails to sign in otherwise, as with a 500, is kept. `logout` forgets the JWT and closes the socket, so the client connects again signed out
* **Authentication:** The actions that a socket sends while an `authenticate` action is handled wait for it, and for any other started meanwhile, in the order they came, so that one sent right after `authenticateViaJwt` runs as its user, where it could run first, as of no user
* **Authentication:** Once the JWT a socket signed in with expires, its actions other than `authenticate` are refused with a 401, before they reach `onAction`, `socket.on` or the handlers of a `WebSocketController`, as each request is over HTTP, until it signs in again as the same user, where it stayed signed in for as long as it was connected
* **Authentication:** The browser client signs its socket in with `authToken` by an `authenticate` action once it connects, where it put the JWT in the URL, as `?token=`, which `AngelAuth` ignores unless `allowTokenInQuery`, and which servers and proxies log. Clients can do the same by overriding `jwtOnConnect`
* **Authentication:** `AngelAuth.enforceIp` checks a JWT against the IP address of the upgrade request, now `WebSocketContext.ip`, where it checked that of the socket's request, which is closed once it is upgraded and gives `127.0.0.1`, so that every client but a local one was refused with a 401
* **Authentication:** A socket is signed in with the JWT of its upgrade request, of the `Authorization` header that the `io` and `flutter` clients send, or of the query if `allowTokenInQuery`, where it was never read, as the socket's request has no headers once it is upgraded, unless a handler before `handleRequest` read it. The `token` cookie signs it in only if `allowedOrigins` is set, as a browser sends it to a socket that another site opens too. A JWT that is refused leaves the socket signed out
* **Authentication:** `WebSocketContext` takes the IP address of its client, as `ip`, for those who construct one in an override of `handleRequest`, whose request has none once it is upgraded
* **Authentication:** Without `allowedOrigins`, a query token of the upgrade request, if `allowTokenInQuery`, signs the socket in even when the `token` cookie is sent too, which `AngelAuth.getJwt` reads first, and which is not used
* **Requests:** The request of a socket is closed once the socket closes, so that its `shutdownHooks` run, as `angel3_framework` 10.5.0 no longer closes the request of a detached response, where it closed it once the socket was upgraded. A `token` cookie that does not sign the socket in, without `allowedOrigins`, is ignored by `AngelAuth` too, with `AngelAuth.ignoreRequestJwt`, which would otherwise read it of the open request once a check or hook asks for the socket's user
* **Authentication:** A socket that closes while it signs in no longer logs a `StateError` as a failed authentication
* **Authentication:** A socket that is signed in, as of an earlier `authenticate`, or of the JWT of its upgrade request that a handler read, can sign in again as the same user, as with a refreshed JWT, and is refused with a 409 as another user, where both were a 500
* **Shutdown:** The sockets of an app are closed as it shuts down, with `1000` and the reason "The server is shutting down.", waiting at most `closeTimeout` (5 seconds by default) for each client, after which its socket is no longer handled, where they were left open, as they are detached from the HTTP server: clients were not told, and the process kept running. `closeClients` closes them, and `WebSocketContext.close` takes a close code and reason
* **Broadcasts:** The `ws:filter` in the `configuration` of the `HookedService` that `app.use` returns, as the README shows, filters its events, where only one of the inner service did, and the other was ignored, so that every socket was sent them
* **Broadcasts:** A filter that throws is logged, and its socket is not sent the event, where the error failed the call whose event it was, after its change was made, and no other socket was sent it
* **Broadcasts:** An event is encoded once, rather than for each socket, and one that cannot be encoded, as one of a `DateTime`, which `json.encode` does not encode, is logged and not sent, where the error failed the call whose event it was, after its change was made, but only while a socket was connected
* **Broadcasts:** An event with a filter is not given to `synchronizationChannel`, where the other nodes, which do not have the filter, sent it to all of their sockets, signed in or not: only the sockets of the node where the change was made are sent it
* **README:** The filter example uses `configuration`, which services have, not `properties`, and filters a `create`, not an `index`, which is not broadcast. The README says that every hooked service broadcasts its events to every socket by default, and what `allowedOrigins` does and does not stop

## 10.1.0

### Changes in 10.1.0

* **SDK:** Requires Dart 3.14 or later, where it required 3.13

## 10.0.1

### Fixes in 10.0.1

* **Events:** An action whose `data` is not a JSON object, which `socket.on[...]` does not give to its listeners, is logged as a warning when one listens to it, where it was dropped without a word
* **Docs:** The README tells how to handle actions without a controller, with `onConnection`, `socket.onAction` and `socket.send`, and the format of an action

## 10.0.0

### Breaking changes in 10.0.0

* **Breaking:** No longer uses `dart:mirrors`, so a server can be compiled with `dart compile exe`. `@ExposeWs` methods are found through the app's reflector, such as a `StaticReflector` of data from `angel3_container_generator`; without one, register handlers with the new `exposeWs` in `configureWs`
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
