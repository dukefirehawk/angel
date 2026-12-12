# Change Log

## 10.5.0

### Breaking changes in 10.5.0

* **Breaking:** The request of a response that a handler `detach`es is not closed once the handlers have run, where it was, while the handler, as a WebSocket's, could still use it: its headers, cookies and session were gone, its IP address was `127.0.0.1`, its `params` were cleared, and its `shutdownHooks` had run. A handler that detaches a response must now call `req.close()` once done with it, or the request is never closed: its `shutdownHooks` never run, and it stays in memory. If the handler fails after it detaches, as a WebSocket's whose upgrade fails, the request is closed then, as the handler will not. `angel3_websocket`, `angel3_proxy` and `angel3_shelf` 10.1.1 do. `ResponseContext.isDetached` tells whether a response is detached
* **Breaking:** An app that is being closed, or was closed, by `Angel.close`, `Angel.stop` or a driver's `close`, cannot be started again: its start, as a driver's `startServer` or `Angel.runStartupHooks`, fails with a `StateError`, as does that of an app it is mounted on. A start while a stop ran the shutdown hooks ran the startup hooks again, and the stop then closed the app's services and cleared its hooks under the driver that had just started it. A closed app was already defunct: make a new app to serve it again
* **Breaking:** The `after` hooks of an `index` that a `before` hook canceled get the result as a list: an empty one where the hook gave no result, where they got `null`, and a list of the service's `Data` type where they got the hook's own. A result that is not a list fails with a `StateError` before they run, where an `after` hook could replace it first. `HookedServiceEvent.cancel` documents it
* **Breaking:** The startup and shutdown hooks of a mounted app run with the driver of the app it is mounted on, where they never ran. Code that ran them itself, as a workaround, now runs them twice: remove it
* **Breaking:** `Angel.close`, and so a driver's `close`, fails with the error of a service that fails to close, where it completed and the error went uncaught
* **Breaking:** `Angel.children` lists the apps mounted through `chain` and `group` too, and those mounted on a router of the user's own, where it had only those of `mount`

### New in 10.5.0

* **Handler annotations:** An annotation that extends `HandlerAnnotation` adds its `handler`, a middleware built from the annotation's arguments, to the routes of the `Controller` or controller method it is on, as `angel3_auth`'s `@RequireRole('admin')` does: `@Expose(middleware:)` takes only constant handlers, so top-level functions. Before a method's handler run the middleware of the class's `@Expose`, the handlers of the class's annotations, the controller's `middleware`, the middleware of the method's `@Expose`, then the handlers of the method's annotations. Those of the class also run first on the routes the controller adds in `configureRoutes`, so that `@RequireRole` on a class guards all of its routes, and those of its superclasses apply to it, before its own, each once. They are read through the reflector: a method's annotation for its route, and a class's once per controller, whose `handler` is then shared by every route it guards, as `@Expose`'s middleware is
* **Security requirements:** `SecurityRequirement` has `roles`, alternatives of roles that a request's user must have, a `forbiddenStatus` for a user without them, and a `description` of a check that roles cannot describe, so that documents of an API, such as those of `angel3_openapi`, list them. An empty list of `roles` requires none, as the default does
* **App lifecycle:** `Angel.runStartupHooks` and `Angel.runShutdownHooks` run the hooks of an app and of the apps mounted on it, for a server that starts and closes an app without a driver; `runShutdownHooks` takes an `onError`, to which each failed hook is given instead of failing. `Angel.stop` stops an app as a driver does once it has drained: it runs the shutdown hooks of the apps whose last start it ends, then closes them, and takes an `onError`, and a `hooksTimeout` after which `onHooksTimeout` is called and the apps are closed anyway; a hook that fails after it is given to `onError`, or without it logged, and not rethrown. `Angel.serviceCloseTimeout`, 10 seconds by default, or `null` for as long as it takes, is how long `close` and `stop` wait for each service to close
* **Children of apps:** `Angel.children` lists the apps mounted on an app however they are, with `mount`, or through the routers of `chain` or `group`, at any depth of the routers between. It uses `Router.createChain` and `Router.createGroup` of `angel3_route` 10.4.0, which this version requires
* **Drivers:** `Driver.endFailedDetachedResponse` ends the raw response of a handler that `detach`ed it, then failed, so that a driver can answer or abort it; it does nothing by default, and `AngelHttp` and `AngelHttp2` override it (see the fix of detached responses)
* **Result maps of hooks:** `HookedServiceEvent.mapResult`, of a `before` event, maps the result of the method once the service gives it, or a hook that canceled the call, and before the `after` hooks run, so that a hook can filter what a method returns, as `angel3_auth`'s `restrictToOwner` does, without ending the call as `cancel` does. Maps run last-registered first. `index` accepts a mapped or canceled list of any element type, whose items must be `Data`. Only a map of `index` filters, by leaving records out; one of another method hides its record by throwing, as `AngelHttpException.notFound()`, and a result of another type, as `null`, is a `StateError`. A map runs once the method has: of `create`, `modify`, `update` and `remove`, the record is written by then. A map of an `index` that a hook canceled gets a list, an empty one if the hook gave no result

