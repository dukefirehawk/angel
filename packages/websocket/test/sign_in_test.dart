import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_websocket/io.dart' as c;
import 'package:angel3_websocket/server.dart';
import 'package:test/test.dart';

class User {
  final String id;
  User(this.id);

  Map<String, dynamic> toJson() => {'id': id};
}

/// What the deserializer gives, which is also registered as its own type.
class Member extends User {
  Member(super.id);
}

/// A client that signs each socket in with [expired], and not as it is upgraded.
class LateClient extends c.WebSockets {
  final String expired;
  LateClient(super.baseUrl, this.expired)
    : super(reconnectInterval: const Duration(milliseconds: 20));

  @override
  String? get jwtOnConnect => expired;

  @override
  String? get jwtOnUpgrade => null;
}

void main() {
  signIns<User>('typed');
  signIns<dynamic>('untyped');
}

/// The user of a socket, of a typed and an untyped [AngelAuth].
void signIns<U>(String kind) => group('$kind:', () {
  late Angel app;
  late AngelAuth<U> auth;
  late AngelHttp http;
  late Uri url;
  late AngelWebSocket sockets;

  var isDown = false;

  /// What the deserializer waits for, if anything, as a slow database.
  Future<void>? slow;

  /// The user that the deserializer gives each time, as from a cache.
  Member? cached;

  setUp(() async {
    isDown = false;
    slow = null;
    cached = null;
    app = Angel();
    auth = AngelAuth<U>(
      jwtKey: 'key',
      serializer: (user) => (user as User).id,
      deserializer: (id) {
        if (isDown) throw AngelHttpException.unavailable();
        var user = (cached?.id == id ? cached : Member(id)) as U;
        return slow?.then((_) => user) ?? user;
      },
      authoritiesOf: (user, token) => Authorities(roles: {(user as User).id}),
      enforceIp: false,
    );
    sockets = AngelWebSocket(app);
    http = AngelHttp(app, useZone: false);
  });

  tearDown(() => http.close());

  String jwtOf(String id, {num lifeSpan = -1}) =>
      AuthToken(userId: id, lifeSpan: lifeSpan).serialize(auth.hmac);

  AuthToken tokenOf(String id, {num lifeSpan = -1}) =>
      AuthToken(userId: id, lifeSpan: lifeSpan);

  /// Whether [socket] is closed about when a short JWT of these tests expires.
  Future<bool> closes(WebSocketContext socket) => socket.onClose.first
      .then((_) => true)
      .timeout(const Duration(milliseconds: 1200), onTimeout: () => false);

  Future<void> start([List<RequestHandler> before = const []]) async {
    await app.configure(auth.configureServer);
    await app.configure(sockets.configureServer);
    app.all('/ws', sockets.handleRequest, middleware: before);
    var server = await http.startServer();
    url = Uri.parse('ws://${server.address.address}:${server.port}/ws');
  }

  /// Connects, and gives the socket of the server, and what signs it in as a
  /// user: the name of the event it is answered, or the status of its error.
  Future<(WebSocketContext, Future<Object?> Function(String))> connect([
    Map<String, String> headers = const {},
  ]) async {
    var connected = sockets.onConnection.first;
    var client = await WebSocket.connect('$url', headers: headers);
    addTearDown(client.close);
    var events = client
        .map((data) => json.decode(data as String) as Map)
        .asBroadcastStream();
    return (
      await connected,
      (String id) async {
        var answer = events.first.timeout(const Duration(seconds: 3));
        client.add(
          json.encode({
            'eventName': 'authenticate',
            'params': {
              'query': {'jwt': jwtOf(id)},
            },
          }),
        );
        var event = await answer;
        return event['eventName'] == 'error'
            ? event['data']['status_code']
            : event['eventName'];
      },
    );
  }

  /// The status that an upgrade request of these very [headers] is answered:
  /// a client of `dart:io` sends only one header of a name.
  Future<int> upgrade(List<(String, String)> headers) async {
    var socket = await Socket.connect(url.host, url.port);
    socket.write(
      [
        'GET ${url.path} HTTP/1.1',
        'Host: ${url.authority}',
        'Connection: Upgrade',
        'Upgrade: websocket',
        'Sec-WebSocket-Version: 13',
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
        for (var (name, value) in headers) '$name: $value',
        '\r\n',
      ].join('\r\n'),
    );
    try {
      var line = await socket
          .cast<List<int>>()
          .transform(latin1.decoder)
          .first
          .timeout(const Duration(seconds: 3));
      return int.parse(line.split(' ')[1]);
    } finally {
      socket.destroy();
    }
  }

  for (var allowAuth in [true, false]) {
    test('several Authorization headers are a 400'
        '${allowAuth ? '' : ', without allowAuth'}', () async {
      sockets = AngelWebSocket(app, allowAuth: allowAuth);
      await start();
      var bearer = ('Authorization', 'Bearer ${jwtOf('bob')}');
      expect(await upgrade([bearer, ('Authorization', 'Basic YTpi')]), 400);
      expect(await upgrade([bearer, bearer]), 400);
      expect(await upgrade([bearer]), 101);
      expect(await upgrade([]), 101);
    });
  }

  test('several Origin headers are a 403', () async {
    sockets = AngelWebSocket(app, allowedOrigins: ['https://a.example']);
    await start();
    const own = ('Origin', 'https://a.example');
    const other = ('Origin', 'https://b.example');
    expect(await upgrade([own, other]), 403);
    expect(await upgrade([other, own]), 403);
    expect(await upgrade([other]), 403);
    expect(await upgrade([own]), 101);
  });

  /// The role of [socket], which is the ID of its user, or the status of the
  /// error, which that of requireAuthentication must match.
  Future<Object> whois(WebSocketContext socket) async {
    var signedIn = await (requireAuthentication<U>() as Function)(
      socket.request,
      socket.response,
      throwError: false,
    );
    try {
      var roles = (await socket.request.authorities).roles;
      expect(signedIn, isTrue);
      return roles.single;
    } on AngelHttpException catch (e) {
      expect(signedIn, isFalse);
      return e.statusCode;
    }
  }

  for (var factory in [null, false, true]) {
    var of = switch (factory) {
      null => 'without a user in the app',
      false => 'with a user in the app',
      true => 'with a factory of users in the app',
    };
    group('$of,', () {
      setUp(() async {
        if (factory == false) app.container.registerSingleton<User>(User('g'));
        if (factory == true) {
          app.container.registerFactory<User>((_) => User('g'));
        }
        await start();
      });

      test('a socket is signed in with its JWT, and again', () async {
        var (socket, signIn) = await connect({
          'authorization': 'Bearer ${jwtOf('a')}',
        });
        expect(await whois(socket), 'a');
        expect(await signIn('a'), 'authenticated');
        expect(await whois(socket), 'a');
        expect(await signIn('b'), 409);
        expect(await whois(socket), 'a');
      });

      test('the cookie of a socket of any origin does not count', () async {
        var (socket, signIn) = await connect({'cookie': 'token=${jwtOf('a')}'});
        expect(await whois(socket), 401);
        expect(await signIn('b'), 'authenticated');
        expect(await whois(socket), 'b');
      });

      test('a socket without a JWT signs in', () async {
        var (socket, signIn) = await connect();
        expect(await whois(socket), 401);
        expect(await signIn('a'), 'authenticated');
        expect(await whois(socket), 'a');
      });
    });
  }

  for (var id in ['a', 'b']) {
    test('a socket of a, logged out, signs in as $id', () async {
      await start();
      var (socket, signIn) = await connect({
        'authorization': 'Bearer ${jwtOf('a')}',
      });
      var container = socket.request.container!;
      expect(container.make<Member>().id, 'a');

      await auth.logout()(socket.request, socket.response);
      expect(await whois(socket), 401);
      expect(container.has<AuthToken>(), isFalse);
      expect(() => container.make<Member>(), throwsA(anything));

      expect(await signIn(id), 'authenticated');
      expect(await whois(socket), id);
      expect(container.make<Member>().id, id);
      expect(container.make<AuthToken>().userId, id);
      if (U == User) expect(container.make<User>().id, id);
    });
  }

  for (var isCached in [false, true]) {
    test(
      'a socket signed in before its upgrade renews its JWT once it signed '
      'in after a logout, ${isCached ? 'as the same object' : 'anew'}',
      () async {
        if (isCached) cached = Member('a');
        await start([
          (req, res) async {
            await auth.loginById('a', req, res);
            return true;
          },
        ]);
        var (socket, signIn) = await connect();
        expect(await whois(socket), 'a');
        // Of the user before the upgrade, which it keeps.
        expect(await signIn('a'), 409);
        await auth.logout()(socket.request, socket.response);
        expect(await signIn('a'), 'authenticated');
        expect(await signIn('a'), 'authenticated');
        expect(await signIn('b'), 409);
        expect(await whois(socket), 'a');
      },
    );
  }

  for (var kind in ['singleton', 'factory']) {
    test('a socket with a $kind of a token, logged out, signs in as '
        'another', () async {
      await start([
        (req, res) {
          var user = Member('a') as U, container = req.container!;
          if (U == dynamic) {
            container.registerSingleton<Member>(user as Member);
          } else {
            container.registerSingleton<U>(user);
          }
          kind == 'factory'
              ? container.registerFactory<AuthToken>((_) => tokenOf('a'))
              : container.registerSingleton<AuthToken>(tokenOf('a'));
          return true;
        },
      ]);
      var (socket, signIn) = await connect();
      expect(await signIn('b'), 409);
      await auth.logout()(socket.request, socket.response);
      expect(await signIn('b'), 'authenticated');
      expect(await whois(socket), 'b');
      expect(await signIn('a'), 409);
    });
  }

  test('a logout before the upgrade leaves the socket signed out', () async {
    await start([auth.logout()]);
    var (socket, signIn) = await connect({
      'authorization': 'Bearer ${jwtOf('a')}',
    });
    expect(await whois(socket), 401);
    expect(await signIn('b'), 'authenticated');
    expect(await whois(socket), 'b');
  });

  group('the expiry of a socket', () {
    Future<WebSocketContext> connectAs(String id, {num lifeSpan = -1}) async {
      await start();
      var (socket, _) = await connect({
        'authorization': 'Bearer ${jwtOf(id, lifeSpan: lifeSpan)}',
      });
      return socket;
    }

    test('is that of its JWT', () async {
      var socket = await connectAs('a', lifeSpan: 500);
      expect(await closes(socket), isTrue);
    });

    test('ends with a logout', () async {
      var socket = await connectAs('a', lifeSpan: 500);
      await auth.logout()(socket.request, socket.response);
      expect(await closes(socket), isFalse);
      expect(await whois(socket), 401);
    });

    for (var byId in [false, true]) {
      test('is that of a ${byId ? 'loginById' : 'signIn'} of a handler that '
          'lasts longer', () async {
        var socket = await connectAs('a', lifeSpan: 500);
        await auth.logout()(socket.request, socket.response);
        byId
            ? await auth.loginById('b', socket.request, socket.response)
            : auth.signIn(socket.request, tokenOf('b'), Member('b') as U);
        expect(await closes(socket), isFalse);
        expect(await whois(socket), 'b');
      });
    }

    test('is that of a signIn of a handler that ends sooner', () async {
      await start();
      for (var headers in [
        <String, String>{},
        {'authorization': 'Bearer ${jwtOf('a')}'},
      ]) {
        var (socket, _) = await connect(headers);
        auth.signIn(
          socket.request,
          tokenOf('b', lifeSpan: 500),
          Member('b') as U,
        );
        expect(await closes(socket), isTrue);
      }
    });

    test('is that of a handler in an app after another of the same '
        'AngelAuth', () async {
      for (var i = 0; i < 2; i++) {
        if (i > 0) {
          await http.close();
          app = Angel();
          http = AngelHttp(app, useZone: false);
          sockets = AngelWebSocket(app);
        }
        await start();
        var (socket, _) = await connect();
        auth.signIn(
          socket.request,
          tokenOf('b', lifeSpan: 500),
          Member('b') as U,
        );
        expect(await closes(socket), isTrue, reason: 'app $i');
        // One that lasts longer, in place of it.
        (socket, _) = await connect({
          'authorization': 'Bearer ${jwtOf('a', lifeSpan: 500)}',
        });
        await auth.logout()(socket.request, socket.response);
        await auth.loginById('b', socket.request, socket.response);
        expect(await closes(socket), isFalse, reason: 'app $i');
      }
    });

    test('is not that of a token that a handler registers', () async {
      var socket = await connectAs('a', lifeSpan: 500);
      socket.request.container!.registerSingleton<AuthToken>(tokenOf('a'));
      expect(await closes(socket), isTrue);
    });

    test(
      'is not that of a signIn of a guard, which is of its action',
      () async {
        var socket = await connectAs('a', lifeSpan: 500);
        await socket.request.container!.runScoped(() async {
          auth.signIn(socket.request, tokenOf('b'), Member('b') as U);
        });
        expect(await closes(socket), isTrue);
      },
    );
  });

  test('a socket that a handler signed in signs in again', () async {
    await start();
    var (socket, signIn) = await connect();
    auth.signIn(socket.request, tokenOf('a'), Member('a') as U);
    expect(await signIn('b'), 409);
    expect(await signIn('a'), 'authenticated');
    expect(await whois(socket), 'a');
  });

  test('a handler registers its own user and token of a socket', () async {
    await start();
    var (socket, signIn) = await connect({
      'authorization': 'Bearer ${jwtOf('a')}',
    });
    var container = socket.request.container!;
    var own = Member('a'), type = U == User ? User : Member;
    container
      ..registerSingleton<Object>(own, as: type)
      ..registerSingleton<AuthToken>(tokenOf('a'));
    expect(container.make<Object>(type), same(own));
    expect(await whois(socket), 'a');

    // Kept as its JWT is renewed, but not once it is of another user.
    expect(await signIn('a'), 'authenticated');
    expect(container.make<Object>(type), same(own));
    expect(await whois(socket), 'a');
    await auth.logout()(socket.request, socket.response);
    expect(await whois(socket), 401);
    expect(await signIn('b'), 'authenticated');
    expect(container.make<Object>(type), isNot(same(own)));
    expect(await whois(socket), 'b');
  });

  test(
    'a factory of the user that throws a 401 leaves it signed out',
    () async {
      await start([
        (req, res) {
          req.container!.registerFactory<User>(
            (_) => throw AngelHttpException.notAuthenticated(),
          );
          return true;
        },
      ]);
      for (var headers in [
        <String, String>{},
        {'cookie': 'token=${jwtOf('c')}'},
      ]) {
        var (socket, signIn) = await connect(headers);
        expect(await signIn('a'), 'authenticated');
        expect(await whois(socket), 'a');
      }
    },
  );

  group('a user that a middleware found', () {
    if (U != User) return;

    late String? found;
    late bool asFuture;

    Future<void> startWith(String? id, {bool future = true}) {
      found = id;
      asFuture = future;
      return start([
        (req, res) {
          var container = req.container!;
          if (asFuture) {
            container.registerLazySingleton<Future<User>>((container) async {
              if (found == 'down') throw AngelHttpException.unavailable();
              if (found == 'jwt') {
                var token = await container.makeAsync<AuthToken>();
                return User(token.userId);
              }
              return User(
                found ?? (throw AngelHttpException.notAuthenticated()),
              );
            });
          } else {
            container.registerSingleton<User>(User(found!));
          }
          return true;
        },
      ]);
    }

    String userOf(WebSocketContext socket) =>
        (auth.currentUser(socket.request) as User).id;

    for (var future in [true, false]) {
      group(future ? 'as a Future,' : 'as a User,', () {
        test('is that of the socket, not that of a JWT', () async {
          await startWith('a', future: future);
          for (var headers in [
            <String, String>{},
            {'authorization': 'Bearer ${jwtOf('b')}'},
            {'cookie': 'token=${jwtOf('b')}'},
          ]) {
            var (socket, signIn) = await connect(headers);
            expect(userOf(socket), 'a');
            expect(await signIn('b'), 409);
            expect(userOf(socket), 'a');
          }
        });

        test('has the roles of a JWT of the same user', () async {
          await startWith('a', future: future);
          var (socket, signIn) = await connect({
            'authorization': 'Bearer ${jwtOf('a')}',
          });
          expect(await whois(socket), 'a');
          expect(await signIn('b'), 409);
          expect(await signIn('a'), 'authenticated');
          expect(await whois(socket), 'a');
        });
      });
    }

    for (var future in [true, false]) {
      test('has no roles of a JWT that is refused, '
          '${future ? 'as a Future' : 'as a User'}', () async {
        await startWith('a', future: future);
        for (var jwt in [jwtOf('b'), jwtOf('a', lifeSpan: 0), 'nope']) {
          var (socket, signIn) = await connect({
            'authorization': 'Bearer $jwt',
          });
          await expectLater(
            socket.request.authorities.timeout(const Duration(seconds: 2)),
            throwsA(
              isA<AngelHttpException>().having((e) => e.statusCode, '', 401),
            ),
          );
          expect(userOf(socket), 'a');
          expect(await signIn('b'), 409);
        }
      });
    }

    test('has no roles of the cookie of any origin', () async {
      for (var future in [true, false]) {
        app = Angel();
        await http.close();
        http = AngelHttp(app, useZone: false);
        sockets = AngelWebSocket(app);
        await startWith('a', future: future);
        for (var id in ['a', 'b']) {
          var (socket, signIn) = await connect({
            'cookie': 'token=${jwtOf(id)}',
          });
          await expectLater(
            socket.request.authorities.timeout(const Duration(seconds: 2)),
            throwsA(
              isA<AngelHttpException>().having((e) => e.statusCode, '', 401),
            ),
          );
          expect(userOf(socket), 'a');
          expect(await signIn('b'), 409);
        }
      }
    });

    test('has those of a JWT of the query beside that cookie', () async {
      auth = AngelAuth<U>(
        jwtKey: 'key',
        serializer: (user) => (user as User).id,
        deserializer: (id) => Member(id) as U,
        authoritiesOf: (user, token) => Authorities.fromClaims(token.payload),
        allowTokenInQuery: true,
        enforceIp: false,
      );
      await startWith('a');
      String jwt(String id, String role) => AuthToken(
        userId: id,
        payload: {
          'roles': [role],
        },
      ).serialize(auth.hmac);
      var base = url;
      for (var (id, role) in [('a', 'query'), ('b', null)]) {
        url = base.replace(queryParameters: {'token': jwt(id, 'query')});
        var (socket, _) = await connect({
          'cookie': 'token=${jwt('a', 'cookie')}',
        });
        Object? got;
        try {
          got = (await socket.request.authorities).roles.single;
        } on AngelHttpException catch (e) {
          expect(e.statusCode, 401);
        }
        expect(got, role);
        expect(userOf(socket), 'a');
      }
    });

    test('beside a JWT of another is the user, whatever read it', () async {
      for (var (readsItself, readBefore) in [
        (true, false),
        (false, true),
        (true, true),
      ]) {
        app = Angel();
        await http.close();
        http = AngelHttp(app, useZone: false);
        sockets = AngelWebSocket(app);
        await start([
          (req, res) async {
            req.container!.registerLazySingleton<Future<User>>((c) async {
              if (readsItself) await c.makeAsync<AuthToken>();
              return User('a');
            });
            if (readBefore) await req.container!.makeAsync<AuthToken>();
            return true;
          },
        ]);
        var (socket, signIn) = await connect({
          'authorization': 'Bearer ${jwtOf('b', lifeSpan: 1000)}',
        });
        expect(userOf(socket), 'a');
        expect(auth.currentToken(socket.request), isNull);
        expect(await signIn('b'), 409);
        // Not of the JWT of b.
        expect(await closes(socket), isFalse);
        // As any that was signed in before its upgrade, without a JWT.
        expect(await signIn('a'), 409);
        expect(userOf(socket), 'a');
      }
    });

    test('may be none', () async {
      await startWith(null);
      var (socket, signIn) = await connect({
        'authorization': 'Bearer ${jwtOf('b')}',
      });
      expect(await whois(socket), 'b');
      (socket, signIn) = await connect();
      expect(await whois(socket), 401);
      expect(await signIn('b'), 'authenticated');
      expect(await whois(socket), 'b');
    });

    test('may be of the JWT, but not of the cookie of any origin', () async {
      await startWith('jwt');
      var (socket, signIn) = await connect({
        'authorization': 'Bearer ${jwtOf('a')}',
      });
      expect(await whois(socket), 'a');
      expect(await signIn('b'), 409);
      expect(await signIn('a'), 'authenticated');
      (socket, signIn) = await connect({'cookie': 'token=${jwtOf('a')}'});
      expect(auth.currentUser(socket.request), isNull);
    });

    test('that cannot be read refuses the upgrade', () async {
      await startWith('down');
      await expectLater(connect(), throwsA(isA<WebSocketException>()));
    });

    test('once connected is that of the socket too', () async {
      await start();
      var (socket, signIn) = await connect();
      socket.request.container!.registerSingleton<Future<User>>(
        Future.value(User('a')),
      );
      expect(await signIn('b'), 409);
      expect(await signIn('a'), 'authenticated');
      expect(await whois(socket), 'a');
    });
  });

  test('the cookie of another site does not count, also if a middleware '
      'still reads it', () async {
    var isRead = Completer<void>();
    slow = isRead.future;
    await start([
      (req, res) {
        req.container!.makeAsync<AuthToken>().ignore();
        return true;
      },
    ]);
    var (socket, signIn) = await connect({'cookie': 'token=${jwtOf('a')}'});
    isRead.complete();
    await pumpEventQueue();
    expect(auth.currentUser(socket.request), isNull);
    expect(auth.currentToken(socket.request), isNull);
    expect(await signIn('b'), 'authenticated');
  });

  group('a client that switched users', () {
    late c.WebSockets client;
    late List<int?> errors;

    /// Connects as `a`, and switches to [user].
    Future<void> switched({
      num lifeSpan = -1,
      String user = 'b',
      List<RequestHandler> before = const [],
    }) async {
      await start(before);
      var connected = sockets.onConnection.first;
      client = c.WebSockets(
        '${url.replace(scheme: 'http')}',
        reconnectInterval: const Duration(milliseconds: 20),
      )..authToken = jwtOf('a');
      addTearDown(client.close);
      errors = [];
      client.onError.listen((e) => errors.add(e.statusCode));
      await client.connect(timeout: const Duration(seconds: 5));
      var socket = await connected;
      expect(await whois(socket), 'a');
      await auth.logout()(socket.request, socket.response);
      var authenticated = client.onAuthenticated.first;
      client.authenticateViaJwt(jwtOf(user, lifeSpan: lifeSpan));
      await authenticated.timeout(const Duration(seconds: 3));
      expect(await whois(socket), user);
    }

    /// The user of the next socket, once its sign-in is answered.
    Future<Object> reconnected([Future<void> Function()? drop]) async {
      var next = sockets.onConnection.first;
      await (drop ?? sockets.clients.single.close)();
      var socket = await next.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return whois(socket);
    }

    test('reconnects as the new one, each time', () async {
      await switched();
      for (var i = 0; i < 3; i++) {
        expect(await reconnected(), 'b');
      }
      expect(errors, isEmpty);
    });

    test('reconnects signed out once the JWT of the new one has expired, '
        'until authToken is set', () async {
      await switched(lifeSpan: 500);
      expect(await reconnected(() async {}), 401);
      expect(await reconnected(), 401);
      client.authToken = jwtOf('c');
      expect(await reconnected(), 'c');
    });

    test(
      'reconnects with authToken once the JWT of the same user has expired',
      () async {
        await switched(lifeSpan: 500, user: 'a');
        for (var i = 0; i < 2; i++) {
          expect(await reconnected(i == 0 ? () async {} : null), 'a');
        }
        expect(errors, isEmpty);
      },
    );

    for (var user in ['a', 'b']) {
      test(
        'does not send an expired JWT of ${user == 'a' ? 'the same' : 'the '
                  'new'} user again to a server that checks the upgrade',
        () async {
          var sent = <String?>[];
          await switched(
            lifeSpan: 500,
            user: user,
            before: [
              (req, res) {
                var jwt = req.headers!.value('authorization')?.substring(7);
                sent.add(jwt == null ? null : AuthToken.parse(jwt).userId);
                return true;
              },
              requireAuthentication<U>(),
            ],
          );
          if (user == 'a') {
            expect(await reconnected(() async {}), 'a');
            expect(sent, ['a', 'a']);
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 900));
          // None, but never as `a`.
          expect(sent.length, greaterThan(1));
          expect(sent.skip(1), everyElement(isNull));
          client.authToken = jwtOf('c');
          expect(await reconnected(() async {}), 'c');
        },
      );
    }

    test('signs the open socket in with authToken once the server refuses the '
        'JWT of the same user', () async {
      await start();
      // Of a client whose clock is behind that of the server.
      var late = LateClient(
        '${url.replace(scheme: 'http')}',
        AuthToken(
          userId: 'a',
          lifeSpan: 1000,
          issuedAt: DateTime.now().subtract(const Duration(hours: 1)),
        ).serialize(auth.hmac),
      )..authToken = jwtOf('a');
      client = late;
      addTearDown(client.close);
      errors = [];
      client.onError.listen((e) => errors.add(e.statusCode));
      await client.connect(timeout: const Duration(seconds: 5));
      var authenticated = client.onAuthenticated.first;
      client.authenticateViaJwt(jwtOf('a'));
      await authenticated.timeout(const Duration(seconds: 3));
      errors.clear();
      expect(await reconnected(), 'a');
      expect(errors, [401]);
    });

    test(
      'reconnects as a sign-in that was accepted once tried again',
      () async {
        await start();
        var connected = sockets.onConnection.first;
        client = c.WebSockets(
          '${url.replace(scheme: 'http')}',
          reconnectInterval: const Duration(milliseconds: 20),
        );
        addTearDown(client.close);
        await client.connect(timeout: const Duration(seconds: 5));
        await connected;
        client.authToken = jwtOf('a');
        isDown = true;
        var b = jwtOf('b');
        var refused = client.onError.first;
        client.authenticateViaJwt(b);
        expect((await refused).statusCode, 503);
        isDown = false;
        client.authToken = jwtOf('c');
        var authenticated = client.onAuthenticated.first;
        client.authenticateViaJwt(b);
        await authenticated.timeout(const Duration(seconds: 3));
        for (var i = 0; i < 2; i++) {
          expect(await reconnected(), 'b');
        }
      },
    );

    test('keeps its JWT while the server cannot be reached', () async {
      var down = false;
      await switched(
        before: [
          (req, res) => down ? throw AngelHttpException.unavailable() : true,
        ],
      );
      down = true;
      await sockets.clients.single.close();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      var next = reconnected(() async {});
      down = false;
      expect(await next, 'b');
    });

    for (var again in [false, true]) {
      test('reconnects as the authToken set while a sign-in is answered'
          '${again ? ', of two' : ''}', () async {
        await start();
        var connected = sockets.onConnection.first;
        client = c.WebSockets(
          '${url.replace(scheme: 'http')}',
          reconnectInterval: const Duration(milliseconds: 20),
        );
        addTearDown(client.close);
        await client.connect(timeout: const Duration(seconds: 5));
        await connected;
        var answered = client.onAllEvents.take(again ? 2 : 1).toList();
        client.authenticateViaJwt(jwtOf('b'));
        client.authToken = jwtOf('c');
        // Refused, as of another user.
        if (again) client.authenticateViaJwt(jwtOf('d'));
        await answered.timeout(const Duration(seconds: 3));
        for (var i = 0; i < 2; i++) {
          expect(await reconnected(), 'c');
        }
      });
    }

    test('is signed out by logout, and in by the same authToken', () async {
      await switched();
      expect(await reconnected(client.logout), 401);
      client.authToken = jwtOf('a');
      expect(await reconnected(), 'a');
    });
  });
});
