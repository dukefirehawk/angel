import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_container/angel3_container.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_websocket/hooks.dart';
import 'package:angel3_websocket/io.dart' as c;
import 'package:angel3_websocket/server.dart';
import 'package:logging/logging.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/io.dart';

import 'controller/common.dart';

/// A server of WebSockets at `/ws`, for a test.
class Server {
  final Angel app;
  final AngelWebSocket sockets;
  final AngelHttp http;
  late final HttpServer server;

  Server(this.app, this.sockets) : http = AngelHttp(app, useZone: false);

  static Future<Server> start({
    Reflector reflector = const ThrowingReflector(),
    List<String> allowedOrigins = const [],
    List<String> allowedProtocols = const [],
    WebSocketResponseSerializer? serializer,
    bool allowAuth = true,
    AngelWebSocket Function(Angel app)? create,
    FutureOr<void> Function(Angel app, AngelWebSocket sockets)? configure,
  }) async {
    var app = Angel(reflector: reflector);
    var sockets =
        create?.call(app) ??
        AngelWebSocket(
          app,
          allowedOrigins: allowedOrigins,
          allowedProtocols: allowedProtocols,
          serializer: serializer,
          allowAuth: allowAuth,
        );
    await app.configure(sockets.configureServer);
    app.all('/ws', sockets.handleRequest);
    await configure?.call(app, sockets);
    var s = Server(app, sockets);
    s.server = await s.http.startServer();
    return s;
  }

  String get ws => 'ws://${server.address.address}:${server.port}/ws';

  Uri http_(String path) =>
      Uri.parse('http://${server.address.address}:${server.port}$path');

  Future<c.WebSockets> client({
    Duration reconnectInterval = const Duration(seconds: 10),
  }) async {
    var client = c.WebSockets(ws, reconnectInterval: reconnectInterval);
    await client.connect(timeout: const Duration(seconds: 5));
    return client;
  }

  Future<void> close() => http.close();
}

/// Counts the connections to [sockets].
class Connections {
  int count = 0;
  final _changes = StreamController<int>.broadcast();

  Connections(AngelWebSocket sockets) {
    sockets.onConnection.listen((_) => _changes.add(++count));
  }

  /// Completes once there have been [n] connections.
  Future<void> reach(int n) => count >= n
      ? Future.value()
      : _changes.stream
            .firstWhere((c) => c >= n)
            .timeout(const Duration(seconds: 5));
}

/// The next event of [name] of [client], or `null` after [timeout].
Future<c.WebSocketEvent?> next(
  c.WebSockets client,
  String name, {
  Duration timeout = const Duration(seconds: 3),
}) => client.on[name].first
    .then<c.WebSocketEvent?>((e) => e)
    .timeout(timeout, onTimeout: () => null);