### Fixes in 10.5.0

* **Errors:** In production, an unexpected error of a request, one that is not an `AngelHttpException`, is answered with a `500` of the message `500 Internal Server Error`, where its text, as `toString` gives it, was sent to the client, and could tell what it should not know, such as a connection string or a file path. It is logged, as the exception's `error`, and development still sends its text. An `AngelHttpException` keeps its message
* **Routes:** In production, the routes of a request are cached under a key that names its method and path apart, where they were joined, so that one of `GE` and `/Tusers`, which `X-HTTP-Method-Override` can ask for, had the key of `GET /users`: a request could cache a fallback, as a `404`, for a route, which then answered every request with it for as long as it stayed cached, or be answered by the routes of another
* **Detached responses:** A buffered response that a handler `detach`es is not sent once the handlers have run, or once the handler fails: the `responseFinalizers` do not run on it, and its headers, status and buffer are not written to the raw response, where they were, under what the handler, as a WebSocket's or a proxy's, wrote itself, or once the WebSocket upgrade had taken the socket, failing with a `StateError`. If the handler fails, as it will not finish the response, the driver ends it, where the client was left waiting for one until it timed out: `AngelHttp` answers one with nothing sent with a `500`, and aborts one partly sent, and leaves one the handler closed, or whose socket it took, as is; `AngelHttp2` resets the stream, in `Driver.endFailedDetachedResponse`. `ResponseContext.detach` documents it
* **Closing services:** `Angel.close` waits for every service's `close`, and `HookedService.close` for its inner service's, where they were called and not awaited, so that a driver's `close` completed, and the process could exit, while a service, as a database pool, was still closing, and an error of one went uncaught. They close together; if one fails, the others still close, the error is logged, and `close` fails with it once they have. In a call of `close`, an app and a service instance close once, though mounted or used at several paths, or by several apps, even mounted on each other, and a failure to close is logged once. If a shutdown hook fails, `Driver.close` fails with its error, and an error of closing the app then is logged. A service still closing after `Angel.serviceCloseTimeout` is logged with a warning and left closing, and a failure of it later is still logged, so that a service that never closes does not keep `close`, and the driver's, from completing; each app waits for its own limit, but a service, as a pool that several apps use, each through a `HookedService` of its own, is warned about once
* **Mounted apps:** The startup hooks of an app that is `mount`ed, and of the apps mounted on it, run when the driver starts, and their shutdown hooks when it closes, each with its own app, where only the top-level app's ran; an app mounted at several paths, or on several apps, runs them once. An app served several ways, as mounted on two apps that each serve, or mounted and served by a driver of its own, counts its starts: its startup hooks run on the first, which a later one waits for, and its shutdown hooks run, and `close` closes it and the apps mounted on it, once the last ends, where closing one of the apps it was mounted on closed it under the others. An app that a startup hook mounts, before or after it awaits, is started once the hooks are done, where one mounted after an await was not, though it was stopped and closed. An app never started closes as before. A start whose hook fails is undone, so that another, as a retry of `startServer`, runs the hooks again
* **Stopping apps:** Two drivers of an app closed at once, as on a signal, run its shutdown hooks once, where both skipped them: which apps a stop ends the last start of is settled as it is called, by `Angel.stop`, which `Driver.close` uses
* **Parents of mounted apps:** An app mounted through the routers of `chain` or `group`, or through a router of the user's own, is the child of the app, its `parent`, whose configuration `findProperty` reads, where only `mount` set it: through a router of the user's own, from the moment that router is mounted on the app, or for an app mounted on it after, once the app's children are found, as when it starts. `Angel.close` closes the apps mounted through `chain` and `group`, and so their services, where they were never closed
* **Late chains:** A `chain` added once the routes are optimized for production is warned about, as a route or a mount is

## 10.4.0

### Changes in 10.4.0

* **SDK:** Requires Dart 3.14 or later, where it required 3.13

## 10.3.0

### New in 10.3.0

