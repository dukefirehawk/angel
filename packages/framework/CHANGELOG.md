# Change Log

## 10.6.0

### Breaking changes in 10.6.0

* **Breaking:** A `multipart/form-data` body with a part that has no `name` is a `400`, as RFC 7578 requires. A file without one was in `req.uploadedFiles` with a `name` of `null`, and a field without one was ignored. A client that sends such parts must name them; an empty name, `name=""`, is still accepted

### New in 10.6.0

* **Discarding a body:** `ResponseContext.discardUnsent` drops what a handler wrote but the client has not been sent yet: in the buffer, or waiting for the `responseFinalizers`. `unsentLength` tells how much that is. With `reopen`, it also cancels a `close` that waits for the finalizers, to give another answer. `angel3_auth` 10.4.0 needs them, to keep the JWT of a refused login out of the response. With `angel3_shelf`, they need its version 10.1.2

### Fixes in 10.6.0

* **Multipart bodies:** A `multipart/form-data` body with a part whose `Content-Disposition` is not `form-data`, such as `attachment`, is a `400`, as RFC 7578 requires. Such a part was accepted as an uploaded file, or as a field if it had no filename ([#232](https://github.com/dart-backend/angel/issues/232))

## 10.5.0

### Breaking changes in 10.5.0

* **Breaking:** A handler that `detach`es a response must call `req.close()` once it is done with the request; otherwise the request stays in memory and its `shutdownHooks` never run. The request used to be closed as soon as the handlers returned, while a WebSocket, for example, could still be using it. If the handler fails after detaching, the request is closed for it. `angel3_websocket` 10.2.0, and `angel3_proxy` and `angel3_shelf` 10.1.1, follow this rule
* **Breaking:** An app that is closing or closed, or that is closed while its startup hooks run, cannot be started: `startServer` and `Angel.runStartupHooks` fail with a `StateError`. Make a new app instead
* **Breaking:** A driver serves one server: calling `startServer` again while it starts, or once it has started, is a `StateError`. It used to bind a second server and lose track of the first. Make another driver for another server. A start that failed to bind, or in a startup hook, may be tried again
* **Breaking:** A mounted app starts and closes with the app it is mounted on: its startup and shutdown hooks run, and its services close, where none of that happened. Remove any code that does it itself. `Angel.close` of an app that a running app serves leaves it open: close the running app instead
* **Breaking:** An app served by several drivers closes, and runs its shutdown hooks, with the last of them, where it did with the first. Close each driver yourself, not in a shutdown hook of the app, which would never run. A driver that leaves the app open logs it
* **Breaking:** `Angel.close`, and so a driver's `close`, fails if a service fails to close. The error used to go uncaught
* **Breaking:** `Angel.children` also lists the apps mounted through `chain`, `group` or a router of your own, not only through `mount`
* **Breaking:** Routes added by a controller's `configureRoutes` run the same middleware as the routes of its methods: that of the class's `@Expose` (or `Controller.expose`), the handlers of the class's annotations, then `Controller.middleware`. They ran none of it before. Each runs once per request. If `configureRoutes` adds that middleware itself, remove it, or it runs twice
* **Breaking:** The controller's middleware also runs before middleware that `configureRoutes` adds, such as `routable.all('*', loadUser)`, which ran first on the routes of its methods. If the controller's middleware needs what that one sets, as a guard needs the user, put it first in `Controller.middleware`, or in the `middleware` of the class's `@Expose` to run before its annotations
* **Breaking:** A wildcard route added by `configureRoutes`, such as `routable.all('*', ...)`, therefore runs the controller's middleware for every request under the controller's path, including requests that other routes serve. A warning is logged. Add middleware meant for other routes to the app instead, with `app.all` or `app.fallback`
* **Breaking:** A controller method that overrides a `@noExpose` one is no longer a route, as the method it overrides is not one. Add an `@Expose` to the override to make it a route. With a `StaticReflector`, regenerate the reflection data with `angel3_container_generator` 10.1.1
* **Breaking:** A `FormatException` in a handler is a `500`, with its message hidden in production; it was a `400` that sent the message to the client. Client input that the framework reads itself is still a `400`: bodies (including those converted by a service's `readData`, `deserializeBody`, `decodeBody` or the `encoder` of `Service.map`, but not its `decoder`), queries, ids read by `Service.parseId`, and files read by `UploadedFile.readAsString`. For other input, throw `AngelHttpException.badRequest`
* **Breaking:** A handler with several `match` parameters, as `@Header('x-key', match: 'secret')`, runs only if all of them match. It ran if any one did, so a request with the wrong secret could get through. Otherwise the request goes on to the next handler, also if a value is missing, which could be a `400`
* **Breaking:** `@Middleware` on a controller, on a controller method or on a function given to `ioc` runs its handlers. It was ignored without a warning, so a guard there let every request through. Like `HandlerAnnotation`s, those of a class or mixin also guard its subclasses, and those of a method its overrides. With a `StaticReflector`, regenerate the reflection data with `angel3_container_generator` 10.1.1
* **Breaking:** `@Middleware` on a handler applies however its route is added: also through `chain`, `group`, a `Routable` or `Router` mounted on the app or on an app mounted on it, or a controller's `configureRoutes`. It applied only to routes added to the app itself, and the others were served without it. All the `@Middleware`s of a handler or service run, not only the first, also of a service already wrapped in a `HookedService`
* **Breaking:** `@Hooks` on a service or one of its methods runs once the service is given to `app.use`. It was ignored, without a warning, unless `HookedService.addHooks` was called, so an access check there let every request through. Calling `addHooks` yourself still works, and does not run the hooks twice. With a `StaticReflector`, the service must be `@injectable`
* **Breaking:** The `after` hooks of an `index` that a `before` hook canceled always get a list: an empty one if there is no result, where they got `null`. A result that is not a list is a `StateError`
* **Breaking:** `Http2ResponseContext.stream`, `rawResponse` and `detach()`, and `Http2RequestContext.stream` and `rawRequest`, return a wrapper, not the very stream they were made with. Compare streams by `id`, not by identity

### New in 10.5.0

* **Handler annotations:** An annotation that extends `HandlerAnnotation` adds a middleware, built from its arguments, to the routes of the `Controller` or controller method it is on, as `@RequireRole('admin')` of `angel3_auth` does. One on a class or a mixin guards all the routes of the class, and those of its subclasses; one on a method also guards a method that overrides it. With a `StaticReflector`, regenerate the reflection data with `angel3_container_generator` 10.1.1; with `MirrorsReflector`, annotations on mixins need `angel3_container_mirrors` 10.1.1
* **Handler annotations elsewhere:** A `HandlerAnnotation`, as `@RequireRole('admin')`, also guards a handler given to a route, a function given to `ioc`, and a service or one of its methods, where it was ignored. On a service, it also applies to its subclasses, and to overrides of the method
* **Annotations of mounted apps:** The annotations of a handler or an `ioc` function in a mounted app, or in an app of a `HostnameRouter`, also an `ioc` function inside `chain([...])` or `Controller.middleware`, are applied if the reflector of that app describes it, also if the app that serves the requests has no reflector, or one that does not
* **Annotations of mapped services:** The `@Middleware`s and `HandlerAnnotation`s of a service, and of its methods, also guard the service that `Service.map` makes of it. They were lost, and its routes served without them
* **Handlers of annotations:** `Service.annotationHandlers` gives the handlers of a service's annotations, for what calls services other than through their routes. `Controller.annotationHandlers` gives a subclass the handlers of these annotations, to run them before methods that it does not serve as routes, as the `WebSocketController` of `angel3_websocket` 10.2.0 does
* **Security requirements:** `SecurityRequirement` has `roles`, `forbiddenStatus` (`403` by default, if it checks the user) and `description`, which tools such as `angel3_openapi` can list
* **App lifecycle:** `Angel.runStartupHooks`, `Angel.runShutdownHooks` and `Angel.stop` start and stop an app, and the apps mounted on it, without a driver. `runStartupHooks` returns an `AppStart`, which `stop` can be given to end that start. `stop` takes an `onError`, and a time limit for the hooks
* **Closing services:** `Angel.serviceCloseTimeout`, 10 seconds by default, limits how long closing an app waits for each service
* **Filtering results:** `HookedServiceEvent.mapResult`, called in a `before` hook, changes or filters the result of a service method before the `after` hooks run, as `restrictToOwner` of `angel3_auth` does
* **Detached responses:** `ResponseContext.isDetached` tells whether a response is detached. A custom driver can override `Driver.endFailedDetachedResponse` to end the response of a handler that fails after detaching it
* **Dependencies:** Requires `angel3_route` 10.4.0 and `angel3_container` 10.2.0

### Fixes in 10.5.0

* **Apps of wrapped services:** A service that is wrapped in a `HookedService`, or mapped with `Service.map`, gets its `app` when the wrapper is given to `app.use`, if it has none. A hook on it that called `getService`, or read `service.app`, failed with `Angel is not initialized`, a `500`
* **Wrapped services:** The hooks of a `HookedService` that is itself given to `app.use`, or mapped with `Service.map`, see the `request` and `response` of a call. They were `null`, so a hook of `angel3_auth`, such as `restrictToOwner`, took the calls of clients for those of server code, and allowed them
* **Errors:** In production, an unexpected error is answered with `500 Internal Server Error`. Its text, which could hold a connection string or a file path, was sent to the client; it is now only logged
* **Controllers:** A controller's override of `configureRoutes`, or of another method of `Controller`, is no longer a route. With a reflector, `GET /<controller>/configure_routes` called it, and outside production each request added the controller's routes to the root of the app
* **Filtered bodies:** A middleware that changes `req.bodyAsMap` of a JSON body, as `validate` and `filterBody` of `angel3_validate` do, also changes what a service stores. The service read its own copy, so fields that the middleware removed were stored
* **Multipart bodies:** A multipart body with a malformed part header is a `400`. It was a `500` that a handler could not catch, and with `useZone: false` the request was never answered
* **Forms sent to services:** The `400` of a service that is sent a form, or another body that is not JSON, says that JSON is expected, instead of "found null". It was a `500` from a service of `dynamic` data
* **Route cache:** In production, a request with a crafted `X-HTTP-Method-Override` could make other requests get the wrong route, or a `404`, from the cache
* **Detached responses:** The framework no longer writes to a detached response, nor runs the `responseFinalizers` on it. A value the handler returns is ignored, also `true`: no later handler runs, such as a fallback that throws a `404`, nor does the `next` of `around`. A stream it returns, such as its `WebSocket`, is not listened to, and a function is not called
* **Handlers of already detached responses:** Handlers run on a response that was detached before, as the guards of a WebSocket's actions are, can continue by returning `true`, also inside `chain([...])`, `ioc` and `around`. `Angel.executeHandler` returned `false` for all of them
* **Failed detached responses:** If a handler fails after detaching, the client no longer waits for a response that never comes. Over HTTP/1 it gets a `500`, or the connection is closed if part of the response was sent; over HTTP/2 the stream is reset. A response the handler had already ended still finishes sending
* **Errors after detaching:** An uncaught error in work that a handler left running, such as a WebSocket's, is logged, and no longer closes the request
* **Closing services:** `Angel.close` waits for services to close, and closes each once. One that fails does not keep the others from closing
* **Mounted apps:** An app that is mounted on several apps, or that also has its own driver, runs its startup hooks once, and is closed once the last app serving it stops. An app mounted on an app already running is the exception: stopping it with its own driver closes it. Mount it before the other app starts, or in a startup hook
* **Parents of mounted apps:** An app mounted through `chain`, `group` or a router of your own gets its `parent`, so `findProperty` reads that app's configuration, and is closed with it
* **Stopping apps:** Closing an app twice at once, as by two of its drivers, runs its shutdown hooks once, and the second call waits for the first
* **Closing while starting:** Calling a driver's `close` during `startServer` stops the start, which then fails with a `StateError`. `close` waits for it up to `closeTimeout`. Called by a startup hook, it returns at once, and the app is stopped once the hooks are done. It used to leave a running server that could not be closed
* **Startup hooks:** A startup hook may add others, which run before the server starts to serve. It never ran, or made `startServer` fail with a `ConcurrentModificationError`
* **Failed starts:** If `startServer` fails after the startup hooks have run, it closes its server and the app, instead of keeping the port
* **HTTP/2 starts:** `AngelHttp2.startServer` can be tried again after a startup hook fails. `onHttp1` now ends when the driver is closed or drained
* **Late chains:** Adding a `chain` after the routes are optimized for production logs a warning, as adding a route or a mount does

## 10.4.0

### Changes in 10.4.0

* **SDK:** Requires Dart 3.14 or later, where it required 3.13

## 10.3.0

### New in 10.3.0

* **Middleware:** `around((req, res, next) async { ... await next(); ... })` makes a handler that runs around the handlers after it, as for timing, or a transaction to commit or roll back. `next` completes once they have, or fails with their error, and may be called once; without it, the pipeline stops (issue 174)

### Fixes in 10.3.0

* **Routing:** A request that no handler answers, as when a middleware fallback passes on an unknown path, is a `404`. It was an empty `200`. A handler answers by writing to the response, closing it, or setting its status. Custom drivers opt in with `Driver.notFoundIfUnanswered`
* **Responses:** JSON is encoded straight to UTF-8 bytes with the default serializer, so that a response of 20 small objects is sent about 24% faster, and one of 200 about 38%. The bytes sent are the same
* **HTTPS:** `AngelHttp.secure` reads its paths as file paths, as `AngelHttp.resolveFilePath` does, so that Windows paths such as `C:\certs\server.pem` work. A relative path is relative to the script's directory

## 10.2.1

### Fixes in 10.2.1

* **Responses:** `ResponseContext.contentType` no longer parses the `content-type` header on every read, which took about 12% of the CPU time of a minimal request
* **Responses:** Response headers are checked when they are set, and not again when sent, unless they were changed through a map method such as `putIfAbsent` or `update`. This saves about 10% of the CPU time of a minimal request
* **Routing:** `Angel.handlerCache` is an `LruMap` of `angel3_route`, so that removing old paths from a full cache no longer slows requests down. New and cached paths are both found faster
* **Requests:** `AngelHttp` and `AngelHttp2` strip the slashes of a request's path without a `RegExp`, which took about 4% of the CPU time of a minimal request. `RequestContext.path` is the same as before
* **Requests:** Closing a request without shutdown hooks takes less work

## 10.2.0

### New in 10.2.0

* **Security:** `SecurityRequirement` tags a request handler with what it requires, such as `SecurityScheme.bearer` or `SecurityScheme.basic`, so that tools such as `angel3_openapi` can list it. `SecurityRequirement.of` reads the requirements of a handler
* **Services:** A service that is a `DocumentedService` tells tools such as `angel3_openapi` the query parameters of its `index` (`indexQueryParameters`) and the errors of its methods (`errorResponses`). `MapService` is one
* **Services:** `Service.dataType` is the type of a service's data, its `Data`, as `Todo` of an `OrmService<int?, Todo, TodoQuery>`, which `angel3_openapi` finds the schema of a service by. That of a `HookedService` is that of the service it wraps, as the one `app.use` gives has a `dynamic` `Data`
* **Mutual TLS:** `AngelHttp`, `AngelHttp2` and the shared servers take `requestClientCertificate`, which asks clients for a certificate. `RequestContext.clientCertificate` gives it, or `null`. `AngelHttp.secure` takes `clientAuthoritiesPath`, a .pem of the CAs that may sign one; a certificate they did not sign fails the handshake
* **Mutual TLS:** The same drivers and functions take `requireClientCertificate`, with which a client that presents no certificate fails the handshake, so that every request has one. For `AngelHttp`, which `HttpServer.bindSecure` cannot do it for, the server is of a `SecureServerSocket` instead

### Fixes in 10.2.0

* **Docs:** The README has a Production mode section: what `ANGEL_ENV=production` changes, and why an app should set it when deployed
* **Docs:** `MapService.autoIdAndDateFields` says that the dates are stored as ISO 8601 strings, not `DateTime`s
* **Docs:** The README lists `angel3_orm_sqlite`, `angel3_prometheus` and `angel3_openapi`, and describes the mutual TLS and OAuth 2.1 support of other packages

## 10.1.0

### New in 10.1.0

* **Request bodies:** `RequestContext.bodyFieldsAll` gives every value of each field of a form body, in order, where `bodyAsMap` keeps only the last. It is empty for JSON and other bodies

### Fixes in 10.1.0

* **Docs:** The README's Kelicap sample compiles, the package table lists `angel3_oidc_server`, and the migration guide lists the `bool` id change again

## 10.0.1

### Fixes in 10.0.1

* **Docs:** Update supported templates on the README

## 10.0.0

### Breaking changes in 10.0.0

* **Breaking:** `AngelHttp.addResponseHeader` throws an `ArgumentError` for a header that cannot be sent, before it adds any, and `removeResponseHeader` throws one for an invalid name
* **Breaking:** `AngelHttp.removeResponseHeader` removes more of the default headers: each value of a list, every value equal to a given one, and, if none matches exactly, those that match ignoring case. It took a list as one value, which matched nothing, and removed only the first exact match
* **Breaking:** `MirrorsReflector` moved to the new `angel3_container_mirrors` package
* **Breaking:** `chain` stops at the first handler that does not return `true`, like a route's handlers
* **Breaking:** Buffered responses use `Content-Length` instead of chunked encoding, unless `res.chunked` is `true`
* **Breaking:** `Service.parseId<bool>` rejects ids other than `true` and `false` with a 400
* **Breaking:** HTTP/2 sessions and their cookie are created only when `req.session` is first read

### New in 10.0.0

* `AngelHttp2.addResponseHeader` and `AngelHttp2.removeResponseHeader` set default headers of the responses, as those of `AngelHttp` do, for HTTP/2 and for the HTTP/1 requests of `allowHttp1`. They may be called before `startServer`. A response's own headers replace the defaults. A header that cannot be sent throws an `ArgumentError`
* `AngelHttp.removeResponseHeader` removes a header whatever its values when given `null`, and the `HttpHeadersValues` extension (`addValues` and `removeValues`) applies the same rules to any `HttpHeaders`
* Works without `dart:mirrors`: `@Expose`, `@Middleware` and `@Hooks` work with a `StaticReflector` from `angel3_container_generator`
* Graceful shutdown: `Driver.close` lets requests in progress finish, within the new `closeTimeout`, before the shutdown hooks run; `Driver.drain` does so without the hooks
* `ResponseContext.headersSent` and `abort`: a handler that fails after the headers are sent aborts the response
* `injectionFor`, `injectionFromParameters` and `InjectableParameter`, to build injections without a reflector
* `Controller.routesMethod`, `Driver.handleRawRequestSafely`, `Driver.supportsChunkedEncoding`, `Http2RequestContext.hasSession` and `UploadedFile(contentType:)`

### Fixes in 10.0.0

* **Default headers of `AngelHttp`:** `removeResponseHeader` matches a `DateTime` in the HTTP-date form `dart:io` stores it in, and `addResponseHeader` and `removeResponseHeader` skip a `null` in a list, where it threw
* **Injection:** Named parameters keep their defaults, and `@Header`, `@Query`, `@CookieValue` and `@Session` work for any type
* **Controllers:** Controllers with getters, setters, static or private members can be mounted
* **Routing:** `app.group` middleware runs, and typed parameters such as `int:id` do not match text
* **Hostnames:** `|` alternatives and trailing dots work
* **Malformed requests:** Bad headers and bodies are a 400 instead of a 500, a crash or a hang
* **Bodies:** Concurrent `parseBody` calls share one parse. After a failed parse, `bodyAsMap` and the other body getters are empty, where they threw a `StateError` that made an error handler reading them answer a 500 instead of a 400
* **Content negotiation:** `accepts` and `Accept-Encoding` honour `q=0` and wildcards
* **Responses:** `res.done` completes on close, and errors escaping a connection are logged instead of uncaught
* **Compression:** `Vary: Accept-Encoding` is sent, and encoded, 204, 206 and 304 responses are not compressed
* **Helpers:** Fixes to `res.jsonp`, `res.redirectTo`, `writeCharCode` and the error page's charset
* **Services:** `app.use` services parse their ids, and an invalid id is a 400
* **HookedService:** After-modify listeners fire, and canceled calls return their result
* **MapService:** Returns copies of records, keeps ids and created-at on update, and handles concurrent writes
* **HTTP/2:** Status and headers are sent for every response, request bodies use flow control, and malformed requests are a 400. A failure after the headers are sent resets the stream
* **Server:** Shutdown hooks run once on close, before services close, and subclasses of `Angel` can be constructed
* **Tests:** The tests and examples no longer use `MirrorsReflector`
* **Docs:** The README lists the available packages, tells how to install and use the package, and how to migrate from 9.x

## 9.2.0

### Behaviour changes in 9.2.0

* `responseFinalizers` also run on unbuffered responses, before the headers are sent; finalizers that read `res.buffer` should check `res.isBuffered`
* `HEAD` requests are answered by the matching `GET` route, without a body, instead of a 404 or a fallback route
* Controller methods named `put…` and `head…` map to `PUT` and `HEAD`, and the verb must be a whole word (`posts()` is `GET /posts`)

### New in 9.2.0

* Services, hooked services and `@Middleware` work without reflection, so apps can be built with `dart compile exe`
* `Controller(expose: ...)` and `ioc(..., injection: ...)`, to mount controllers and inject without reflection
* Limits: request bodies up to 10 MB (larger ones are a 413), HTTP/2 sessions expire after 20 minutes idle, and the route cache holds 1024 entries
* `ResponseContext.attachmentDisposition()` and `Driver.closeServer()`

### Fixes in 9.2.0

* **Security:** The error page and `res.redirect()` escape their content, and `res.redirect()` refuses `javascript:`, `vbscript:` and `data:` URLs (XSS). The HTTP/2 session cookie is `Secure` and `HttpOnly`, and `res.download()` no longer reveals the file's path
* **Stability:** Malformed HTTP/2 headers, request-context errors and failed response closes are logged instead of crashing the server
* **HTTP/2:** Header values are kept as sent, `req.hostname` comes from `:authority`, sessions are reused across requests, and pushes are not compressed
* **Compression:** Streamed files and multi-write responses compress correctly, and `q=0` encodings are skipped
* **Responses:** Finalizers run once, invalid headers fail with a 500, `res.addStream()` writes into a buffered response, and `res.download()`/`res.streamFile()` return 404 for missing files
* **Requests:** `req.accepts()` parses `Accept` properly, an empty JSON array body works, and a missing `@CookieValue` uses its default or is a 400
* **Routing:** No match is a 404 instead of a 500, and `HostnameRouter` passes route parameters and builds each app once
* **Services:** `DELETE /` means "remove all" (subject to `allowRemoveAll`), `afterAllStream()` emits after-events, and `MapService` issues are fixed
* **Server:** `startServer` rethrows the original error and closes the server if a startup hook fails. `handleRequest` completes after an error response
* **Logging:** Records are printed once, a custom logger keeps the app's listeners, and the "no reflector" message is `info`

## 9.1.1

* Updated README with new links to templates

## 9.1.0

* Require Dart >= 3.13

## 9.0.0

* Require Dart >= 3.12

## 8.6.0

* Require Dart >= 3.8
* Updated `lints` to 6.0.0
* Updated dependencies to the latest release

## 8.5.0

* Require Dart >= 3.6
* Updated `lints` to 5.0.0
* Updated `mime` to 2.0.0
* Fixed res.json() will cause 'Bad state: Cannot modify a closed response.' error.

## 8.4.0

* Require Dart >= 3.3
* Updated `lints` to 4.0.0

## 8.3.2

* Updated README

## 8.3.1

* Updated repository link

## 8.3.0

* Updated `lints` to 3.0.0
* Fixed linter warnings

## 8.2.0

* Add `addResponseHeader` to `AngelHttp` to add headers to HTTP default response
* Add `removeResponseHeader` to `AngelHttp` to remove headers from HTTP default response

## 8.1.1

* Updated broken image on README

## 8.1.0

* Updated `uuid` to 4.0.0

## 8.0.0

* Require Dart >= 3.0
* Updated `http` to 1.0.0

## 7.0.4

* Updated `Expose` fields to non-nullable
* Updated `Controller` to use non-nullable field

## 7.0.3

* Fixed issue #83. Allow Http request to return null headers instead of throwing an exception.

## 7.0.2

* Added performance benchmark to README

## 7.0.1

* Fixed `BytesBuilder` warnings

## 7.0.0

* Require Dart >= 2.17

## 6.0.0

* Require Dart >= 2.16
* Updated `container` to non nullable
* Updated `angel` to non nullable
* Updated `logger` to non nullable
* Refactored error handler

## 5.0.0

* Skipped release

## 4.2.4

* Fixed issue 48. Log not working in development

## 4.2.3

* Fixed `res.json()` throwing bad state exception

## 4.2.2

* Added `Date` to response header
* Updated `Server: Angel3` response header

## 4.2.1

* Updated `package:angel3_container`

## 4.2.0

* Updated to `package:belatuk_combinator`
* Updated to `package:belatuk_merge_map`
* Updated linter to `package:lints`

## 4.1.3

* Updated README

## 4.1.2

* Updated README
* Fixed NNBD issues
  
## 4.1.1

* Updated link to `Angel3` home page
* Fixed pedantic warnings

## 4.1.0

* Replaced `http_server` with `belatuk_http_server`

## 4.0.4

* Fixed response returning incorrect status code

## 4.0.3

* Fixed "Primitive after parsed param injection" test case
* Fixed "Cannot remove all unless explicitly set" test case
* Fixed "null" test case

## 4.0.2

* Updated README

## 4.0.1

* Updated README

## 4.0.0

* Migrated to support Dart >= 2.12 NNBD

## 3.0.0

* Migrated to work with Dart >= 2.12 Non NNBD

## 2.1.1

* `AngelHttp.uri` now returns an empty `Uri` if the server is not listening.

## 2.1.0

* This release was originally planned to be `2.0.5`, but it adds several features, and has
therefore been bumped to `2.1.0`.
* Fix a new (did not appear before 2.6/2.7) type error causing compilation to fail.
<https://github.com/angel-dart/framework/issues/249>

## 2.0.5-beta

* Make `@Expose()` in `Controller` optional. <https://github.com/angel-dart/angel/issues/107>
* Add `allowHttp1` to `AngelHttp2` constructors. <https://github.com/angel-dart/angel/issues/108>
* Add `deserializeBody` and `decodeBody` to `RequestContext`. <https://github.com/angel-dart/angel/issues/109>
* Add `HostnameRouter`, which allows for routing based on hostname. <https://github.com/angel-dart/angel/issues/110>
* Default to using `ThrowingReflector`, instead of `EmptyReflector`. This will give a more descriptive
error when trying to use controllers, etc. without reflection enabled.
* `mountController` returns the mounted controller.

## 2.0.4+1

* Run `Controller.configureRoutes` before mounting `@Expose` routes.
* Make `Controller.configureServer` always return a `Future`.

## 2.0.4

* Prepare for Dart SDK change to `Stream<List<int>>` that are now
  `Stream<Uint8List>`.
* Accept any content type if accept header is missing. See
[this PR](https://github.com/angel-dart/framework/pull/239).

## 2.0.3

* Patch up a bug caused by an upstream change to Dart's stream semantics.
See more: <https://github.com/angel-dart/angel/issues/106#issuecomment-499564485>

## 2.0.2+1

* Fix a bug in the implementation of `Controller.applyRoutes`.

## 2.0.2

* Make `ResponseContext` *explicitly* implement `StreamConsumer` (though technically it already did???)
* Split `Controller.configureServer` to create `Controller.applyRoutes`.

## 2.0.1

* Tracked down a bug in `Driver.runPipeline` that allowed fallback
handlers to run, even after the response was closed.
* Add `RequestContext.shutdownHooks`.
* Call `RequestContext.close` in `Driver.sendResponse`.
* AngelConfigurer is now `FutureOr<void>`, instead of just `FutureOr`.
* Use a `Container.has<Stopwatch>` check in `Driver.sendResponse`.
* Remove unnecessary `new` and `const`.

## 2.0.0

* Angel 2! :angel: :rocket:

## 2.0.0-rc.10

* Fix an error that prevented `AngelHttp2.custom` from working properly.
* Add `startSharedHttp2`.

## 2.0.0-rc.9

* Fix some bugs in the `HookedService` implementation that skipped
the outputs of `before` events.

## 2.0.0-rc.8

* Fix `MapService` flaw where clients could remove all records, even if `allowRemoveAll` were `false`.

## 2.0.0-rc.7

* `AnonymousService` can override `readData`.
* `Service.map` now overrides `readData`.
* `HookedService.readData` forwards to `inner`.

## 2.0.0-rc.6

* Make `redirect` and `download` methods asynchronous.

## 2.0.0-rc.5

* Make `serializer` `FutureOr<String> Function(Object)`.
* Make `ResponseContext.serialize` return `Future<bool>`.

## 2.0.0-rc.4

* Support resolution of asynchronous injections in controllers and `ioc`.
* Inject `RequestContext` and `ResponseContext` into requests.

## 2.0.0-rc.3

* `MapService.modify` was not actually modifying items.

## 2.0.0-rc.2

* Fixes Pub analyzer lints (see `angel_route@3.0.6`)

## 2.0.0-rc.1

* Fix logic error that allowed content to be written to streaming responses after `close` was closed.

## 2.0.0-rc.0

* Log a warning when no `reflector` is provided.
* Add `AngelEnvironment` class.
  * Add `Angel.environment`.
  * Deprecated `app.isProduction` in favor of `app.environment.isProduction`.
* Allow setting of `bodyAsObject`, `bodyAsMap`, or `bodyAsList` **exactly once**.
* Resolve named singletons in `resolveInjection`.
* Fix a bug where `Service.parseId<double>` would attempt to parse an `int`.
* Replace as Data cast in Service.dart with a method that throws a 400 on error.

## 2.0.0-alpha.24

* Add `AngelEnv` class to `core`.
* Deprecate `Angel.isProduction`, in favor of `AngelEnv`.

## 2.0.0-alpha.23

* `ResponseContext.render` sets `charset` to `utf8` in `contentType`.

## 2.0.0-alpha.22

* Update pipeline handling mechanism, and inject a `MiddlewarePipelineIterator`.
  * This allows routes to know where in the resolution process they exist, at runtime.

## 2.0.0-alpha.21

* Update for `angel_route@3.0.4` compatibility.
* Add `readAsBytes` and `readAsString` to `UploadedFile`.
* URI-decode path components in HTTP2.

## 2.0.0-alpha.20

* Inject the `MiddlewarePipeline` into requests.

## 2.0.0-alpha.19

* `parseBody` checks for null content type, and throws a `400` if none was given.
* Add `ResponseContext.contentLength`.
* Update `streamFile` to set content length, and also to work on `HEAD` requests.

## 2.0.0-alpha.18

* Upgrade `http2` dependency.
* Upgrade `uuid` dependency.
* Fixed a bug that prevented body parsing from ever completing with `http2`.
* Add `Providers.hashCode`.

## 2.0.0-alpha.17

* Revert the migration to `lumberjack` for now. In the future, when it's more
stable, there'll be a conversion, perhaps.

## 2.0.0-alpha.16

* Use `package:lumberjack` for logging.

## 2.0.0-alpha.15

* Remove dependency on `body_parser`.
* `RequestContext` now exposes a `Stream<List<int>> get body` getter.
  * Calling `RequestContext.parseBody()` parses its contents.
  * Added `bodyAsMap`, `bodyAsList`, `bodyAsObject`, and `uploadedFiles` to `RequestContext`.
  * Removed `Angel.keepRawRequestBuffers` and anything that had to do with buffering request bodies.

## 2.0.0-alpha.14

* Patch `HttpResponseContext._openStream` to send content-length.

## 2.0.0-alpha.13

* Fixed a logic error in `HttpResponseContext` that prevented status codes from being sent.

## 2.0.0-alpha.12

* Remove `ResponseContext.sendFile`.
* Add `Angel.mimeTypeResolver`.
* Fix a bug where an unknown MIME type on `streamFile` would return a 500.

## 2.0.0-alpha.11

* Add `readMany` to `Service`.
* Allow `ResponseContext.redirect` to take a `Uri`.
* Add `Angel.mountController`.
* Add `Angel.findServiceOf`.
* Roll in HTTP/2. See `pkg:angel_framework/http2.dart`.

## 2.0.0-alpha.10

* All calls to `Service.parseId` are now affixed with the `<Id>` argument.
* Added `uri` getter to `AngelHttp`.
* The default for `parseQuery` now wraps query parameters in `Map<String, dynamic>.from`.
  This resolves a bug in `package:angel_validate`.

## 2.0.0-alpha.9

* Add `Service.map`.

## 2.0.0-alpha.8

* No longer export HTTP-specific code from `angel_framework.dart`.
  An import of `import 'package:angel_framework/http.dart';` will be necessary in most cases now.

## 2.0.0-alpha.7

* Force a tigher contract on services. They now must return `Data` on all
  methods except for `index`, which returns a `List<Data>`.

## 2.0.0-alpha.6

* Allow passing a custom `Container` to `handleContained` and co.

## 2.0.0-alpha.5

* `MapService` methods now explicitly return `Map<String, dynamic>`.

## 2.0.0-alpha.4

* Renamed `waterfall` to `chain`.
* Renamed `Routable.service` to `Routable.findService`.
  * Also `Routable.findHookedService`.

## 2.0.0-alpha.3

* Added `<Id, Data>` type parameters to `Service`.
* `HookedService` now follows suit, and takes a third parameter, pointing to the inner service.
* `Routable.use` now uses the generic parameters added to `Service`.
* Added generic usage to `HookedServiceListener`, etc.
* All service methods take `Map<String, dynamic>` as `params` now.

## 2.0.0-alpha.2

* Added `ResponseContext.detach`.

## 2.0.0-alpha.1

* Removed `Angel.injectEncoders`.
* Added `Providers.toJson`.
* Moved `Providers.graphql` to `Providers.graphQL`.
* `Angel.optimizeForProduction` no longer calls `preInject`,
  as it does not need to.
* Rename `ResponseContext.enableBuffer` to `ResponseContext.useBuffer`.

## 2.0.0-alpha

* Removed `random_string` dependency.
* Moved reflection to `package:angel_container`.
* Upgraded `package:file` to `5.0.0`.
* `ResponseContext.sendFile` now uses `package:file`.
* Abandon `ContentType` in favor of `MediaType`.
* Changed view engine to use `Map<String, dynamic>`.
* Remove dependency on `package:json_god` by default.
* Remove dependency on `package:dart2_constant`.
* Moved `lib/hooks.dart` into `package:angel_hooks`.
* Moved `TypedService` into `package:angel_typed_service`.
* Completely removed the `AngelBase` class.
* Removed all `@deprecated` symbols.
* `Service.toId` was renamed to `Service.parseId`; it also now uses its
  single type argument to determine how to parse a value. \* In addition, this method was also made `static`.
* `RequestContext` and `ResponseContext` are now generic, and take a
  single type argument pointing to the underlying request/response type,
  respectively.
* `RequestContext.io` and `ResponseContext.io` are now permanently
  gone.
* `HttpRequestContextImpl` and `HttpResponseContextImpl` were renamed to
  `HttpRequestContext` and `HttpResponseContext`.
* Lazy-parsing request bodies is now the default; `Angel.lazyParseBodies` was replaced
  with `Angel.eagerParseRequestBodies`.
* `Angel.storeOriginalBuffer` -> `Angel.storeRawRequestBuffers`.
* The methods `lazyBody`, `lazyFiles`, and `lazyOriginalBuffer` on `ResponseContext` were all
  replaced with `parseBody`, `parseUploadedFiles`, and `parseRawRequestBuffer`, respectively.
* Removed the synchronous equivalents of the above methods (`body`, `files`, and `originalBuffer`),
  as well as `query`.
* Removed `Angel.injections` and `RequestContext.injections`.
* Removed `Angel.inject` and `RequestContext.inject`.
* Removed a dependency on `package:pool`, which also meant removing `AngelHttp.throttle`.
* Remove the `RequestMiddleware` typedef; from now on, one should use `ResponseContext.end`
  exclusively to close responses.
* `waterfall` will now only accept `RequestHandler`.
* `Routable`, and all of its subclasses, now extend `Router<RequestHandler>`, and therefore only
  take routes in the form of `FutureOr myFunc(RequestContext, ResponseContext res)`.
* `@Middleware` now takes an `Iterable` of `RequestHandler`s.
* `@Expose.path` now *must* be a `String`, not just any `Pattern`.
* `@Expose.middleware` now takes `Iterable<RequestHandler>`, instead of just `List`.
* `createDynamicHandler` was renamed to `ioc`, and is now used to run IoC-aware handlers in a
  type-safe manner.
* `RequestContext.params` is now a `Map<String, dynamic>`, rather than just a `Map`.
* Removed `RequestContext.grab`.
* Removed `RequestContext.properties`.
* Removed the defunct `debug` property where it still existed.
* `Routable.use` now only accepts a `Service`.
* Removed `Angel.createZoneForRequest`.
* Removed `Angel.defaultZoneCreator`.
* Added all flags to the `Angel` constructor, ex. `Angel.eagerParseBodies`.
* Fix a bug where synchronous errors in `handleRequest` would not be caught.
* `AngelHttp.useZone` now defaults to `false`.
* `ResponseContext` now starts in streaming mode by default; the response buffer is opt-in,
  as in many cases it is unnecessary and slows down response time.
* `ResponseContext.streaming` was replaced by `ResponseContext.isBuffered`.
* Made `LockableBytesBuilder` public.
* Removed the now-obsolete `ResponseContext.willCloseItself`.
* Removed `ResponseContext.dispose`.
* Removed the now-obsolete `ResponseContext.end`.
* Removed the now-obsolete `ResponseContext.releaseCorrespondingRequest`.
* `preInject` now takes a `Reflector` as its second argument.
* `Angel.reflector` defaults to `const EmptyReflector()`, disabling
  reflection out-of-the-box.
