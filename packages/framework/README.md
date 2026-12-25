# Angel3 Framework

[![Angel3 Framework](../../assets/branding//angel3_logo.png)](https://github.com/dart-backend/angel)

![Pub Version (including pre-releases)](https://img.shields.io/pub/v/angel3_framework?include_prereleases)
[![Null Safety](https://img.shields.io/badge/null-safety-brightgreen)](https://dart.dev/null-safety)
[![Discord](https://img.shields.io/discord/1060322353214660698)](https://discord.gg/3X6bxTUdCM)
[![License](https://img.shields.io/github/license/dart-backend/angel)](https://github.com/dart-backend/angel/tree/master/packages/framework/LICENSE)
[![melos](https://img.shields.io/badge/maintained%20with-melos-f700ff.svg?style=flat-square)](https://github.com/invertase/melos)

Angel3 framework is a high-powered HTTP server with support for dependency injection, sophisticated routing, authentication, ORM, graphql etc. It is designed to keep the core minimal but extensible through a series of plugin packages. It won't dictate which features, databases or web templating engine to use. This flexibility enable Angel3 framework to grow with your application as new features can be added to handle the new use cases.

This package is the core package of [Angel3](https://github.com/dart-backend/angel). For more information, visit us at [Angel3 Website](https://angel3-framework.web.app).

## Installation and Setup

### (Option 1) Create a new project by cloning from boilerplate templates

1. Download and install [Dart](https://dart.dev/get-dart)

2. Clone one of the following starter projects:

   * [Angel3 Basic Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic)
   * [Angel3 PostgreSQL ORM Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_postgres_orm)
   * [Angel3 MySQL ORM Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_mysql_orm)
   * [Angel3 GraphQL Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_graphql)
   * [Angel3 MongoDB Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_mongo)
   * [Angel3 RethinkDB Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_rethinkdb)
   * [Angel3 Sembast Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_sembast)
   * [Angel3 Kelicap Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_kelicap)

3. Run the project in development mode (*hot-reloaded* is enabled on file changes).

   ```bash
   dart --observe bin/dev.dart
   ```

4. Run the project in production mode (*hot-reloaded* is disabled).

   ```bash
   dart bin/prod.dart
   ```

5. Run it in a container with [Podman](https://podman.io/): build and run the provided `Containerfile`, or use Podman Compose with `contrib/deployment/compose.yaml`, as the project's `README.md` describes.

### (Option 2) Create a new project with Angel3 CLI

1. Download and install [Dart](https://dart.dev/get-dart)

2. Install the [Angel3 CLI](https://pub.dev/packages/angel3_cli):

   ```bash
   dart pub global activate angel3_cli
   ```

3. On terminal, create a new project:

   ```bash
   angel3 init hello
   ```

4. Run the project in development mode (*hot-reloaded* is enabled on file changes).

   ```bash
   dart --observe bin/dev.dart
   ```

5. Run the project in production mode (*hot-reloaded* is disabled).

   ```bash
   dart bin/prod.dart
   ```

6. Run it in a container with [Podman](https://podman.io/): build and run the provided `Containerfile`, or use Podman Compose with `contrib/deployment/compose.yaml`, as the project's `README.md` describes.

### (Option 3) Add Angel3 to an existing project

In your `pubspec.yaml`:

```yaml
dependencies:
  angel3_framework: ^10.5.0
```

## Usage

```dart
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';

void main() async {
  var app = Angel();

  // Index route. Returns JSON.
  app.get('/', (req, res) => 'Welcome to Angel!');

  // Accepts a URL like /greet/foo or /greet/bob.
  app.get('/greet/:name', (req, res) => 'Hello, ${req.params['name']}!');

  // Simple fallback to throw a 404 on unknown paths.
  app.fallback((req, res) => throw AngelHttpException.notFound());

  var http = AngelHttp(app);
  await http.startServer('127.0.0.1', 3000);
  print('Listening at ${http.uri}');
}
```

See the [example](example/) directory for services, views, error handling and more.

## Production mode

Set the `ANGEL_ENV` environment variable to `production` when deploying:

```bash
ANGEL_ENV=production dart bin/main.dart
```

Without it, the app runs in development mode, which is slower:

* **Routes.** In production, the route tree, including groups and mounted routers, is flattened once, and the routes that a path resolves to are cached, for up to `app.maxHandlerCacheSize` paths (1024 by default). In development, every request resolves its path against the routes again.
* **Timing.** In development, each request is also timed, for its log record.
* **Errors.** An unexpected error of a request, one that is not an `AngelHttpException`, is answered with a `500` whose message is its text in development, and `500 Internal Server Error` in production, as the text may tell what clients should not know, such as a connection string. It is logged in both. An `AngelHttpException` that a handler throws keeps its message.

`app.environment.isProduction` tells which mode an app runs in, and `Angel(environment: AngelEnvironment('production'))` sets it in code, such as in a test.

## Running without `dart:mirrors` (AOT)

`dart compile exe` and Flutter do not support `dart:mirrors`. Create the app without a `reflector` and it runs with reflection disabled:

```dart
var app = Angel(); // no MirrorsReflector

app.container.registerSingleton(Greeter());   // register what you inject
app.use('/api/todos', MapService());           // services and hooks work as usual

// Inject with an explicit InjectionRequest instead of reflecting on the closure.
app.get('/greet/:name', ioc(
  (Greeter greeter, String name) => greeter.greet(name),
  injection: InjectionRequest.constant(required: [Greeter, ['name', String]]),
));

// Controllers take their mount path from `expose` and add routes in `configureRoutes`.
class HealthController extends Controller {
  HealthController() : super(expose: const Expose('/health'));

  @override
  void configureRoutes(Routable routable) =>
      routable.get('/', (req, res) => {'status': 'ok'});
}
```

Without reflection, these features are unavailable: `@Expose` on controller methods, the `@Middleware` and `@Hooks` annotations (they are ignored), automatic constructor injection in `container.make`, and `ioc` without `injection:`. See [example/no_mirrors.dart](example/no_mirrors.dart) for a complete app.

To keep them in an AOT-compiled app, mark the classes `@injectable`, generate their reflection data with [`angel3_container_generator`](https://pub.dev/packages/angel3_container_generator), and pass it to the app: `Angel(reflector: StaticReflector.combine([...]))`. On the Dart VM, `MirrorsReflector` of [`angel3_container_mirrors`](https://pub.dev/packages/angel3_container_mirrors) does the same with `dart:mirrors`.

## Middleware around handlers

A handler of a pipeline runs, and returns `true` for the next one to run. A handler made with `around` runs *around* the handlers after it instead: its `next` runs the rest of the pipeline, and completes when the rest has, or fails with its error, so code after it runs after them, as in a `try`/`finally`:

```dart
// Timing, and the status of the response once it is sent.
app.fallback(around((req, res, next) async {
  var watch = Stopwatch()..start();
  res.done.then((_) => log('${req.path} ${res.statusCode} ${watch.elapsed}'));
  await next();
}));

// A transaction around a route: committed if its handlers succeed, rolled
// back if one throws. Its executor is the request's, for the handlers.
app.chain([
  around((req, res, next) async {
    await executor.transaction((tx) async {
      req.container!.registerSingleton<QueryExecutor>(tx);
      await next();
    });
  }),
]).post('/orders', createOrder);
```

* **Where it runs.** `next` runs the handlers after it of its route, and of the routes after it, as of `app.fallback`, `app.chain`, a group or a route's `middleware`. In `chain([...])`, `next` runs the rest of that chain.
* **Errors.** An error of the rest fails `next`: catch it to answer it yourself, or let it through to the app's error handler, as a `500` or the `AngelHttpException` thrown.
* **Stopping.** A handler that does not call `next` stops the pipeline, as one that returns `false`: it answers the request itself. `next` may be called once.
* **Paths of no route.** If every handler continues, as an `around` fallback that calls `next` does, and none answers the request (it writes nothing, and leaves the status at 200), the request is answered with a `404`, as one that matches no route is. So `app.fallback(around(...))` above does not answer unknown paths, and its `res.done` sees their `404`.
* **The response is sent after the pipeline,** so `next` completes before it is. Do not wait for `res.done` in the handler, which would never complete; use `res.done.then(...)`, as above.
* **Rewriting the body.** Call `res.useBuffer()` before `next`, and rewrite `res.buffer` after it, of handlers that write without closing the response. A handler that closes it, as one that returns a value, locks the buffer: rewrite that body in one of `app.responseFinalizers`, which also run on unbuffered responses, before their headers are sent.
* **Cost.** A pipeline of no `around` handler runs as before.

## Middleware from annotations

An annotation that extends `HandlerAnnotation` adds a middleware, built from its arguments, to the routes of the controller or controller method it is on:

```dart
class RequireHeader extends HandlerAnnotation {
  final String name;

  const RequireHeader(this.name);

  @override
  RequestHandler get handler => (req, res) {
    if (req.headers?.value(name) == null) {
      throw AngelHttpException.badRequest(message: 'Missing header: $name');
    }
    return true;
  };
}

@Expose('/reports')
@RequireHeader('x-tenant')
class ReportController extends Controller {
  @Expose('/')
  List<String> index() => ['sales'];
}
```

For middleware that takes no arguments, `@Middleware([requireTenant])`, of top-level or static functions, works the same way.

Both kinds of annotation also guard:

* **A handler** given to a route, as to `app.get`, or to `ioc`. They run after the route's middleware, and before the `match` of the handler's parameters is checked, so one that refuses the request also keeps it from the next route. A function given as middleware, as to `chain`, is not guarded by its own annotations.
* **A service, or one of its methods:** its routes, and the actions that clients send through `angel3_websocket`, but not calls of your own code. A `HandlerAnnotation` also applies to the services that extend it, and to methods that override the one it is on; `@Middleware` on a service does not. Both also guard the service that `Service.map` makes of it.

On a controller:

* **On a class**, it guards all the controller's routes, with those added in `configureRoutes`, and the routes of its subclasses. **On a method**, it also guards a method that overrides it.
* **Wildcard routes.** The controller's middleware also runs on a wildcard route added in `configureRoutes`, such as `routable.all('*', ...)`, and so for every request under the controller's path, even one that another route serves. The app logs a warning. Add middleware meant for other routes to the app instead.
* **Reflection.** Annotations are read through the app's reflector. Those of handlers may also be read through that of a mounted app that has them. Without a reflector, add the middleware in `configureRoutes`.

[`angel3_auth`](https://pub.dev/packages/angel3_auth) has annotations that require roles and permissions, such as `@RequireRole('admin')`.

## Hooks from annotations

`@Hooks` adds hooks to a service, or to one of its methods, when the service is given to `app.use`:

```dart
void checkTenant(HookedServiceEvent e) {
  if (e.request?.headers?.value('x-tenant') == null) {
    throw AngelHttpException.forbidden();
  }
}

@Hooks(before: [checkTenant])
class ReportService extends MapService {}
```

They run before the hooks that you add to the service that `app.use` returns, those on the class before those on the method. Hooks on a class do not apply to the services that extend it, nor those on a method to its overrides. They need a reflector that describes the service.

## Filtering the results of a service

`mapResult`, called in a `before` hook, changes the result of a service method before the `after` hooks run:

```dart
var todos = app.use('/api/todos', MapService());

todos.beforeIndexed.listen((e) {
  e.mapResult((result) => [
    for (var todo in result as List)
      if (todo['private'] != true) todo,
  ]);
});
```

For `index`, return a list. For the other methods, return a record, or throw, as with `AngelHttpException.notFound()`, to hide it. The method has run by then: to refuse a write, throw in the `before` hook itself.

Register a hook that filters before any that may `cancel` the call, such as one that returns a cached result: the hooks after a `cancel` do not run, and the result would not be filtered.

`mapResult` does not see a result that an `after` hook sets in place of the one it gave, so an `after` hook must not set records that `mapResult` would hide. The exception is a call that a hook `cancel`s without a result: `mapResult` then runs last, on the result that the `after` hooks set.

## Invalid input

Input that the framework reads itself, such as a body, a query or the id of a service, is answered with a `400 Bad Request` if it is malformed. A `FormatException` of your own code is an unexpected error, and so a `500`. For input that a handler parses, throw an `AngelHttpException`:

```dart
app.get('/reports/:year', (req, res) {
  var year = int.tryParse(req.params['year'].toString());
  if (year == null) {
    throw AngelHttpException.badRequest(message: 'Invalid year');
  }
  return {'year': year};
});
```

Services read JSON: a form, or a body of another type, is a `400` too. To take forms, give the service a `readData`, or wrap one that does not have it with `map`:

```dart
Map<String, dynamic> same(Map<String, dynamic> data) => data;

app.use('/api/messages', MapService().map(
  same,
  same,
  readData: (req, res) => req.bodyAsMap,
));
```

The values of a form are all strings. A page of another site can send a form with the user's cookies, so protect such a service against CSRF, as with the `CsrfFilter` of [`angel3_security`](https://pub.dev/packages/angel3_security).

## Request limits

`req.parseBody()` (also used by services) reads at most `app.maxBodySize` bytes, 10 MB by default, and answers larger requests with `413 Payload Too Large`:

```dart
var app = Angel()..maxBodySize = 1024 * 1024; // 1 MB for the whole app

// Allow larger bodies on one route by raising the limit before parsing.
app.post('/upload', uploadHandler, middleware: [
  (req, res) {
    req.maxBodySize = 100 * 1024 * 1024; // 100 MB
    return true;
  },
]);
```

Set `app.maxBodySize = null` to remove the limit. In production, resolved routes are cached per request path; the cache holds at most `app.maxHandlerCacheSize` entries (1024 by default, `0` disables it).

## Starting and stopping

A driver, such as `AngelHttp`, runs the app's `startupHooks` before it serves requests. Its `close` stops accepting requests, waits up to `closeTimeout` (10 seconds by default) for those in progress, then runs the `shutdownHooks` and closes the app's services:

```dart
var app = Angel();

app.startupHooks.add((app) async {
  // Already open, if another hook failed and the start is tried again.
  if (app.container.has<Database>()) return;
  var db = await Database.connect();
  app.container.registerSingleton<Database>(db);
  app.shutdownHooks.add((_) => db.close());
});

var http = AngelHttp(app);
await http.startServer('127.0.0.1', 3000);

// Later
await http.close();
```

* **One server for each driver.** Calling `startServer` again is a `StateError`, unless the start failed to bind, or in a startup hook. Make another driver for another server.
* **A start tried again** runs every startup hook again, also those that did not fail, and keeps what they registered or opened. Write hooks that can run twice, as the one above, which checks the container first: `registerSingleton` fails if the type already has a singleton.
* **Several drivers** can serve one app, as on two ports. The app's shutdown hooks run, and its services close, once the last driver closes. Close each driver yourself, not in a shutdown hook of the app.
* **A closed app stays closed.** Make a new `Angel` to start again.
* **Mounted apps** start and close with the app they are mounted on. Mount an app that also has a driver of its own before the other app starts, or in a startup hook: otherwise stopping it closes it, though the other still serves it.
* **Services** are closed with the app, which waits up to `app.serviceCloseTimeout` (10 seconds by default) for each. `close` fails if one of them fails to close.
* **Without a driver**, as in a worker or a test, call `runStartupHooks` and `stop`:

  ```dart
  var start = await app.runStartupHooks();
  // ...
  await app.stop(start: start);
  ```

## Detached responses

`res.detach()` gives a handler the underlying response, to write to it directly or to upgrade the connection. The framework then sends nothing on it, and leaves the request open: **call `req.close()` once you are done with it**, or it stays in memory and its `shutdownHooks` never run.

```dart
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';

Future<void> echo(RequestContext req, ResponseContext res) async {
  await res.detach();
  var socket = await WebSocketTransformer.upgrade(
    (req as HttpRequestContext).rawRequest!,
  );
  socket.listen(socket.add, onDone: req.close);
}
```

What the handler returns after detaching is ignored, but a `Future` is awaited. If the handler fails after detaching, the framework closes the request for it, and ends the response: with a `500` over HTTP/1, or by closing the connection if part of the response was sent, and by resetting the stream over HTTP/2. `res.isDetached` tells whether a response is detached. For WebSockets, use [`angel3_websocket`](https://pub.dev/packages/angel3_websocket), which does all this.

## Mutual TLS

With mutual TLS (mTLS), a client also presents a certificate in the TLS handshake, which identifies it to the server, as OAuth 2.0 clients may do (RFC 8705). To ask clients for one, start the server with `requestClientCertificate: true`, and trust the certificate authorities that may sign theirs:

```dart
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';

Future<void> main() async {
  var app = Angel();
  app.get('/whoami', (req, res) {
    var certificate = req.clientCertificate;
    if (certificate == null) throw AngelHttpException.notAuthenticated();
    return certificate.subject;
  });

  var context = SecurityContext()
    ..useCertificateChain('server.pem')
    ..usePrivateKey('server.key')
    // The CAs whose client certificates are accepted.
    ..setClientAuthorities('client_ca.pem')
    ..setTrustedCertificates('client_ca.pem');

  var http = AngelHttp.fromSecurityContext(
    app,
    context,
    requestClientCertificate: true,
  );
  await http.startServer('0.0.0.0', 8443);
}
```

How it behaves:

* **`RequestContext.clientCertificate`** is the certificate of the request's connection, or `null` if the client presented none. A handler decides whether a certificate is required.
* **Requiring a certificate.** With `requireClientCertificate: true` in place of `requestClientCertificate`, a client that presents no certificate fails the handshake, so every request that reaches the app has one. Use it for a server that only mTLS clients use: an OAuth 2.0 server must not, as browsers and public clients connect to it without one.
* **Check who signed it.** A `SecurityContext` that trusts more than your clients' CAs, such as `SecurityContext(withTrustedRoots: true)`, accepts any certificate that they sign, so check its `issuer` or `subject` too.
* **Verification happens in the handshake.** A certificate that doesn't verify against the trusted certificates of the `SecurityContext`, such as a self-signed one, fails the handshake, so the request never reaches the app.
* **HTTP/2.** `AngelHttp2` takes `requestClientCertificate` and `requireClientCertificate` too, for its HTTP/2 requests and the HTTP/1 requests of `allowHttp1`. So do `startSharedSecure` and `startSharedHttp2`, for servers shared by several isolates, and `AngelHttp.secure`, whose `clientAuthoritiesPath` is the .pem of the trusted CAs.
* **Behind a reverse proxy** that terminates TLS, `clientCertificate` is `null`, as the server's TLS connection is to the proxy. A proxy may forward the client's certificate in a header, which the app must read itself, and only from the proxy. The [angel3_auth_server README](https://pub.dev/packages/angel3_auth_server#behind-a-reverse-proxy) has nginx and Apache configurations that do it.
* **With `angel3_production`**, `--client-ca-file` and `--require-client-certificate` turn it on for every instance, with `--ssl` or `--http2`.
* **OAuth 2.0 clients.** `angel3_auth_server` authenticates clients by certificate and binds access tokens to it (RFC 8705).
* **What a certificate gives.** `X509Certificate` of `dart:io` has its `subject`, `issuer`, validity dates, `der`, `pem` and `sha1`. The SHA-256 of its `der` is the thumbprint that RFC 8705 binds tokens to.

## Full-stack with Kelicap

[Kelicap](https://github.com/dukefirehawk/kelicap), a derivative of AngularDart, builds the web client of an Angel3 application. The client calls the server's services with [angel3_client](https://pub.dev/packages/angel3_client), whose `browser.dart` compiles to JavaScript with `dart2js` since 10.0.1:

```dart
import 'package:angel3_client/browser.dart';

Future<void> main() async {
  var app = Rest('http://localhost:3000');

  // `TodoSerializer` is generated by `angel3_serialize`, so the client and the server share the model class.
  var todos = app.service<String, Todo>(
    'todos',
    deserializer: (x) => TodoSerializer.fromMap(x as Map),
  );
  List<Todo> list = await todos.index() ?? [];
}
```

To start a new full-stack project, clone the [Angel3 Kelicap Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_kelicap). Its `README.md` describes how to serve the client in development.

## Products Built with Angel3

| Product | What it is |
| --- | --- |
| [PariBase](https://github.com/dukefirehawk/paribase) | Self-hosted, real-time storage on RethinkDB, with Firebase-compatible Realtime Database and Auth APIs. Its Dart client is [paribase](https://pub.dev/packages/paribase) |

## Available Packages

Angel3 is a collection of packages: pick the ones a project needs. Each is described in its own README.

| Package | Description |
| --- | --- |
| **Core** | |
| [angel3_framework](https://pub.dev/packages/angel3_framework) | The HTTP and HTTP/2 server: routing, services, controllers, middleware and dependency injection |
| [angel3_route](https://pub.dev/packages/angel3_route) | Isomorphic router with route parameters, groups and middleware, also usable in Flutter and the browser |
| [angel3_container](https://pub.dev/packages/angel3_container) | Hierarchical dependency injection container, with pluggable reflection backends |
| [angel3_container_mirrors](https://pub.dev/packages/angel3_container_mirrors) | `MirrorsReflector`, a `dart:mirrors` reflection backend for apps run on the Dart VM (new in 10.0.0) |
| [angel3_container_generator](https://pub.dev/packages/angel3_container_generator) | Generates reflection data for `@injectable` classes, so DI works without `dart:mirrors` (AOT) |
| [angel3_configuration](https://pub.dev/packages/angel3_configuration) | Loads YAML configuration files, per environment, and `.env` files |
| [angel3_http_exception](https://pub.dev/packages/angel3_http_exception) | An HTTP exception that is serialized to JSON for clients |
| **Data and persistence** | |
| [angel3_model](https://pub.dev/packages/angel3_model) | Base data model classes, such as `Model` with an id and timestamps |
| [angel3_serialize](https://pub.dev/packages/angel3_serialize) | Annotations for model serialization |
| [angel3_serialize_generator](https://pub.dev/packages/angel3_serialize_generator) | Generates model classes, `toJson`/`fromMap` serializers and TypeScript definitions |
| [angel3_orm](https://pub.dev/packages/angel3_orm) | ORM runtime: a database-agnostic query builder and the loading of relations |
| [angel3_orm_generator](https://pub.dev/packages/angel3_orm_generator) | Generates the ORM's query classes and migrations from models |
| [angel3_orm_postgres](https://pub.dev/packages/angel3_orm_postgres) | PostgreSQL executor for the ORM, with transactions and savepoints |
| [angel3_orm_mysql](https://pub.dev/packages/angel3_orm_mysql) | MySQL and MariaDB executors for the ORM |
| [angel3_orm_sqlite](https://pub.dev/packages/angel3_orm_sqlite) | SQLite executors for the ORM, run in background isolates |
| [angel3_orm_service](https://pub.dev/packages/angel3_orm_service) | A service over the ORM's query classes |
| [angel3_migration](https://pub.dev/packages/angel3_migration) | Schema DSL for database migrations |
| [angel3_migration_runner](https://pub.dev/packages/angel3_migration_runner) | Runs migrations on PostgreSQL, MySQL, MariaDB and SQLite |
| [angel3_mongo](https://pub.dev/packages/angel3_mongo) | A service backed by MongoDB |
| [angel3_rethinkdb](https://pub.dev/packages/angel3_rethinkdb) | A service backed by RethinkDB, with changefeeds |
| [angel3_sembast](https://pub.dev/packages/angel3_sembast) | A service backed by Sembast, an embedded NoSQL database |
| [angel3_redis](https://pub.dev/packages/angel3_redis) | A service backed by Redis, also usable as a cache |
| [angel3_file_service](https://pub.dev/packages/angel3_file_service) | A service that persists data to a JSON file, for development |
| [angel3_paginate](https://pub.dev/packages/angel3_paginate) | Platform-agnostic pagination of lists |
| **Authentication and security** | |
| [angel3_auth](https://pub.dev/packages/angel3_auth) | Authentication with JWTs, local and Basic strategies |
| [angel3_auth_client](https://pub.dev/packages/angel3_auth_client) | Sign in users with OAuth2 providers, such as Google or GitHub |
| [angel3_auth_saml2](https://pub.dev/packages/angel3_auth_saml2) | SAML 2.0 single sign-on, as a service provider, with Okta, Microsoft Entra ID, Keycloak and others |
| [angel3_auth_twitter](https://github.com/dart-backend/angel/tree/master/packages/security/auth_twitter) | Sign in users with Twitter OAuth 1.0a (not published) |
| [angel3_auth_server](https://pub.dev/packages/angel3_auth_server) | Building blocks of an OAuth 2.0 / 2.1 authorization server, with PKCE, introspection, client registration and mutual TLS |
| [angel3_oidc_server](https://pub.dev/packages/angel3_oidc_server) | An OpenID Provider (OpenID Connect) on top of `angel3_auth_server` |
| [angel3_security](https://pub.dev/packages/angel3_security) | CSRF protection, signed cookies and rate limiting |
| [angel3_cors](https://pub.dev/packages/angel3_cors) | Cross-Origin Resource Sharing (CORS) middleware |
| **Views and templates** | |
| [jael3](https://pub.dev/packages/jael3) | Jael, a server-side HTML templating engine |
| [jael3_preprocessor](https://pub.dev/packages/jael3_preprocessor) | Resolves the template inheritance and includes of Jael templates |
| [angel3_jael](https://pub.dev/packages/angel3_jael) | Renders Jael templates as Angel3 views |
| [jael3_web](https://github.com/dart-backend/angel/tree/master/packages/jael/jael_web) | Experimental virtual DOM engine built on Jael (not published) |
| [jael3_language_server](https://github.com/dart-backend/angel/tree/master/packages/jael/jael_language_server) | Language Server Protocol implementation for Jael (not published) |
| [angel3_mustache](https://pub.dev/packages/angel3_mustache) | Renders Mustache templates as views |
| [angel3_jinja](https://pub.dev/packages/angel3_jinja) | Renders Jinja templates as views |
| [angel3_markdown](https://pub.dev/packages/angel3_markdown) | Renders Markdown files as views |
| [angel3_html](https://pub.dev/packages/angel3_html) | Sends `belatuk_html_builder` nodes as HTML responses |
| [angel3_seo](https://pub.dev/packages/angel3_seo) | Inlines CSS and JavaScript into HTML pages, for faster first loads |
| **Real time, clients and tools** | |
| [angel3_websocket](https://pub.dev/packages/angel3_websocket) | WebSockets for services and controllers, with browser and `dart:io` clients |
| [angel3_sync](https://pub.dev/packages/angel3_sync) | Synchronizes WebSocket events across instances with `belatuk_pub_sub` |
| [angel3_client](https://pub.dev/packages/angel3_client) | Client for Angel3 services, for the browser, Flutter and the command line |
| [angel3_static](https://pub.dev/packages/angel3_static) | Serves static files, with caching and `Range` requests |
| [angel3_cache](https://pub.dev/packages/angel3_cache) | Response caching middleware, and a caching service |
| [angel3_proxy](https://pub.dev/packages/angel3_proxy) | Forwards requests to another server |
| [angel3_shelf](https://pub.dev/packages/angel3_shelf) | Runs `shelf` handlers in Angel3, and Angel3 in `shelf` |
| [angel3_user_agent](https://pub.dev/packages/angel3_user_agent) | Parses the user agent of requests |
| [angel3_validate](https://pub.dev/packages/angel3_validate) | Validates request bodies and queries, on the server and the client |
| [angel3_hot](https://pub.dev/packages/angel3_hot) | Hot reloading of the server during development |
| [angel3_production](https://pub.dev/packages/angel3_production) | Runs the app in several isolates, with respawning, graceful shutdown and client certificates |
| [angel3_prometheus](https://pub.dev/packages/angel3_prometheus) | Prometheus metrics of the requests, served for each instance (new) |
| [angel3_openapi](https://pub.dev/packages/angel3_openapi) | OpenAPI 3.1 documents of the routes and services, with a Swagger UI page (new) |
| [angel3_test](https://pub.dev/packages/angel3_test) | Testing utilities: a client that sends mock requests, and matchers |
| [angel3_mock_request](https://pub.dev/packages/angel3_mock_request) | Mock `dart:io` requests and responses, for tests without a server |

## Upgrading to 10.6.0

Every part of a `multipart/form-data` body needs a `name`: a body with a part that has none is a `400`. Name the parts in any client that leaves it out, such as a script that uploads a single file. Browser forms always send one.

## Upgrading to 10.5.0

10.5.0 has breaking changes. Those that may need changes in an app:

* **Detached responses:** a handler that `detach`es a response must call `req.close()`: see [Detached responses](#detached-responses). Upgrade `angel3_websocket` to 10.2.0, and `angel3_proxy` and `angel3_shelf` to 10.1.1, with the framework.
* **`FormatException`:** one thrown by a handler is a `500`, where it was a `400`: see [Invalid input](#invalid-input).
* **Mounted apps:** their startup and shutdown hooks run with those of the app they are mounted on. Remove code that runs them.
* **Restarting:** a closed app cannot be started, and a driver serves one server: see [Starting and stopping](#starting-and-stopping).
* **Controllers:** the controller's middleware runs on the routes of `configureRoutes` too. Remove it from that method if you add it there, or it runs twice. It also runs before a wildcard middleware added there, such as `routable.all('*', loadUser)`, which used to run first: if a guard of the controller needs it, put it first in `Controller.middleware`, or in the `middleware` of the class's `@Expose`.
* **Annotations:** `@Middleware` now also guards controllers, `ioc` functions, and handlers added through `chain`, `group`, a mounted `Routable` or `configureRoutes`, where it was ignored: see [Middleware from annotations](#middleware-from-annotations). Check that its handlers return `true` to continue.
* **`@Hooks`:** those on a service, or on its methods, run, where they were ignored unless you called `addHooks`: see [Hooks from annotations](#hooks-from-annotations).
* **Canceled `index`:** the `after` hooks get a list, empty if there is no result, where they got `null`.

The [CHANGELOG](CHANGELOG.md) has the full list.

## Migrating from 9.x to 10.0.0

The breaking changes of each release are listed in the [CHANGELOG](CHANGELOG.md). Those of 10.0.0 that need changes in an app:

### `MirrorsReflector` moved to `angel3_container_mirrors`

Add `angel3_container_mirrors` to your dependencies, and change the import:

```dart
// 9.x
import 'package:angel3_container/mirrors.dart';

// 10.0.0
import 'package:angel3_container_mirrors/angel3_container_mirrors.dart';

var app = Angel(reflector: MirrorsReflector());
```

To compile the app with `dart compile exe`, use generated reflection data instead, or no reflector, as [Running without `dart:mirrors`](#running-without-dartmirrors-aot) describes.

### `chain` stops at the first handler that does not return `true`

Like the handlers of a route, each handler given to `chain` must return `true` for the next one to run. A handler that returns nothing, such as a middleware that only sets a value, now stops the chain:

```dart
// 9.x: `handler` ran after it
chain([(req, res) { req.params['user'] = 'me'; }, handler]);

// 10.0.0
chain([(req, res) { req.params['user'] = 'me'; return true; }, handler]);
```

### Buffered responses send `Content-Length`

A buffered response is sent with a `Content-Length` header instead of chunked transfer encoding. Set `res.chunked = true` to send it chunked.

### Default response headers

`AngelHttp.addResponseHeader` and `removeResponseHeader` take a `Map` of headers:

* `addResponseHeader` throws an `ArgumentError` for a header that cannot be sent, before it adds any of the call's headers.
* `removeResponseHeader` removes each value of a list, every value equal to a given one, and, if none matches exactly, those that match ignoring case, such as `sameorigin` for the `SAMEORIGIN` that `dart:io` adds. A `null` value removes the header whatever its values.

```dart
var http = AngelHttp(app);
http.removeResponseHeader({'X-FRAME-OPTIONS': 'SAMEORIGIN'});
http.removeResponseHeader({'X-XSS-PROTECTION': null});
http.addResponseHeader({'X-XSRF-TOKEN': 'a591a6d4...'});
```

### `bool` ids

`Service.parseId<bool>` answers ids other than `true` and `false` with a `400 Bad Request`.

### HTTP/2 sessions

An HTTP/2 request gets a session, and the session cookie, only when `req.session` is first read. Code that expects the cookie on every response must read `req.session`.

## Performance Benchmark

The performance benchmark can be found at

[TechEmpower Framework Benchmarks Round 21](https://www.techempower.com/benchmarks/#section=data-r21&test=composite)

## Donation & Support

If you like this project and interested in supporting its development, you can make a donation using the following services:

* [![GitHub](https://img.shields.io/static/v1?label=Sponsor&message=%E2%9D%A4&logo=GitHub&color=%23fe8e86)](https://github.com/sponsors/dukefirehawk)
* [paypal](https://paypal.me/dukefirehawk?country.x=MY&locale.x=en_US) service