void main() {
  test('enforceIp checks the IP address of the upgrade request', () async {
    var lan = (await NetworkInterface.list(type: InternetAddressType.IPv4))
        .expand((i) => i.addresses)
        .where((a) => !a.isLoopback)
        .firstOrNull;
    if (lan == null) {
      markTestSkipped('No network interface other than loopback.');
      return;
    }
    var auth = AngelAuth<Map<String, String>?>(
      jwtKey: 'key',
      serializer: (u) async => u!['name']!,
      deserializer: (id) async => {'name': id},
    );
    var app = Angel();
    var sockets = AngelWebSocket(app);
    await app.configure(sockets.configureServer);
    await app.configure(auth.configureServer);
    app.all('/ws', sockets.handleRequest);
    var http = AngelHttp(app, useZone: false);
    var server = await http.startServer(lan.address, 0);
    var client = c.WebSockets('ws://${lan.address}:${server.port}/ws');
    try {
      await client.connect(timeout: const Duration(seconds: 5));
      Future<String> signIn(String ip) {
        var result = Future.any([
          client.onAuthenticated.first.then((_) => 'authenticated'),
          client.onError.first.then((e) => e.message),
        ]).timeout(const Duration(seconds: 3));
        client.authenticateViaJwt(
          AuthToken(userId: 'foo', ipAddress: ip).serialize(auth.hmac),
        );
        return result;
      }

      expect(sockets.clients.single.ip, lan.address);
      expect(
        await signIn('127.0.0.1'),
        'JWT cannot be accessed from this IP address.',
      );
      expect(await signIn(lan.address), 'authenticated');
    } finally {
      await client.close();
      await http.close();
    }
  });

  group('authentication', () {
    late Server server;
    late AngelAuth<Map<String, String>?> auth;
    Map<String, String>? user = {'name': 'foo'};

    setUp(() async {
      auth = AngelAuth(
        jwtKey: 'key',
        serializer: (_) async => 'foo',
        deserializer: (id) async => id == 'foo' ? user : null,
        enforceIp: false,
      );
      server = await Server.start(
        configure: (app, _) => app.configure(auth.configureServer),
      );
    });

    tearDown(() => server.close());

    Future<String?> authenticate(AuthToken token) async {
      var client = await server.client();
      try {
        var error = client.onError.first.then((e) => e.message);
        var authenticated = client.onAuthenticated.first.then((_) => 'ok');
        client.authenticateViaJwt(token.serialize(auth.hmac));
        return await Future.any([error, authenticated]);
      } finally {
        await client.close();
      }
    }

    test('of a valid JWT', () async {
      expect(await authenticate(AuthToken(userId: 'foo')), 'ok');
    });

    test('registers a user of a Map as the user type of AngelAuth, whose '
        'role checks pass once the socket signs in', () async {
      var admin = AngelAuth<Map<String, String>?>(
        jwtKey: 'key',
        serializer: (_) async => 'foo',
        deserializer: (id) async => {'name': 'foo'},
        enforceIp: false,
        authoritiesOf: (user, token) => const Authorities(roles: {'admin'}),
      );
      var other = await Server.start(
        configure: (app, _) async {
          await app.configure(admin.configureServer);
          var secrets = app.use('/api/secrets', MapService()) as HookedService;
          secrets.beforeAll(restrictToRoles(['admin']));
          await secrets.create({'text': 'hidden'});
        },
      );
      var client = await other.client();
      try {
        var secrets = client.service('api/secrets');
        // Before it signs in: refused, which is stored of the socket.
        var refused = client.onError.first.then((e) => e.statusCode);
        await secrets.index();
        expect(await refused.timeout(const Duration(seconds: 3)), 401);

        var authenticated = client.onAuthenticated.first;
        client.authenticateViaJwt(
          AuthToken(userId: 'foo').serialize(admin.hmac),
        );
        await authenticated.timeout(const Duration(seconds: 3));
        var listed = next(client, 'api/secrets::indexed');
        await secrets.index();
        expect((await listed)?.data, [containsPair('text', 'hidden')]);
      } finally {
        await client.close();
        await other.close();
      }
    });

    group('of a socket signed in', () {
      late Server other;
      late AngelAuth<Map<String, String>?> admin;

      /// Whether finding a user fails, as of a database that is down.
      var lookupsFail = false;

      /// Users `foo` and `bar`, found after [delay], with the role `admin`,
      /// and a service that only admins may list.
      setUp(() async {
        lookupsFail = false;
        admin = AngelAuth<Map<String, String>?>(
          jwtKey: 'key',
          serializer: (u) async => u!['name']!,
          deserializer: (id) async {
            await Future.delayed(const Duration(milliseconds: 100));
            if (lookupsFail) throw StateError('The database is down.');
            return id == 'foo' || id == 'bar' ? {'name': id} : null;
          },
          enforceIp: false,
          authoritiesOf: (user, token) => const Authorities(roles: {'admin'}),
        );
        other = await Server.start(
          configure: (app, _) async {
            await app.configure(admin.configureServer);
            var secrets =
                app.use('/api/secrets', MapService()) as HookedService;
            secrets.beforeAll(restrictToRoles(['admin']));
            await secrets.create({'text': 'hidden'});
          },
        );
      });

      tearDown(() => other.close());

      String jwt(String id) => AuthToken(userId: id).serialize(admin.hmac);

      test(
        'an action sent right after authenticate runs as its user',
        () async {
          var client = await other.client();
          try {
            var errors = <int?>[];
            client.onError.listen((e) => errors.add(e.statusCode));
            var listed = next(client, 'api/secrets::indexed');
            client.authenticateViaJwt(jwt('foo'));
            // Not waiting for authenticated.
            await client.service('api/secrets').index();
            expect((await listed)?.data, [containsPair('text', 'hidden')]);
            expect(errors, isEmpty);
          } finally {
            await client.close();
          }
        },
      );

      String expiring(String id, int ms) =>
          AuthToken(userId: id, lifeSpan: ms).serialize(admin.hmac);

      /// The status codes of the errors of [client].
      List<int?> errorsOf(c.WebSockets client) {
        var errors = <int?>[];
        client.onError.listen((e) => errors.add(e.statusCode));
        return errors;
      }

      /// The authenticate actions [other] gets.
      List<WebSocketAction> signInsOf(Server other) {
        var signIns = <WebSocketAction>[];
        other.sockets.onAction
            .where((a) => a.eventName == 'authenticate')
            .listen(signIns.add);
        return signIns;
      }

      test('an action waits for each sign-in before it', () async {
        var client = await other.client();
        try {
          var errors = errorsOf(client);
          var listed = next(client, 'api/secrets::indexed');
          client.authenticateViaJwt(jwt('nobody'));
          client.authenticateViaJwt(jwt('foo'));
          await client.service('api/secrets').index();
          expect((await listed)?.data, [containsPair('text', 'hidden')]);
          // Of the first sign-in only.
          expect(errors, [401]);
        } finally {
          await client.close();
        }
      });

      test('an action after the JWT has expired is a 401', () async {
        var client = await other.client();
        try {
          var errors = errorsOf(client);
          var authenticated = client.onAuthenticated.first;
          client.authenticateViaJwt(expiring('foo', 1000));
          await authenticated.timeout(const Duration(seconds: 3));
          await Future.delayed(const Duration(milliseconds: 1200));
          var listed = next(client, 'api/secrets::indexed');
          await client.service('api/secrets').index();
          expect(await listed, isNull);
          expect(errors, [401]);

          // Until it signs in again as the same user.
          authenticated = client.onAuthenticated.first;
          client.authenticateViaJwt(jwt('foo'));
          await authenticated.timeout(const Duration(seconds: 3));
          listed = next(client, 'api/secrets::indexed');
          await client.service('api/secrets').index();
          expect((await listed)?.data, [containsPair('text', 'hidden')]);
          expect(errors, [401]);
        } finally {
          await client.close();
        }
      });

      test('logout signs the client out, of a new socket', () async {
        var connections = Connections(other.sockets);
        var client = await other.client(
          reconnectInterval: const Duration(milliseconds: 20),
        );
        try {
          var signIns = signInsOf(other);
          var authenticated = client.onAuthenticated.first;
          client.authenticateViaJwt(jwt('foo'));
          await authenticated.timeout(const Duration(seconds: 3));
          await client.logout();
          await connections.reach(2);
          expect(other.sockets.clients, hasLength(1));
          var errors = errorsOf(client);
          var listed = next(client, 'api/secrets::indexed');
          await client.service('api/secrets').index();
          expect(await listed, isNull);
          expect(errors, [401]);
          // Not signed in again.
          expect(signIns, hasLength(1));
        } finally {
          await client.close();
        }
      });

      test('a JWT the server refuses does not replace the last', () async {
        var connections = Connections(other.sockets);
        var client = await other.client(
          reconnectInterval: const Duration(milliseconds: 20),
        );
        try {
          var authenticated = client.onAuthenticated.first;
          client.authenticateViaJwt(jwt('foo'));
          await authenticated.timeout(const Duration(seconds: 3));
          var error = client.onError.first;
          client.authenticateViaJwt(jwt('nobody'));
          await error.timeout(const Duration(seconds: 3));

          authenticated = client.onAuthenticated.first;
          await other.sockets.clients.single.close();
          await connections.reach(2);
          var result = await authenticated.timeout(const Duration(seconds: 3));
          expect(result.data['name'], 'foo');
        } finally {
          await client.close();
        }
      });

      test('an expired JWT is not sent again on each reconnection', () async {
        var connections = Connections(other.sockets);
        var client = await other.client(
          reconnectInterval: const Duration(milliseconds: 20),
        );
        try {
          var signIns = signInsOf(other);
          var errors = errorsOf(client);
          var authenticated = client.onAuthenticated.first;
          client.authenticateViaJwt(expiring('foo', 1000));
          await authenticated.timeout(const Duration(seconds: 3));
          await Future.delayed(const Duration(milliseconds: 1200));

          // Sent once, and refused.
          var refused = client.onError.first;
          await other.sockets.clients.single.close();
          await connections.reach(2);
          await refused.timeout(const Duration(seconds: 3));
          // Not again.
          await other.sockets.clients.single.close();
          await connections.reach(3);
          await Future.delayed(const Duration(milliseconds: 300));
          expect(signIns, hasLength(2));
          expect(errors, [401]);
        } finally {
          await client.close();
        }
      });

      test('a client of jwtOnConnect signs in as it connects', () async {
        var client = _SignsInOnConnect(other.ws)..authToken = jwt('foo');
        try {
          var authenticated = client.onAuthenticated.first;
          var listed = next(client, 'api/secrets::indexed');
          await client.connect(timeout: const Duration(seconds: 5));
          await client.service('api/secrets').index();
          expect((await listed)?.data, [containsPair('text', 'hidden')]);
          var result = await authenticated.timeout(const Duration(seconds: 3));
          expect(result.data['name'], 'foo');
        } finally {
          await client.close();
        }
      });

      test('a socket closed while it signs in logs no error', () async {
        var severe = <String>[];
        other.app.logger.onRecord
            .where((r) => r.level >= Level.SEVERE)
            .listen((r) => severe.add(r.message));
        var client = await other.client();
        var gone = other.sockets.onDisconnection.first;
        client.authenticateViaJwt(jwt('foo'));
        // Before the user is found, in 100 ms.
        await Future.delayed(const Duration(milliseconds: 20));
        await client.close();
        await gone.timeout(const Duration(seconds: 3));
        await Future.delayed(const Duration(milliseconds: 200));
        expect(severe, isEmpty);
      });

      test(
        'an expired JWT is refused before the handlers of actions',
        () async {
          var whoami = <String>[];
          other.sockets.onConnection.listen(
            (s) => s.on['whoami'].listen((_) {
              var container = s.request.container!;
              whoami.add(container.make<Map<String, String>?>()?['name'] ?? '');
            }),
          );
          var client = await other.client();
          try {
            var errors = errorsOf(client);
            var authenticated = client.onAuthenticated.first;
            client.authenticateViaJwt(expiring('foo', 1000));
            await authenticated.timeout(const Duration(seconds: 3));
            await Future.delayed(const Duration(milliseconds: 1200));
            var refused = client.onError.first;
            client.sendAction(WebSocketAction(eventName: 'whoami'));
            await refused.timeout(const Duration(seconds: 3));
            expect(errors, [401]);
            expect(whoami, isEmpty);

            // Until it signs in again as the same user.
            authenticated = client.onAuthenticated.first;
            client.authenticateViaJwt(jwt('foo'));
            await authenticated.timeout(const Duration(seconds: 3));
            client.sendAction(WebSocketAction(eventName: 'whoami'));
            await Future.delayed(const Duration(milliseconds: 200));
            expect(whoami, ['foo']);
            expect(errors, [401]);
          } finally {
            await client.close();
          }
        },
      );

      test('an error before the answer of a sign-in keeps the JWT', () async {
        var connections = Connections(other.sockets);
        var client = await other.client(
          reconnectInterval: const Duration(milliseconds: 20),
        );
        try {
          var signIns = signInsOf(other);
          var authenticated = client.onAuthenticated.first;
          client.authenticateViaJwt(jwt('foo'));
          await authenticated.timeout(const Duration(seconds: 3));
          // As of an onConnect that fails.
          other.sockets.onConnection.listen(
            (s) => s.sendError(AngelHttpException.badRequest()),
          );

          authenticated = client.onAuthenticated.first;
          await other.sockets.clients.single.close();
          await connections.reach(2);
          await authenticated.timeout(const Duration(seconds: 3));
          authenticated = client.onAuthenticated.first;
          await other.sockets.clients.single.close();
          await connections.reach(3);
          await authenticated.timeout(const Duration(seconds: 3));
          expect(signIns, hasLength(3));
        } finally {
          await client.close();
        }
      });

      test('a sign-in that fails, but not with a 401, keeps the JWT', () async {
        var connections = Connections(other.sockets);
        var client = await other.client(
          reconnectInterval: const Duration(milliseconds: 20),
        );
        try {
          var authenticated = client.onAuthenticated.first;
          client.authenticateViaJwt(jwt('foo'));
          await authenticated.timeout(const Duration(seconds: 3));

          lookupsFail = true;
          var failed = client.onError.first;
          await other.sockets.clients.single.close();
          await connections.reach(2);
          expect(
            (await failed.timeout(const Duration(seconds: 3))).statusCode,
            500,
          );

          lookupsFail = false;
          authenticated = client.onAuthenticated.first;
          await other.sockets.clients.single.close();
          await connections.reach(3);
          var result = await authenticated.timeout(const Duration(seconds: 3));
          expect(result.data['name'], 'foo');
        } finally {
          await client.close();
        }
      });

      /// The name of the event that answers an `index` of the secrets over
      /// [socket], with what it sends: `api/secrets::indexed`, or `error`.
      Future<String?> indexOver(WebSocket socket) async {
        var reply = socket.first;
        socket.add(json.encode({'eventName': 'api/secrets::index'}));
        var event = json.decode(
          await reply.timeout(const Duration(seconds: 3)) as String,
        );
        return (event as Map)['eventName'] as String?;
      }

      test('the JWT of the upgrade request signs the socket in', () async {
        var client = c.WebSockets(other.ws)..authToken = jwt('foo');
        await client.connect(timeout: const Duration(seconds: 5));
        try {
          var errors = errorsOf(client);
          var listed = next(client, 'api/secrets::indexed');
          await client.service('api/secrets').index();
          expect((await listed)?.data, [containsPair('text', 'hidden')]);
          expect(errors, isEmpty);
        } finally {
          await client.close();
        }
      });

      test('an expired JWT of the upgrade request leaves it signed out, '
          'and one that expires later is refused then', () async {
        var stale = c.WebSockets(other.ws)
          ..authToken = AuthToken(
            userId: 'foo',
            lifeSpan: 1000,
            issuedAt: DateTime.now().subtract(const Duration(hours: 1)),
          ).serialize(admin.hmac);
        var later = c.WebSockets(other.ws)..authToken = expiring('foo', 1000);
        await stale.connect(timeout: const Duration(seconds: 5));
        await later.connect(timeout: const Duration(seconds: 5));
        try {
          var staleErrors = errorsOf(stale);
          await stale.service('api/secrets').index();
          await stale.onError.first.timeout(const Duration(seconds: 3));
          expect(staleErrors, [401]);

          var errors = errorsOf(later);
          var listed = next(later, 'api/secrets::indexed');
          await later.service('api/secrets').index();
          expect(await listed, isNotNull);
          await Future.delayed(const Duration(milliseconds: 1200));
          await later.service('api/secrets').index();
          await later.onError.first.timeout(const Duration(seconds: 3));
          expect(errors, [401]);
        } finally {
          await stale.close();
          await later.close();
        }
      });

      test('the token cookie signs the socket in only if allowedOrigins '
          'is set', () async {
        var strict = await Server.start(
          allowedOrigins: ['https://example.com'],
          configure: (app, _) async {
            await app.configure(admin.configureServer);
            var secrets =
                app.use('/api/secrets', MapService()) as HookedService;
            secrets.beforeAll(restrictToRoles(['admin']));
            await secrets.create({'text': 'hidden'});
          },
        );
        var headers = {
          'cookie': 'token=${jwt('foo')}',
          'origin': 'https://example.com',
        };
        var open = await WebSocket.connect(other.ws, headers: headers);
        var restricted = await WebSocket.connect(strict.ws, headers: headers);
        try {
          expect(await indexOver(open), 'error');
          expect(await indexOver(restricted), 'api/secrets::indexed');
        } finally {
          await open.close();
          await restricted.close();
          await strict.close();
        }
      });

      test('a query token signs it in when the cookie cannot', () async {
        var query = AngelAuth<Map<String, String>?>(
          jwtKey: 'key',
          serializer: (u) async => u!['name']!,
          deserializer: (id) async => {'name': id},
          enforceIp: false,
          allowTokenInQuery: true,
          authoritiesOf: (user, token) => const Authorities(roles: {'admin'}),
        );
        var server = await Server.start(
          configure: (app, _) async {
            await app.configure(query.configureServer);
            var secrets =
                app.use('/api/secrets', MapService()) as HookedService;
            secrets.beforeAll(restrictToRoles(['admin']));
            await secrets.create({'text': 'hidden'});
          },
        );
        var token = AuthToken(userId: 'foo').serialize(query.hmac);
        var expired = AuthToken(
          userId: 'foo',
          lifeSpan: 1000,
          issuedAt: DateTime.now().subtract(const Duration(hours: 1)),
        ).serialize(query.hmac);
        var socket = await WebSocket.connect(
          '${server.ws}?token=$token',
          headers: {'cookie': 'token=$token'},
        );
        // Not of the cookie, once the query's JWT is refused, as a check
        // asks AngelAuth for the user of the request.
        var refused = await WebSocket.connect(
          '${server.ws}?token=$expired',
          headers: {'cookie': 'token=$token'},
        );
        try {
          expect(await indexOver(socket), 'api/secrets::indexed');
          expect(await indexOver(refused), 'error');
        } finally {
          await socket.close();
          await refused.close();
          await server.close();
        }
      });

      test('the ip of a socket constructed with one is checked', () async {
        var strict = AngelAuth<Map<String, String>?>(
          jwtKey: 'key',
          serializer: (u) async => u!['name']!,
          deserializer: (id) async => {'name': id},
        );
        var server = await Server.start(
          create: _OwnSockets.new,
          configure: (app, _) => app.configure(strict.configureServer),
        );
        var client = await server.client();
        try {
          var authenticated = client.onAuthenticated.first;
          client.authenticateViaJwt(
            AuthToken(
              userId: 'foo',
              ipAddress: '203.0.113.5',
            ).serialize(strict.hmac),
          );
          await authenticated.timeout(const Duration(seconds: 3));
          expect(server.sockets.clients.single.ip, '203.0.113.5');
        } finally {
          await client.close();
          await server.close();
        }
      });

      test('a JWT of the same user signs it in again', () async {
        var client = await other.client();
        try {
          var errors = <String?>[];
          client.onError.listen((e) => errors.add(e.message));
          var twice = client.onAuthenticated.take(2).toList();
          client.authenticateViaJwt(jwt('foo'));
          client.authenticateViaJwt(jwt('foo'));
          var results = await twice.timeout(const Duration(seconds: 3));
          expect(results.map((r) => r.data['name']), ['foo', 'foo']);
          expect(errors, isEmpty);
        } finally {
          await client.close();
        }
      });

      test('a JWT of another user is a 409, not a 500', () async {
        var client = await other.client();
        try {
          var authenticated = client.onAuthenticated.first;
          client.authenticateViaJwt(jwt('foo'));
          await authenticated.timeout(const Duration(seconds: 3));
          var error = client.onError.first;
          client.authenticateViaJwt(jwt('bar'));
          expect(
            (await error.timeout(const Duration(seconds: 3))).statusCode,
            409,
          );
        } finally {
          await client.close();
        }
      });

      test('the client signs in again once it reconnects', () async {
        var connections = Connections(other.sockets);
        var client = await other.client(
          reconnectInterval: const Duration(milliseconds: 20),
        );
        try {
          var twice = client.onAuthenticated.take(2).toList();
          client.authenticateViaJwt(jwt('foo'));
          await connections.reach(1);
          await client.onAuthenticated.first.timeout(
            const Duration(seconds: 3),
          );
          await other.sockets.clients.single.close();
          await connections.reach(2);
          await twice.timeout(const Duration(seconds: 3));
          // And its actions run as its user.
          var listed = next(client, 'api/secrets::indexed');
          await client.service('api/secrets').index();
          expect((await listed)?.data, [containsPair('text', 'hidden')]);
        } finally {
          await client.close();
        }
      });
    });

    test('refuses an expired JWT', () async {
      var expired = AuthToken(
        userId: 'foo',
        lifeSpan: 1000,
        issuedAt: DateTime.now().subtract(const Duration(hours: 1)),
      );
      expect(await authenticate(expired), 'Expired JWT.');
    });

    test('refuses a JWT of another IP address, if enforceIp', () async {
      var strict = AngelAuth<Map<String, String>?>(
        jwtKey: 'key',
        serializer: (_) async => 'foo',
        deserializer: (id) async => user,
      );
      var other = await Server.start(
        configure: (app, _) => app.configure(strict.configureServer),
      );
      var client = await other.client();
      try {
        var error = client.onError.first.then((e) => e.message);
        client.authenticateViaJwt(
          AuthToken(
            userId: 'foo',
            ipAddress: '203.0.113.9',
          ).serialize(strict.hmac),
        );
        expect(
          await error.timeout(const Duration(seconds: 3)),
          'JWT cannot be accessed from this IP address.',
        );
      } finally {
        await client.close();
        await other.close();
      }
    });

    test('is refused, as such, when allowAuth is false', () async {
      var other = await Server.start(
        allowAuth: false,
        configure: (app, _) => app.configure(auth.configureServer),
      );
      var client = await other.client();
      try {
        var error = client.onError.first.then((e) => e.message);
        client.authenticateViaJwt(
          AuthToken(userId: 'foo').serialize(auth.hmac),
        );
        expect(
          await error.timeout(const Duration(seconds: 3)),
          'Authentication over WebSockets is disabled.',
        );
      } finally {
        await client.close();
        await other.close();
      }
    });

    test('refuses a JWT of a user that does not exist', () async {
      expect(
        await authenticate(AuthToken(userId: 'gone')),
        'The user of the JWT does not exist.',
      );
    });
  });

  group('the origin and protocol', () {
    late Server server;

    setUp(() async {
      server = await Server.start(
        allowedOrigins: ['http://ok.example'],
        allowedProtocols: ['chat'],
      );
    });

    tearDown(() => server.close());

    Future<WebSocket> connect({
      String origin = 'http://ok.example',
      List<String>? protocols,
    }) => WebSocket.connect(
      server.ws,
      headers: {'origin': origin},
      protocols: protocols,
    );

    test('of an allowed origin connects', () async {
      var socket = await connect();
      await socket.close();
    });

    test('of another origin is refused before the upgrade', () async {
      await expectLater(
        connect(origin: 'http://evil.example'),
        throwsA(isA<WebSocketException>()),
      );
      expect(server.sockets.clients, isEmpty);
    });

    test('of protocols none of which is allowed is refused', () async {
      await expectLater(
        connect(protocols: ['other']),
        throwsA(isA<WebSocketException>()),
      );
    });

    test('of protocols is the first that is allowed', () async {
      var socket = await connect(protocols: ['other', 'chat']);
      expect(socket.protocol, 'chat');
      await socket.close();
    });
  });

  group('controllers', () {
    late Server server;
    late c.WebSockets client;

    setUp(() async {
      server = await Server.start(
        reflector: StaticReflector.combine([commonReflection]),
        configure: (app, sockets) async {
          await app.configure(GameController(sockets).configureServer);
          await app.configure(SubGameController(sockets).configureServer);
          await app.configure(PingController(sockets).configureServer);
        },
      );
      client = await server.client();
    });

    tearDown(() async {
      await client.close();
      await server.close();
    });

    test('@ExposeWs methods and hooks are no HTTP routes', () async {
      var http = HttpClient();
      try {
        for (var path in [
          '/game/search',
          '/sub/search',
          '/ping/configure_ws',
        ]) {
          var rs = await (await http.getUrl(server.http_(path))).close();
          await rs.drain<void>();
          expect(rs.statusCode, 404, reason: path);
        }
      } finally {
        http.close();
      }
    });

    test('of more than one, each handles its actions', () async {
      var searched = client.on['searched'].take(2).toList();
      var pong = next(client, 'pong');
      client
        ..sendAction(c.WebSocketAction(eventName: 'search'))
        ..sendAction(c.WebSocketAction(eventName: 'ping'));
      // Of GameController, and of SubGameController, which inherits it.
      expect(
        (await searched.timeout(const Duration(seconds: 3))).map((e) => e.data),
        everyElement(johnVsBob.toJson()),
      );
      expect((await pong)?.data, {'ok': true});
    });
  });

  group('services', () {
    late Server server;
    late c.WebSockets client;
    late HookedService todos;

    setUp(() async {
      server = await Server.start(
        configure: (app, _) {
          todos = app.use('/api/todos', MapService());
          todos.before([
            HookedServiceEvent.created,
          ], doNotBroadcast(Providers.rest));
        },
      );
      client = await server.client();
    });

    tearDown(() async {
      await client.close();
      await server.close();
    });

    test('doNotBroadcast blocks only the providers it is given', () async {
      var created = next(client, 'api/todos::created');
      await client.service('api/todos').create({'text': 'ws'});
      expect((await created)?.data, containsPair('text', 'ws'));

      created = next(client, 'api/todos::created');
      await todos.create({'text': 'rest'}, {'provider': Providers.rest});
      expect(await created, isNull);
    });

    test('the events of all events keep their names', () async {
      var all = client.onAllEvents.first;
      await client.service('api/todos').create({'text': 'a'});
      expect((await all).eventName, 'api/todos::created');
    });

    test('a deserializer is used by the dart:io client', () async {
      var service = client.service<String, Todo?>(
        'api/todos',
        deserializer: (x) => Todo(text: (x as Map)['text'] as String?),
      );
      var created = service.onCreated.first;
      await client.service('api/todos').create({'text': 'typed'});
      expect(await created, isA<Todo>().having((t) => t.text, 'text', 'typed'));
    });

    test('a service of a closed client is closed', () async {
      var other = await server.client();
      var service = other.service('api/todos');
      var done = service.onCreated.toList();
      await other.close();
      expect(await done.timeout(const Duration(seconds: 3)), isEmpty);
    });
  });

  test('a service of a type that is not nullable is refused', () async {
    var server = await Server.start();
    var client = await server.client();
    try {
      expect(
        () => client.service<String, Todo>('api/todos'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('service<String, Todo?>'),
          ),
        ),
      );
    } finally {
      await client.close();
      await server.close();
    }
  });

  group('the client', () {
    late Server server;

    setUp(() async => server = await Server.start());
    tearDown(() => server.close());

    test('sends the actions given before it connects', () async {
      var actions = server.sockets.onAction.first;
      var client = c.WebSockets(server.ws);
      client.sendAction(c.WebSocketAction(eventName: 'early'));
      await client.connect();
      expect(
        (await actions.timeout(const Duration(seconds: 3))).eventName,
        'early',
      );
      await client.close();
    });

    const interval = Duration(milliseconds: 20);

    test('does not reconnect once closed', () async {
      var connections = Connections(server.sockets);
      var client = await server.client(reconnectInterval: interval);
      await connections.reach(1);
      await client.close();
      // Of many intervals, in which it would have reconnected.
      await Future.delayed(interval * 10);
      expect(connections.count, 1);
    });

    test('reconnects once when the server closes it', () async {
      var connections = Connections(server.sockets);
      var client = await server.client(reconnectInterval: interval);
      await connections.reach(1);
      await server.sockets.clients.single.close();
      await connections.reach(2);
      // And no more, of the attempts that would overlap.
      await Future.delayed(interval * 10);
      expect(connections.count, 2);
      expect(server.sockets.clients, hasLength(1));
      await client.close();
    });

    test('connect of a connected client is its socket', () async {
      var connections = Connections(server.sockets);
      var client = await server.client();
      var socket = client.socket;
      expect(await client.connect(), same(socket));
      await connections.reach(1);
      expect(server.sockets.clients, hasLength(1));
      await client.close();
    });

    test('a timeout throws a TimeoutException', () async {
      var client = c.WebSockets('ws://10.255.255.1:1/ws');
      await expectLater(
        client.connect(timeout: const Duration(milliseconds: 100)),
        throwsA(isA<TimeoutException>()),
      );
      await client.close();
    });
  });

  group('the server', () {
    late Server server;

    tearDown(() => server.close());

    group('a broadcast', () {
      late HookedService todos;

      setUp(() async {
        server = await Server.start(
          configure: (app, _) {
            todos = app.use('/api/todos', MapService()) as HookedService;
          },
        );
      });

      test('that cannot be encoded is logged, and fails no call', () async {
        var client = await server.client();
        try {
          var warnings = <String>[];
          server.app.logger.onRecord
              .where((r) => r.level == Level.WARNING)
              .listen((r) => warnings.add(r.message));
          var created = next(
            client,
            'api/todos::created',
            timeout: const Duration(milliseconds: 500),
          );
          // json.encode cannot encode a DateTime.
          var record = await todos.create({'at': DateTime(2026)});
          expect(record, containsPair('at', DateTime(2026)));
          expect(await created, isNull);
          expect(warnings, [contains('api/todos::created')]);

          // And the next is sent.
          created = next(client, 'api/todos::created');
          await todos.create({'text': 'x'});
          expect((await created)?.data, containsPair('text', 'x'));
        } finally {
          await client.close();
        }
      });

      test('with a filter is not given to the other nodes', () async {
        var link = StreamChannelController<WebSocketEvent>();
        Future<Server> node(StreamChannel<WebSocketEvent> channel) =>
            Server.start(
              create: (app) =>
                  AngelWebSocket(app, synchronizationChannel: channel),
              configure: (app, _) {
                var private =
                    app.use('/api/private', MapService()) as HookedService;
                private.configuration['ws:filter'] = (
                  HookedServiceEvent e,
                  WebSocketContext socket,
                ) => false;
                app.use('/api/public', MapService());
              },
            );
        var a = await node(link.local);
        var b = await node(link.foreign);
        var client = await b.client();
        try {
          var private = next(
            client,
            'api/private::created',
            timeout: const Duration(milliseconds: 500),
          );
          var public = next(client, 'api/public::created');
          await a.app.findService('api/private')!.create({'text': 'private'});
          await a.app.findService('api/public')!.create({'text': 'public'});
          expect(await private, isNull);
          // Of a service without a filter, still.
          expect((await public)?.data, containsPair('text', 'public'));
        } finally {
          await client.close();
          await a.close();
          await b.close();
        }
      });

      test('filter of the service app.use returns applies', () async {
        var client = await server.client();
        try {
          todos.configuration['ws:filter'] = (
            HookedServiceEvent e,
            WebSocketContext socket,
          ) => false;
          var created = next(
            client,
            'api/todos::created',
            timeout: const Duration(milliseconds: 500),
          );
          await todos.create({'text': 'private'});
          expect(await created, isNull);
        } finally {
          await client.close();
        }
      });

      test(
        'filter that fails leaves out its socket, not the call or the others',
        () async {
          var a = await server.client();
          var b = await server.client();
          try {
            var failing = server.sockets.clients.first;
            var toA = next(
              a,
              'api/todos::created',
              timeout: const Duration(milliseconds: 500),
            );
            var toB = next(
              b,
              'api/todos::created',
              timeout: const Duration(milliseconds: 500),
            );
            await todos.create(
              {'text': 'x'},
              {
                'ws:filter': (HookedServiceEvent e, WebSocketContext socket) {
                  if (identical(socket, failing)) throw StateError('No user.');
                  return true;
                },
              },
            );
            var events = [await toA, await toB];
            expect(events.where((e) => e != null), hasLength(1));
          } finally {
            await a.close();
            await b.close();
          }
        },
      );
    });

    test('forgets a socket that does not answer its close', () async {
      server = await Server.start(create: _Unanswered.new);
      var client = await server.client();
      try {
        expect(server.sockets.clients, hasLength(1));
        var gone = server.sockets.onDisconnection.first;
        await server.close();
        await gone.timeout(const Duration(seconds: 3));
        expect(server.sockets.clients, isEmpty);
      } finally {
        await client.close();
      }
    });

    test(
      'keeps the request of a socket open until the socket closes',
      () async {
        server = await Server.start();
        var hooks = <String>[];
        var seen = Completer<String?>();
        server.sockets.onConnection.listen((socket) {
          socket.request.shutdownHooks.add(() => hooks.add('ran'));
          // After the upgrade, which the framework no longer closes it after.
          Timer(const Duration(milliseconds: 50), () {
            seen.complete(socket.request.headers?.value('x-test'));
          });
        });
        var gone = server.sockets.onDisconnection.first;
        var socket = await WebSocket.connect(
          server.ws,
          headers: {'x-test': 'still here'},
        );
        expect(
          await seen.future.timeout(const Duration(seconds: 3)),
          'still here',
        );
        expect(hooks, isEmpty);
        await socket.close();
        await gone.timeout(const Duration(seconds: 3));
        await Future.delayed(const Duration(milliseconds: 50));
        expect(hooks, ['ran']);
      },
    );

    test('closes its sockets as the app shuts down', () async {
      server = await Server.start();
      var client = c.WebSockets(server.ws, reconnectOnClose: false);
      var socket = (await client.connect(timeout: const Duration(seconds: 5)))!;
      try {
        await server.close();
        await socket.sink.done.timeout(const Duration(seconds: 3));
        expect(socket.closeCode, 1000);
        expect(socket.closeReason, 'The server is shutting down.');
        expect(server.sockets.clients, isEmpty);
      } finally {
        await client.close();
      }
    });

    test('fires onClose of a socket the client closes', () async {
      server = await Server.start();
      var closed = server.sockets.onConnection.first.then(
        (socket) => socket.onClose.first,
      );
      var client = await server.client();
      await client.close();
      await closed.timeout(const Duration(seconds: 3));
      await Future.delayed(const Duration(milliseconds: 50));
      expect(server.sockets.clients, isEmpty);
    });

    test('handles the actions that come during an onConnect', () async {
      server = await Server.start(
        configure: (app, sockets) =>
            app.configure(SlowController(sockets).configureServer),
      );
      var client = c.WebSockets(server.ws);
      var pong = next(client, 'pong');
      // Sent once it connects, while onConnect runs.
      client.sendAction(c.WebSocketAction(eventName: 'ping'));
      await client.connect();
      expect((await pong)?.data, 1);
      await client.close();
    });

    test('ignores the data of a socket that has closed', () async {
      server = await Server.start();
      var severe = <String>[];
      server.app.logger.onRecord
          .where((r) => r.level >= Level.SEVERE)
          .listen((r) => severe.add(r.message));
      var socket = server.sockets.onConnection.first;
      var client = await server.client();
      var context = await socket.timeout(const Duration(seconds: 3));
      await context.close();
      await server.sockets.handleData(context, '{"eventName": "late"}');
      expect(severe, isEmpty);
      await client.close();
    });

    test('warns when socket.on cannot take the data of an action', () async {
      server = await Server.start();
      var warnings = <String>[];
      server.app.logger.onRecord
          .where((r) => r.level == Level.WARNING)
          .listen((r) => warnings.add(r.message));
      var socket = server.sockets.onConnection.first;
      var client = await server.client();
      var context = await socket.timeout(const Duration(seconds: 3));
      var actions = [];
      var onEcho = [];
      context.onAction.listen((a) => actions.add(a.data));
      context.on['echo'].listen(onEcho.add);

      await server.sockets.handleData(
        context,
        '{"eventName": "echo", "data": "Hello"}',
      );
      expect(actions, ['Hello']);
      expect(onEcho, isEmpty);
      expect(warnings.single, contains('socket.on["echo"]'));

      await server.sockets.handleData(
        context,
        '{"eventName": "echo", "data": {"text": "Hello"}}',
      );
      expect(onEcho, [
        {'text': 'Hello'},
      ]);
      expect(warnings, hasLength(1));
      await client.close();
    });

    test('sends the result of a service that does not broadcast', () async {
      server = await Server.start(create: (app) => _Unwired(app));
      server.app.use('/api/todos', MapService());
      var client = await server.client();
      var created = next(client, 'api/todos::created');
      await client.service('api/todos').create({'text': 'mine'});
      expect((await created)?.data, containsPair('text', 'mine'));
      await client.close();
    });

    test('batchEvent goes on when a client leaves in a filter', () async {
      server = await Server.start();
      var connections = Connections(server.sockets);
      var a = await server.client(), b = await server.client();
      await connections.reach(2);
      var leaving = server.sockets.clients.first;
      var got = next(b, 'news');
      await server.sockets.batchEvent(
        c.WebSocketEvent(eventName: 'news', data: 1),
        filter: (socket) async {
          if (identical(socket, leaving)) await socket.close();
          await Future.delayed(const Duration(milliseconds: 20));
          return true;
        },
      );
      expect((await got)?.data, 1);
      await a.close();
      await b.close();
    });

    test('sends with its serializer', () async {
      server = await Server.start(
        serializer: (data) => json.encode({...data as Map, 'by': 'serializer'}),
        configure: (app, sockets) =>
            sockets.onConnection.listen((socket) => socket.send('hello', 1)),
      );
      var client = c.WebSockets(server.ws);
      var data = client.onData.first;
      await client.connect();
      expect(
        json.decode(await data.timeout(const Duration(seconds: 3)) as String),
        containsPair('by', 'serializer'),
      );
      await client.close();
    });

    test('takes the data of a custom event that is not a map', () async {
      server = await Server.start();
      var errors = <Object?>[];
      var client = await server.client();
      client.onError.listen(errors.add);
      var got = server.sockets.onAction.first;
      client.sendAction(c.WebSocketAction(eventName: 'custom', data: [1, 2]));
      expect((await got.timeout(const Duration(seconds: 3))).data, [1, 2]);
      await Future.delayed(const Duration(milliseconds: 100));
      expect(errors, isEmpty);
      await client.close();
    });
  });

  test('an action without an id or event name has none', () {
    var action = c.WebSocketAction.fromJson({'data': 1, 'params': 'x'});
    expect(action.id, isNull);
    expect(action.eventName, isNull);
    expect(action.params, isEmpty);
  });
}