* **Middleware:** `around((req, res, next) async { ... await next(); ... })` makes a handler that runs around the handlers after it of a route's pipeline, of its route and the routes after it, as of `app.fallback`, `app.chain`, a group or a route's `middleware`: `next` runs them, and completes when they have, or fails with the error one of them throws, so that code after it runs after them, as for timing, a transaction committed or rolled back, or a value of the request's container for the handlers after it. A handler that does not call `next` stops the pipeline; `next` may be called once. In `chain`, `next` runs the rest of the chain. A pipeline of no `around` handler runs as before, with as many microtasks (issue 174)

### Fixes in 10.3.0

* **Routing:** A request whose handlers all continue (return `true`, or call the `next` of an `around` handler) without answering it, as one past a fallback of middleware to a path of no route, is answered with a `404`, as a request of no route is. It was answered with an empty `200`, so that an app with a fallback of middleware, as for metrics or timing, answered every unknown path. A handler answers a request if it writes to it, closes it, or sets its status. Of `AngelHttp` and `AngelHttp2`; another driver opts in with `Driver.notFoundIfUnanswered`, which is `false` by default, as `angel3_shelf` passes such a request on to its shelf handler
* **Responses:** `ResponseContext.serialize` (and so `res.json` and a handler that returns a value) encodes JSON straight to UTF-8 bytes with `JsonUtf8Encoder` while the serializer is the default `json.encode`, instead of building a `String` and encoding it again. A response of 20 small objects is sent about 24% faster, and one of 200 about 38%. The bytes sent, and the moment they are written, are the same as before; an app or response whose `serializer` is set otherwise uses it as before
* **HTTPS:** `AngelHttp.secure` reads its paths as paths of files, as `AngelHttp.resolveFilePath` does: an absolute one as it is, a `file:` URI as its path, and a relative one of the directory of the script, or of the current directory if the script is not a file. They were resolved as URIs of the script, so that an absolute Windows path, as `C:\certs\server.pem`, failed with "Cannot extract a file path from a c URI", and a relative one of `\` was not of directories

## 10.2.1

### Fixes in 10.2.1

* **Responses:** `ResponseContext.contentType` no longer parses the `content-type` header again on every read. A parsed header is reused, for this response and later ones, which removes a regex parse from every response sent (about 12% of the CPU time of a minimal request). It still follows the header however that is set, changed or removed
* **Responses:** Response headers are no longer all checked again before they are sent. A header set with `[]=` is checked when it is set, as before, so they are checked again only if a map method that bypasses `[]=` (`putIfAbsent`, `update`, `updateAll`, `addEntries` or `cast`) was used, and an invalid one still fails the response with a `500`. `ResponseContext.isValidHeaderName` checks a name without a `RegExp`, and a response's default headers are not checked, which together take about 10% of the CPU time of a minimal request off
* **Routing:** `Angel.handlerCache` is an `angel3_route` `LruMap`, and `maxHandlerCacheSize` sets its `maxSize`, so evicting a path from it takes constant time; it took time that grew with the paths evicted before. A request that misses it is resolved without the router's own cache, which is behind it with the same keys and could only miss too. A new path costs about 3.5 µs less to resolve, and a cached one is found faster
* **Requests:** `AngelHttp` and `AngelHttp2` strip the slashes of a request's path without a `RegExp`, which took about 4% of the CPU time of a minimal request. `RequestContext.path` is the same as before
* **Requests:** `RequestContext.close` no longer runs `Future.forEach` for a request without shutdown hooks, and `HttpResponseContext.close` is no longer `async`. Both return a `Future` that is complete already, so a request schedules one microtask fewer; an error still fails the `Future` returned, as before

## 10.2.0

### New in 10.2.0

* **Security:** `SecurityRequirement` tags a request handler with what it requires of a request: one of its `SecurityScheme`s (`SecurityScheme.bearer`, `SecurityScheme.basic`, or one of your own, of an OpenAPI Security Scheme Object), or else the `status` it responds with. `SecurityRequirement.of` reads the requirements of a handler, which documents of the API, such as those of `angel3_openapi`, list. The handler of `chain` has the requirements of the handlers it runs
* **Services:** `DocumentedService`, of a service that tells documents of its API, such as those of `angel3_openapi`, what its routes do not: the query parameters its `index` takes from a client, by name with the JSON Schema of each (`indexQueryParameters`), and the errors its methods may give besides a `400` and a `404`, by method and status (`errorResponses`). `MapService` implements it: `$sort` and `$limit`, or none if `allowQuery` is `false`, and no errors
* **Services:** `Service.dataType` is the type of a service's data, its `Data`, as `Todo` of an `OrmService<int?, Todo, TodoQuery>`, which `angel3_openapi` finds the schema of a service by. That of a `HookedService` is that of the service it wraps, as the one `app.use` gives has a `dynamic` `Data`
* **Mutual TLS:** `AngelHttp.fromSecurityContext`, `AngelHttp.secure`, `AngelHttp2`, `startSharedSecure` and `startSharedHttp2` take `requestClientCertificate`, which asks each client for a certificate in the TLS handshake. `RequestContext.clientCertificate` gives the certificate of the request's connection, for HTTP/1 and HTTP/2 requests alike, or `null` if the client presented none; it is `null` for other drivers. `AngelHttp.secure` takes `clientAuthoritiesPath`, a .pem of the CA certificates that may sign a client's certificate, resolved like its other paths; a certificate that they did not sign fails the handshake
* **Mutual TLS:** The same drivers and functions take `requireClientCertificate`, with which a client that presents no certificate fails the handshake, so that every request has one. For `AngelHttp`, which `HttpServer.bindSecure` cannot do it for, the server is of a `SecureServerSocket` instead

### Fixes in 10.2.0

* **Docs:** The README has a Production mode section: what `ANGEL_ENV=production` changes, and why an app should set it when deployed
* **Docs:** `MapService.autoIdAndDateFields` says that the dates are stored as ISO 8601 strings, not `DateTime`s
* **Docs:** The README's package table lists `angel3_orm_sqlite`, `angel3_prometheus` and `angel3_openapi`, and describes the mutual TLS and OAuth 2.1 support of `angel3_auth_server` and `angel3_production`. Its Mutual TLS section points to the reverse proxy configurations of `angel3_auth_server`. Its installation snippet asks for 10.2.0

## 10.1.0

### New in 10.1.0

* **Request bodies:** `RequestContext.bodyFieldsAll` gives every value of each field of a form body, `x-www-form-urlencoded` or the text parts of `multipart/form-data`, in order, as `Uri.queryParametersAll` does for the query. `bodyAsMap` still keeps only the last value of a field given more than once; `bodyFieldsAll` lets a handler read every value, or refuse a repeated field. It is empty for JSON and other bodies

### Fixes in 10.1.0

* **Docs:** The README's Kelicap sample compiles, the package table lists `angel3_oidc_server`, and the migration guide lists the `bool` id change again

## 10.0.1

### Fixes in 10.0.1

* **Docs:** Update supported templates on the README

## 10.0.0

### Breaking changes in 10.0.0

* **Breaking:** `AngelHttp.addResponseHeader` throws an `ArgumentError`, before adding any of the call's headers, for a header that cannot be sent, where `dart:io` threw an `HttpException` or a `FormatException` once it had added those before it, and `removeResponseHeader` throws one for a name that is not a header name
* **Breaking:** `AngelHttp.removeResponseHeader` removes more of the default headers: each value of a list, every value equal to a given one, and, if none matches exactly, those that match ignoring case. It took a list as one value, which matched nothing, and removed only the first exact match
* **Breaking:** `MirrorsReflector` moved to the new `angel3_container_mirrors` package
* **Breaking:** `chain` stops at the first handler that does not return `true`, like a route's handlers
* **Breaking:** Buffered responses use `Content-Length` instead of chunked encoding, unless `res.chunked` is `true`
* **Breaking:** `Service.parseId<bool>` rejects ids other than `true` and `false` with a 400
* **Breaking:** HTTP/2 sessions and their cookie are created only when `req.session` is first read

### New in 10.0.0

* `AngelHttp2.addResponseHeader` and `AngelHttp2.removeResponseHeader` set default headers of the responses, HTTP/2 ones and those of the HTTP/1 requests that `allowHttp1` serves, by the rules of those of `AngelHttp`, and, unlike those, also before `startServer`. HTTP/2 responses get them as they send their headers, also an error response that is not finalized, but not the headers HTTP/2 forbids, such as `connection`, nor `content-length`, which only a response knows; a header `dart:io` keeps one value of, such as `expires`, keeps the last one added, and a default `set-cookie` is sent as given, before the response's own cookies. A response's own headers and cookies do not get the defaults. A header that cannot be sent, on HTTP/2 or by the rules `dart:io` has for headers such as `expires`, throws an `ArgumentError`, and adds none of the call's headers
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
* **HTTP/2:** Status and headers are sent for every response, request bodies use flow control, and malformed requests are a 400. A failure after a streamed response sent its headers resets the stream, where a second HEADERS frame broke the protocol, and `AngelHttp2.drain` returns the same future when called again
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
