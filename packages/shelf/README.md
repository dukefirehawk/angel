# Angel3 Shelf

![Pub Version (including pre-releases)](https://img.shields.io/pub/v/angel3_shelf?include_prereleases)
[![Null Safety](https://img.shields.io/badge/null-safety-brightgreen)](https://dart.dev/null-safety)
[![Discord](https://img.shields.io/discord/1060322353214660698)](https://discord.gg/3X6bxTUdCM)
[![License](https://img.shields.io/github/license/dart-backend/belatuk-common-utilities)](https://github.com/dart-backend/angel/tree/master/packages/shelf/LICENSE)

**Replacement of `package:angel_shelf` with breaking changes to support NNBD.**

Shelf interop with Angel3. This package lets you run `package:shelf` handlers via a custom adapter. Use the code in this repo to embed existing Angel/shelf apps into other Angel/shelf applications. This way, you can migrate legacy applications without having to rewrite your business logic. This will make it easy to layer your API over a production application, rather than having to port code.

- [Angel3 Shelf](#angel3-shelf)
  - [Installation](#installation)
  - [Usage](#usage)
    - [embedShelf](#embedshelf)
    - [Communicating with Angel with embedShelf](#communicating-with-angel-with-embedshelf)
    - [AngelShelf](#angelshelf)

## Installation

Add the package to your `pubspec.yaml`, and run `dart pub get`:

```yaml
dependencies:
  angel3_shelf: ^10.1.2
```

## Usage

### embedShelf

This is a compliant `shelf` adapter that acts as an Angel request handler. You can use it as a middleware, or attach it to individual routes.

```dart
import 'dart:io';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_shelf/angel3_shelf.dart';
import 'package:shelf/shelf.dart' as shelf;

shelf.Response _echoRequest(shelf.Request request) =>
    shelf.Response.ok('Request for "${request.url}"');

void main() async {
  var app = Angel();
  var http = AngelHttp(app);

  // Angel routes on top
  app.get('/api/hello', (req, res) => {'hello': 'world'});

  // Only on a specific route:
  app.get('/shelf', embedShelf(_echoRequest));

  // Or, re-route all other traffic to an
  // existing application.
  app.fallback(embedShelf(
    shelf.Pipeline()
      .addMiddleware(shelf.logRequests())
      .addHandler(_echoRequest)
  ));

  await http.startServer(InternetAddress.loopbackIPv4, 3000);
  print(http.uri);
}
```

A handler can hijack the request, as `package:shelf_web_socket` does for WebSockets. The Angel3 request then stays open until the hijacked connection closes, and its `shutdownHooks` run after that.

Over HTTP/2, or in an `AngelShelf` whose shelf adapter can't hijack, there is no connection to give: the channel then reads the request's body and writes the response's body. WebSockets need HTTP/1.

To mount a handler under a path, pass `handlerPath`. Its `request.url` is then the rest of the path:

```dart
app.get('/files/*', embedShelf(filesHandler, handlerPath: '/files/'));
```

If an Angel handler has parsed a JSON or form body, the shelf handler gets it written again, with any changes that handler made to `req.bodyAsMap`. An upload (`multipart/form-data`) can't be read again: don't parse it before the shelf handler. The same goes for the next handler of `angelShelf.middleware`.

The scheme of `request.requestedUri` is the one the client used. Over HTTP/1, as with `shelf_io`, an `X-Forwarded-Proto` header decides it. Clients can send that header too, so have your proxy set or remove it if your handlers rely on the scheme.

### Communicating with Angel with embedShelf

You can communicate with Angel3:

```dart
handleRequest(shelf.Request request) {
  // Access original Angel request...
  var req = request.context['angel3_shelf.request'] as RequestContext;

  // ... And then interact with it.
  req.container!.registerNamedSingleton<Foo>('from_shelf', Foo());

  // `req.container` is also available.
  var container = request.context['angel3_shelf.container'] as Container;
  container.make<Truck>().drive();
}
```

### AngelShelf

Angel3 brought about the generic `Driver` class, which is implemented by `AngelHttp`, `AngelHttp2`, etc., and provides the core infrastructure for request handling in Angel. `AngelShelf` is an implementation that wraps shelf requests and responses in their Angel equivalents. Using it is as simple as using `AngelHttp`, or any other driver:

```dart
// Create an AngelShelf driver.
// If we have startup hooks we want to run, we need to call
// `startServer`. Otherwise, it can be omitted.
// Of course, if you call `startServer`, know that to run
// shutdown/cleanup logic, you need to call `close` eventually,
// too.
var angelShelf = AngelShelf(app);
await angelShelf.startServer();

var server = await shelf_io.serve(angelShelf.handler, InternetAddress.loopbackIPv4, 8081);
```

You can also use the `AngelShelf` driver as a shelf middleware - just use `angelShelf.middleware` instead of `angelShelf.handler`. When used as a middleware, if the Angel response context is still open after all handlers run (i.e. no routes were matched), the next shelf handler will be called.

To shut down, close the shelf server, then the driver. `angelShelf.close()` waits for the requests in progress, up to `closeTimeout`, before it runs the shutdown hooks:

```dart
await server.close();
await angelShelf.close();
```

HTTP/1.0 clients, as some reverse proxies are, can't get a streamed response through `shelf_io`, unless it has a `Content-Length`. Other responses have one.

`req.session` creates a session when it is first read, and the client gets its id in a `DARTSESSID` cookie. Read it before you stream the response. Sessions are in the memory of the isolate, so they end with it, and other isolates don't have them. One that is unused for 20 minutes is discarded: pass a `sessionTimeout` to `AngelShelf` to change that.

By default, `shelf_io` holds the parts of a streamed response back until its buffer is full. To send each at once, as for server-sent events, give the response a shelf context:

```dart
app.get('/events', (req, res) async {
  res.properties['shelf_context'] = {'shelf.io.buffer_output': false};
  await res.addStream(events);
});
```

The app's `responseFinalizers` run before shelf gets the response. They can change its status, headers and cookies, but not its body: `res.buffer` is `null`, because `useBuffer` has no effect here. They don't run for a request that no route answers.

`req.ip` is the client's address if the shelf adapter gives it, as `shelf_io` does. With one that doesn't, it is `127.0.0.1` for every client, and a warning is logged: checks of the address, such as `enforceIp` of `angel3_auth`, then do nothing.

```dart
var handler = shelf.Pipeline()
  .addMiddleware(angelShelf.middleware)
  .addHandler(createStaticHandler(...));
```
