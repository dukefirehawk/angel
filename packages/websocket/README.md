# Angel3 Websocket

![Pub Version (including pre-releases)](https://img.shields.io/pub/v/angel3_websocket?include_prereleases)
[![Null Safety](https://img.shields.io/badge/null-safety-brightgreen)](https://dart.dev/null-safety)
[![Discord](https://img.shields.io/discord/1060322353214660698)](https://discord.gg/3X6bxTUdCM)
[![License](https://img.shields.io/github/license/dart-backend/angel)](https://github.com/dart-backend/angel/tree/master/packages/websocket/LICENSE)

WebSocket plugin for Angel3 framework. This plugin broadcasts events from hooked services via WebSockets. In addition, it adds itself to the app's IoC container as `AngelWebSocket`, so that it can be used in controllers as well.

WebSocket contexts are add to `req.properties` as `'socket'`.

## Installation

In your `pubspec.yaml`:

```yaml
dependencies:
  angel3_websocket: ^10.2.1
```

## Usage

### Server-side

```dart
import "package:angel3_framework/angel3_framework.dart";
import "package:angel3_websocket/server.dart";

void main() async {
  var app = Angel();

  var ws = AngelWebSocket(app);
  
  // This is a plug-in. It hooks all your services,
  // to automatically broadcast events.
  await app.configure(ws.configureServer);
  
  // Listen for requests at `/ws`.
  app.all('/ws', ws.handleRequest);
}

```

**What is broadcast:** by default, every `HookedService` of the app sends the result of each `create`, `modify`, `update` and `remove` to every connected socket, signed in or not, whoever the record belongs to. That includes calls over HTTP. `configureServer` wires every `HookedService`, including those added later, so filter the events of a service whose records are not for everyone (see below), or pass `params['broadcast'] = false` to a call that should not be broadcast. The socket that made a change is sent its result in any case, as over HTTP. `restrictToOwner` of `angel3_auth` limits what a service returns, not what is broadcast. Events are encoded with the `serializer` of `AngelWebSocket`, `json.encode` by default, not with `app.serializer`: an event that it cannot encode, as one of a `DateTime`, is logged and not sent, and the call still succeeds.

Filtering events is easy with hooked services. Just return a `bool`, whether synchronously or asynchronously. A filter of the service, in the `configuration` of the service that `app.use` returns or of the service inside it, applies to all of its events, and one in the `params` of a call to that call's event. A socket is sent an event only if each of its filters allows it. A filter that throws, as one that reads the user of a socket that has none, is logged, and its socket is not sent the event:

```dart
myService.configuration['ws:filter'] =
    (HookedServiceEvent e, WebSocketContext socket) async {
  return true;
};

myService.create(data, {
  'ws:filter': (HookedServiceEvent e, WebSocketContext socket) => true,
});
```

**Several servers:** an app that runs on several nodes can pass `AngelWebSocket` a `synchronizationChannel`, of `WebSocketEvent`s, which gives each event to the other nodes, to send to their sockets. An event with a filter is not given to them, as the filter cannot go with it, and they would send it to all of their sockets: only the sockets of the node where the change was made are sent it. For the other nodes to send it too, leave out the filter, or call `batchEvent` with an event that every socket may receive, without a filter: the other nodes are given that.

**Signing in as it connects:** a socket is signed in with the JWT of its upgrade request, if `AngelAuth` is configured: of the `Authorization` header, as the `io` and `flutter` clients send `authToken`, or of the query, if `allowTokenInQuery`. A JWT that is refused, as one that has expired, leaves the socket signed out. With `angel3_framework` 10.5.0 or later, the socket's `request` stays open until the socket closes, when it is closed and its `shutdownHooks` run: after a `WebSocketController`'s `onDisconnect` has finished, or `closeTimeout` has passed, and after the listeners of `onDisconnection` as far as their first `await`. Earlier versions close it once the socket is upgraded, after which it has no headers, cookies or IP address: use `socket.ip` for the client's address, which works with both. If you build a `WebSocketContext` yourself, in an override of `handleRequest`, read `req.ip` before the upgrade and pass it as `ip`.

**Shutting down:** as the app shuts down, its sockets are closed, with code `1000` and the reason "The server is shutting down.", so that clients reconnect to the next server. Each client has `closeTimeout` (5 seconds by default) to answer, after which its socket is no longer handled. The shutdown waits for their requests to close, after a controller's `onDisconnect` (or a `handleConnect` still running, whose socket gets no `onConnection`), and `synchronizationChannel` is closed after that, so `onDisconnect` can still broadcast; events after that are not given to other nodes.

**Origins:** `allowedOrigins` is empty by default, which allows connections from every origin. A browser sends its cookies with the upgrade request, even to a socket that another site opens, so the `token` cookie of `AngelAuth` signs a socket in only if `allowedOrigins` is set to your site's origins: otherwise another site could open a socket in the user's name (cross-site WebSocket hijacking). A handler before `handleRequest` that reads the JWT, as `requireAuthentication`, signs it in whatever the origin. Without `allowedOrigins`, a query token, if `allowTokenInQuery`, signs the socket in even when a cookie is sent too. Once `allowedOrigins` is set, a connection with no `Origin` header, as most clients outside a browser make, is refused too.

#### Without a Controller

Clients send actions as JSON objects, of an `eventName` and its `data`, such as `{"eventName": "echo", "data": "Hello"}`; anything else is answered with an `error` event of a `400 Bad Request`. The clients of this package (see [Client Use](#client-use)) send them for you.

Handle the actions of each socket in an `onConnection` listener, and reply with `socket.send`:

```dart
ws.onConnection.listen((socket) {
  socket.onAction.listen((action) {
    if (action.eventName == 'echo') {
      // Sent as {"eventName": "echo", "data": "Echo: Hello"}.
      socket.send('echo', 'Echo: ${action.data}');
    }
  });
});
```

`ws.onAction` gives the actions of all sockets, but not the socket to reply to. `socket.on['echo']` gives only the `data` of actions that is a JSON object (or `null`); other data is logged as a warning, so use `socket.onAction` for strings, numbers and lists.

#### Adding Handlers within a Controller

`WebSocketController` extends a normal `Controller`, but also listens to WebSockets.

```dart
import 'dart:async';
import "package:angel3_framework/angel3_framework.dart";
import "package:angel3_websocket/server.dart";

@Expose("/")
class MyController extends WebSocketController {
  // A reference to the WebSocket plug-in is required.
  MyController(AngelWebSocket ws):super(ws);
  
  @override
  void onConnect(WebSocketContext socket) {
    // On connect...
  }
  
  // Dependency injection works, too..
  @ExposeWs("read_message")
  void sendMessage(WebSocketContext socket, WebSocketAction action, Db db) async {
    socket.send(
      "found_message",
      db.collection("messages").findOne(where.id(action.data['message_id'])));
  }

  // Event filtering
  @ExposeWs("foo")
  void foo() {
    broadcast('foo', {...}, filter: (socket) => ...);
  }
}
```

`@ExposeWs` methods are found through the app's reflector, so the app needs one that can reflect upon the controller. Generate its reflection data with [`angel3_container_generator`](https://pub.dev/packages/angel3_container_generator), which works in a program compiled with `dart compile exe`: mark the controller `@injectable`, add a `part` directive, run `dart run build_runner build`, and give the app a `StaticReflector` of the generated data:

```dart
import 'package:angel3_container/angel3_container.dart';

part 'my_controller.g.dart';

@injectable
@Expose("/")
class MyController extends WebSocketController { ... }

var app = Angel(reflector: StaticReflector.combine([myControllerReflection]));
```

`MirrorsReflector` of `angel3_container_mirrors` finds them too, without generated code, but needs `dart:mirrors`, which `dart compile exe` does not support.

Without a reflector (the default is `ThrowingReflector`), register the handlers with `exposeWs` in `configureWs` instead. A handler is given the action and the socket; other dependencies are made from `socket.request.container`:

```dart
@Expose("/")
class MyController extends WebSocketController {
  MyController(super.ws);

  @override
  void configureWs() {
    exposeWs("read_message", (action, socket) async {
      var db = socket.request.container!.make<Db>();
      socket.send(
        "found_message",
        await db.collection("messages").findOne(where.id(action.data['message_id'])));
    });
  }
}
```

A handler of `exposeWs` is used in place of an `@ExposeWs` method of the same event name.

Annotations such as `@RequireRole('admin')` of [`angel3_auth`](https://pub.dev/packages/angel3_auth), and `@Middleware([...])`, on the class or on an `@ExposeWs` method, guard the actions too: an action they refuse does not run, and its socket is sent the error. One on the class also guards the handlers of `exposeWs`, if the app has a reflector. They do not guard `onConnect`, `onAction` and `onData`, and the `middleware` of the controller or of `@Expose` runs for HTTP routes only.

The annotations of a service, or of one of its methods, guard its actions too, such as `api/todos::create`, as they do its routes. Middleware given to a route, a `chain` or a `group` does not run for actions.

**What annotations see over a socket:** they run against the socket's upgrade request, not the action: its body, `params` and query are those of the upgrade. Use annotations for checks of the user, as `@RequireRole`, and put middleware that reads the body or the query, as `validate(schema)` of `angel3_validate`, in a hook of the service, which is given the action's data, or validate in the service itself. A guard can inject the `WebSocketAction`, to check its data. The guards of each action run in a scope of the socket's container: what they register in it, as a guard of a request does, is of that action only, and the handler of the action does not see it. What a handler registers in `socket.request.container` stays for the socket's later actions.

The `@ExposeWs` methods and the hooks of a `WebSocketController` (`onConnect`, `configureWs`, ...) are not HTTP routes; its other public methods are, as those of a `Controller`, unless annotated `@noExpose`. An `@ExposeWs` method a controller inherits is found if the reflector describes the base class too: mark it `@injectable` as well.

The streams of the server, of a socket and of the clients are broadcast streams: an event is given to those listening when it comes, and is not kept for later. Listen before the event can come, as to `client.on['searched']` before sending the action. On the server, listen to a socket's `onAction` or `onData` in the `onConnection` listener before awaiting anything, as `WebSocketController` does: it listens to them before `onConnect` runs, and handles what comes meanwhile once it has run.

WebSockets are served over HTTP/1.1; a request over HTTP/2 is refused with a `501 Not Implemented`.

### Client Use

This repo also provides two client libraries `browser` and `io` that extend the base `angel3_client` interface, and allow you to use a very similar API on the client to that of the server.

The provided clients also automatically try to reconnect their WebSockets when disconnected, which means you can restart your development server without having to reload browser windows. They try every `reconnectInterval` (10 seconds by default), and each attempt waits for its socket for `reconnectTimeout` (5 seconds by default), or for the interval if that is longer.

They also provide streams of data that pump out filtered data as it comes in from the server.

Clients can even perform authentication over WebSockets, with `authenticateViaJwt`. A client that reconnects signs its new socket in again, with the JWT the server last sent back, before the actions queued meanwhile; the actions sent right after `authenticateViaJwt` run as its user, without waiting for `onAuthenticated`. A JWT that the server refuses is not kept, and one that it refuses with a `401`, `403` or `409` on a reconnection, as one that has expired, is not sent again; one that fails otherwise, as with a `500`, is kept. `logout` forgets the JWT and closes the socket, as no action signs it out, so the client connects again signed out, also with `reconnectOnClose: false`. Once `authToken` changes, as when the app signs in over HTTP as another user, the client reconnects with it instead of the JWT of its last sign-in. Until then, it reconnects only with that JWT, which may be of another user than `authToken`: once it expires, or the server refuses it, the client uses `authToken` again if that is of the same user, or else is signed out until you set another. A client with `authToken` set is signed in with it as it connects: the `io` and `flutter` clients send it with the upgrade request, and the browser client, which cannot, by an `authenticate` action. For a server that checks the JWT as the socket is upgraded, as `requireAuthentication` before `handleRequest`, with `allowTokenInQuery`, construct the browser client with `tokenInUrl: true`, which sends it in the URL instead, as before 10.2.0. Servers and proxies may log the URL.

A socket that is signed in can sign in again as the same user, as with a refreshed JWT, but not as another: that is refused with a `409`, so reconnect to switch users, or let a handler of the server sign the socket out first, with `await auth.logout()(socket.request, socket.response)`. Once its JWT expires, the server closes the socket with `jwtExpiredCloseCode` (`4001`, of `package:angel3_websocket/constants.dart`), and the client reconnects, signed out, or signed in with `authToken` if the app has set a new one. To keep the socket, sign in again with a fresh JWT before it expires.

#### In the Browser

```dart
import "package:angel3_websocket/browser.dart";

void main() async {
  var app = WebSockets("/ws");
  await app.connect();

  var Cars = app.service("api/cars");

  Cars.onCreated.listen((car) => print("New car: $car"));

  // Happens asynchronously
  Cars.create({"brand": "Toyota"});

  // Authenticate a WebSocket, if you were not already authenticated...
  app.authenticateViaJwt('<some-jwt>');

  // Listen for arbitrary events
  app.on['custom_event'].listen((event) {
    // For example, this might be sent by a
    // WebSocketController.
    print('Hi!');
  });
}
```

#### CLI Client

```dart
import "package:angel3_websocket/io.dart";

// You can include these in a shared file and access on both client and server
class Car {
  final int? year;
  final String? brand, make;

  Car({this.year, this.brand, this.make});

  factory Car.fromMap(Map map) => Car(
      year: map["year"] as int?,
      brand: map["brand"] as String?,
      make: map["make"] as String?);

  Map<String, dynamic> toJson() => {"year": year, "brand": brand, "make": make};

  @override String toString() => "$year $brand $make";
}

void main() async {
  var app = WebSockets("ws://localhost:3000/ws");

  // Wait for WebSocket connection...
  await app.connect();

  // The data of a WebSocket service comes as events, and its methods return
  // `null`, so its type is nullable.
  var Cars = app.service<String, Car?>(
    "api/cars",
    deserializer: (x) => Car.fromMap(x as Map),
  );

  Cars.onCreated.listen((car) {
      // Deserialized into a car :)
      //
      // I just bought a new 2016 Toyota Camry!
      print("I just bought a new $car!");
  });

  // Happens asynchronously
  Cars.create(Car(year: 2016, brand: "Toyota", make: "Camry"));

  // Authenticate a WebSocket, if you were not already authenticated...
  app.authenticateViaJwt('<some-jwt>');
}
```

## Migrating from 9.x to 10.0.0

The breaking changes of each release are listed in the [CHANGELOG](CHANGELOG.md). Those of 10.0.0 that may need changes in an app:

* **No `dart:mirrors`**: `@ExposeWs` methods are found through the app's reflector. Give the app a `StaticReflector` of data from `angel3_container_generator`, or a `MirrorsReflector`; without one, register the handlers with `exposeWs` in `configureWs`. See [Adding Handlers within a Controller](#adding-handlers-within-a-controller).
* **Broadcast streams**: the streams of `AngelWebSocket`, `WebSocketContext`, the clients and their services do not keep events for later listeners. Listen before the event can come.
* **HTTP/2**: WebSockets over HTTP/2 are refused with `501 Not Implemented`; serve them over HTTP/1.1.