class Todo {
  final String? text;

  Todo({this.text});
}

/// An [AngelWebSocket] that broadcasts the events of no service.
class _Unwired extends AngelWebSocket {
  _Unwired(super.app);

  @override
  void wireAllServices(Angel app) {}
}

/// A controller whose [onConnect] takes a while.
class SlowController extends WebSocketController {
  SlowController(super.ws);

  @override
  Future<void> onConnect(WebSocketContext socket) =>
      Future.delayed(const Duration(milliseconds: 200));

  @override
  void configureWs() {
    exposeWs('ping', (action, socket) => socket.send('pong', 1));
  }
}

/// A client that signs in with [authToken] as it connects, as the browser's
/// does.
class _SignsInOnConnect extends c.WebSockets {
  _SignsInOnConnect(super.baseUrl);

  @override
  String? get jwtOnConnect => super.jwtOnConnect ?? authToken;
}

/// Sockets that it constructs itself, of the client at `203.0.113.5`.
class _OwnSockets extends AngelWebSocket {
  _OwnSockets(super.app);

  @override
  Future<bool> handleRequest(RequestContext req, ResponseContext res) async {
    var raw = (req as HttpRequestContext).rawRequest!;
    (res as HttpResponseContext).detach();
    var ws = await WebSocketTransformer.upgrade(raw);
    var socket = WebSocketContext(
      IOWebSocketChannel(ws),
      req,
      res,
      ip: '203.0.113.5',
    );
    scheduleMicrotask(() => handleClient(socket));
    return false;
  }
}

/// Sockets whose close is never answered, waited for at most 200 ms.
class _Unanswered extends AngelWebSocket {
  _Unanswered(super.app)
    : super(closeTimeout: const Duration(milliseconds: 200));

  @override
  Future<bool> handleRequest(RequestContext req, ResponseContext res) async {
    var raw = (req as HttpRequestContext).rawRequest!;
    var ip = req.ip;
    (res as HttpResponseContext).detach();
    var ws = await WebSocketTransformer.upgrade(raw);
    var channel = IOWebSocketChannel(ws).changeSink(_UnansweredSink.new);
    var socket = WebSocketContext(channel, req, res, ip: ip);
    scheduleMicrotask(() => handleClient(socket));
    return false;
  }
}

/// A sink whose [close] never completes, as of a client that does not
/// answer it.
class _UnansweredSink implements StreamSink<dynamic> {
  final StreamSink<dynamic> _inner;

  _UnansweredSink(this._inner);

  @override
  void add(dynamic event) => _inner.add(event);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);

  @override
  Future addStream(Stream<dynamic> stream) => _inner.addStream(stream);

  @override
  Future close() => Completer<void>().future;

  @override
  Future get done => _inner.done;
}
