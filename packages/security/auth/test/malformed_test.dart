import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'regression_test.dart' show User;

const key = '0123456789abcdef0123456789abcdef';

/// Requests, tokens and settings that are not as they should be.
void main() {
  late Angel app;
  late AngelAuth<User> auth;
  late HttpServer server;
  late List<String> told;
  late bool isDown;

  AngelAuth<User> authOf({
    String jwtKey = key,
    num? jwtLifeSpan,
    num? maxRenewedLifeSpan,
    Duration reviveGracePeriod = Duration.zero,
    bool allowTokenInQuery = false,
  }) => AngelAuth<User>(
    jwtKey: jwtKey,
    serializer: (user) => user.id,
    deserializer: (id) =>
        isDown ? throw AngelHttpException.unavailable() : User(id),
    jwtLifeSpan: jwtLifeSpan,
    maxRenewedLifeSpan: maxRenewedLifeSpan,
    reviveGracePeriod: reviveGracePeriod,
    allowTokenInQuery: allowTokenInQuery,
    enforceIp: false,
  );

  Future<void> start({
    num? jwtLifeSpan,
    Duration reviveGracePeriod = Duration.zero,
    bool allowTokenInQuery = false,
  }) async {
    app = Angel();
    auth = authOf(
      jwtLifeSpan: jwtLifeSpan,
      reviveGracePeriod: reviveGracePeriod,
      allowTokenInQuery: allowTokenInQuery,
    );
    told = [];
    auth.onLogout.listen((user) => told.add('out ${user.id}'));
    auth.onLogin.listen((user) => told.add(user.id));
    User? verify(String? username, String? password) =>
        password == 'right' ? User(username!) : null;
    auth.strategies['local'] = LocalAuthStrategy(verify, allowBasic: true);
    auth.strategies['forced'] = LocalAuthStrategy(verify, forceBasic: true);
    await app.configure(auth.configureServer);
    app
      ..get(
        '/user',
        (RequestContext req, res) => req.container!.makeAsync<User>(),
        middleware: [requireAuthentication<User>()],
      )
      ..get('/basic', (req, res) => 'ok', middleware: [forceBasicAuth<User>()])
      ..post('/login', auth.authenticate('local'))
      ..post('/forced', auth.authenticate('forced'));
    server = await AngelHttp(app, useZone: false).startServer();
  }

  setUp(() async {
    isDown = false;
    await start();
  });
  tearDown(() => server.close(force: true));

  /// The answer to a request of these very headers and [body].
  Future<({int status, String body, List<Cookie> cookies, HttpHeaders headers})>
  send(
    String method,
    String path, {
    List<(String, String)> headers = const [],
    String? body,
    String type = 'application/json',
    bool isChunked = false,
  }) async {
    var client = HttpClient();
    try {
      var rq = await client.openUrl(
        method,
        Uri.parse('http://${server.address.address}:${server.port}$path'),
      );
      rq.headers.set('accept', 'application/json');
      for (var (name, value) in headers) {
        // Of several of a name, each on a line of its own.
        rq.headers.noFolding(name);
        rq.headers.add(name, value);
      }
      if (body != null) {
        rq.headers.set('content-type', type);
        if (!isChunked) rq.contentLength = utf8.encode(body).length;
        rq.write(body);
      }
      var rs = await rq.close();
      return (
        status: rs.statusCode,
        body: await utf8.decodeStream(rs),
        cookies: rs.cookies,
        headers: rs.headers,
      );
    } finally {
      client.close(force: true);
    }
  }

  String jwtOf(String id, {Duration age = Duration.zero}) => AuthToken(
    userId: id,
    lifeSpan: 60000,
    issuedAt: DateTime.now().subtract(age),
  ).serialize(auth.hmac);

  String stale() => AuthToken(
    userId: 'bob',
    lifeSpan: 60000,
  ).serialize(authOf(jwtKey: key.split('').reversed.join()).hmac);

  const right = '{"username":"alice","password":"right"}';

  group('of several token cookies,', () {
    Future<String> user(List<String> jwts) async => (await send(
      'GET',
      '/user',
      headers: [('cookie', jwts.map((jwt) => 'token=$jwt').join('; '))],
    )).body;

    test('one that can sign its user in counts', () async {
      var alice = jwtOf('alice');
      var expired = jwtOf('bob', age: const Duration(hours: 1));
      for (var other in [stale(), expired, 'nope', '']) {
        expect(await user([other, alice]), '{"id":"alice"}');
        expect(await user([alice, other]), '{"id":"alice"}');
      }
      expect(await user([stale(), expired, alice]), '{"id":"alice"}');
      expect(await user([stale(), expired]), contains('401'));
    });

    test('the one issued last does, also for a logout', () async {
      app.post('/logout', (req, res) => ['ok'], middleware: [auth.logout()]);
      var old = jwtOf('alice', age: const Duration(seconds: 30));
      var got = await send(
        'POST',
        '/login',
        headers: [('cookie', 'token=$old')],
        body: right.replaceAll('alice', 'bob'),
      );
      var bob = got.cookies.single.value;
      told.clear();
      for (var jwts in [
        [old, bob],
        [bob, old],
        [old, bob, stale()],
      ]) {
        expect(await user(jwts), '{"id":"bob"}');
        await send(
          'POST',
          '/logout',
          headers: [('cookie', jwts.map((jwt) => 'token=$jwt').join('; '))],
        );
      }
      await pumpEventQueue();
      expect(told, ['out bob', 'out bob', 'out bob']);
    });

    test('or else the one issued last that can be revived is', () async {
      await server.close(force: true);
      await start(reviveGracePeriod: const Duration(days: 1));
      var expired = jwtOf('alice', age: const Duration(hours: 1));
      var older = jwtOf('bob', age: const Duration(hours: 2));
      var tooOld = jwtOf('bob', age: const Duration(days: 9));
      for (var jwts in [
        [older, expired],
        [expired, older],
        [stale(), expired],
        [tooOld, expired],
        [expired, stale()],
      ]) {
        var got = await send(
          'POST',
          '/auth/token',
          headers: [('cookie', jwts.map((jwt) => 'token=$jwt').join('; '))],
        );
        expect(got.status, 200, reason: got.body);
        expect(AuthToken.parse(got.cookies.single.value).userId, 'alice');
      }
    });
  });

  group('an expired cookie that can be renewed', () {
    const hour = Duration(hours: 1);
    late String cookie;

    setUp(() async {
      await server.close(force: true);
      await start(
        reviveGracePeriod: const Duration(days: 7),
        allowTokenInQuery: true,
      );
      cookie = jwtOf('alice', age: hour);
    });

    Future<String> renewed({String? query, String? body, String? of}) async {
      var got = await send(
        'POST',
        '/auth/token${query == null ? '' : '?token=$query'}',
        headers: [('cookie', 'token=${of ?? cookie}')],
        body: json.encode({'token': ?body}),
      );
      return got.status == 200
          ? AuthToken.parse(got.cookies.single.value).userId
          : '${got.status}';
    }

    test('is, beside a JWT that cannot be', () async {
      for (var other in [
        'nope',
        stale(),
        jwtOf('bob', age: const Duration(days: 30)),
      ]) {
        expect(await renewed(body: other), 'alice');
        expect(await renewed(query: other), 'alice');
        expect(await renewed(query: other, body: other), 'alice');
        expect(await renewed(query: other, body: jwtOf('bob')), 'bob');
        // Nor can this cookie.
        expect(await renewed(body: other, of: stale()), '401');
        expect(await renewed(query: other, of: stale()), '401');
      }
    });

    test('is not, beside one that can be', () async {
      for (var other in [jwtOf('bob'), jwtOf('bob', age: hour)]) {
        expect(await renewed(body: other), 'bob');
        expect(await renewed(query: other), 'bob');
      }
    });
  });

  group('a login whose callback throws', () {
    Future<Object?> stateOf(RequestContext req) async => [
      auth.currentUser(req)?.id,
      auth.currentToken(req)?.userId,
      req.container!.has<User>(),
    ];

    /// Logs alice in with [callback], and answers what is left of it.
    Future<
      ({int status, String body, List<Cookie> cookies, HttpHeaders headers})
    >
    caught(AngelAuthCallback callback, {String? cookie}) {
      app.post('/caught', (RequestContext req, ResponseContext res) async {
        if (cookie != null) await req.container!.makeAsync<User>();
        await expectLater(
          () async => await auth.authenticate(
            'local',
            AngelAuthOptions(callback: callback),
          )(req, res),
          throwsA(isA<AngelHttpException>()),
        );
        return stateOf(req);
      });
      return send(
        'POST',
        '/caught',
        headers: [if (cookie != null) ('cookie', 'token=$cookie')],
        body: right,
      );
    }

    Never refuse() => throw AngelHttpException.forbidden();

    for (var isAsync in [false, true]) {
      test('is refused${isAsync ? ', also later' : ''}', () async {
        app.post(
          '/callback',
          auth.authenticate(
            'local',
            AngelAuthOptions(
              callback: (req, res, jwt) {
                if (!isAsync) refuse();
                return Future.delayed(Duration.zero, refuse);
              },
            ),
          ),
        );
        var got = await send('POST', '/callback', body: right);
        expect(got.status, 403);
        expect(got.cookies, isEmpty);
        await pumpEventQueue();
        expect(told, isEmpty);
      });
    }

    test('leaves the request as it was', () async {
      var got = await caught((req, res, jwt) => refuse());
      expect(got.body, '[null,null,false]');
      expect(got.cookies, isEmpty);
      await pumpEventQueue();
      expect(told, isEmpty);
    });

    test('leaves the request the user it had', () async {
      var got = await caught((req, res, jwt) => refuse(), cookie: jwtOf('bob'));
      expect(got.body, '["bob","bob",true]');
      expect(got.cookies, isEmpty);
    });

    test('undoes what the callback did', () async {
      var got = await caught((req, res, jwt) async {
        await auth.logout()(req, res);
        await auth.loginById('carol', req, res);
        refuse();
      });
      expect(got.body, '[null,null,false]');
      expect(got.cookies, isEmpty);
      await pumpEventQueue();
      expect(told, isEmpty);
    });

    for (var (name, write) in <(String, AngelAuthCallback)>[
      ('text', (req, res, jwt) => res.write('Your JWT: $jwt')),
      ('popup page', confirmPopupAuthentication()),
      (
        'text, once cleared',
        (req, res, jwt) => res
          ..buffer!.clear()
          ..write(jwt),
      ),
      ('header', (req, res, jwt) => res.headers['x-token'] = 'Bearer $jwt'),
      (
        'header, encoded',
        (req, res, jwt) =>
            res.headers['x-next'] = '/?jwt=${Uri.encodeComponent(jwt)}',
      ),
      (
        'header, encoded twice',
        (req, res, jwt) => res.headers['x-next'] = Uri.encodeComponent(
          '/?jwt=${Uri.encodeComponent(jwt)}',
        ),
      ),
      (
        'header, in place of one before',
        (req, res, jwt) =>
            res.headers['x-before'] = base64.encode(utf8.encode(jwt)),
      ),
      ('cookie', (req, res, jwt) => res.cookies.add(Cookie('jwt', jwt))),
      (
        'cookies, split',
        (req, res, jwt) {
          var parts = jwt.split('.');
          res.cookies
            ..clear()
            ..add(Cookie('payload', parts.take(2).join('.')))
            ..add(Cookie('signature', parts.last));
        },
      ),
      (
        'text, that waits for a finalizer',
        (req, res, jwt) {
          app.responseFinalizers.add(
            (req, res) => Future.delayed(const Duration(milliseconds: 30)),
          );
          res.write(jwt);
        },
      ),
    ]) {
      test('gives no JWT to the client in its $name', () async {
        late String issued;
        var isQueued = name.contains('finalizer');
        app.post(
          '/written',
          auth.authenticate(
            'local',
            AngelAuthOptions(
              callback: (req, res, jwt) async {
                issued = jwt;
                await write(req, res, jwt);
                refuse();
              },
            ),
          ),
          middleware: [
            (req, ResponseContext res) {
              res.headers['x-before'] = 'kept';
              res.cookies.add(Cookie('theme', 'dark'));
              if (!isQueued) {
                res
                  ..useBuffer()
                  ..write(' ');
              }
              return true;
            },
          ],
        );
        var got = await send('POST', '/written', body: right);
        expect(got.status, 403);
        expect('${got.body}\n${got.headers}', isNot(contains(issued)));
        // What was written before the login, and the error.
        expect(got.body, startsWith(isQueued ? '{' : ' {'));
        expect((json.decode(got.body) as Map)['status_code'], 403);
        // As before the callback, and no more.
        expect(got.headers.value('x-before'), 'kept');
        for (var header in ['x-token', 'x-next']) {
          expect(got.headers.value(header), isNull);
        }
        expect(got.cookies.map((cookie) => cookie.name), ['theme']);
        await pumpEventQueue();
        expect(told, isEmpty);
      });
    }

    for (var isSlow in [false, true]) {
      test('is refused after a close that waits for a '
          '${isSlow ? 'slow' : 'fast'} finalizer', () async {
        app.responseFinalizers.add(
          (req, res) =>
              isSlow ? Future.delayed(const Duration(milliseconds: 30)) : null,
        );
        app.post(
          '/closed',
          auth.authenticate(
            'local',
            AngelAuthOptions(
              // Not async, so that it throws before the finalizer is done.
              callback: (req, res, jwt) {
                res
                  ..write(jwt)
                  ..close();
                refuse();
              },
            ),
          ),
        );
        var got = await send('POST', '/closed', body: right);
        expect(got.status, 403);
        expect((json.decode(got.body) as Map)['status_code'], 403);
        expect(got.cookies, isEmpty);
        await pumpEventQueue();
        expect(told, isEmpty);
      });
    }

    test('keeps what waited for a finalizer before it', () async {
      var done = Completer<void>();
      app.responseFinalizers.add((req, res) => done.future);
      app.post('/queued', (RequestContext req, ResponseContext res) async {
        res
          ..statusCode = 202
          ..write('before ');
        try {
          await auth.authenticate(
            'local',
            AngelAuthOptions(
              callback: (req, res, jwt) {
                res
                  ..statusCode = 201
                  ..write(jwt);
                refuse();
              },
            ),
          )(req, res);
        } on AngelHttpException {
          res.write('after');
        }
        done.complete();
        await res.close();
      });
      var got = await send('POST', '/queued', body: right);
      expect((got.status, got.body), (202, 'before after'));
      expect(got.cookies, isEmpty);
    });

    // The browser has the cookie, or will get it, whatever is thrown after.
    for (var isClosed in [false, true]) {
      for (var isBuffered in [false, true]) {
        if (isBuffered && !isClosed) continue;
        test('stands once the ${isBuffered ? 'buffered ' : ''}answer was '
            '${isClosed ? 'closed' : 'begun'}', () async {
          late Object? state;
          app.post('/sent', (RequestContext req, ResponseContext res) async {
            if (isBuffered) res.useBuffer();
            await expectLater(
              () async => await auth.authenticate(
                'local',
                AngelAuthOptions(
                  callback: (req, res, jwt) async {
                    res.write('Hello');
                    if (isClosed) await res.close();
                    refuse();
                  },
                ),
              )(req, res),
              throwsA(isA<AngelHttpException>()),
            );
            state = await stateOf(req);
            await res.close();
            return false;
          });
          var got = await send('POST', '/sent', body: right);
          expect((got.status, got.body), (200, 'Hello'));
          expect(got.cookies, hasLength(1));
          expect(state, ['alice', 'alice', true]);
          await pumpEventQueue();
          expect(told, ['alice']);
        });
      }
    }
  });

  test(
    'the callback of a login has its user, and is told of in turn',
    () async {
      late List<Object?> seen;
      app.post(
        '/callback',
        auth.authenticate(
          'local',
          AngelAuthOptions(
            callback: (req, res, jwt) async {
              seen = [
                auth.currentUser(req)?.id,
                (await req.container!.makeAsync<User>()).id,
                (await req.container!.makeAsync<AuthToken>()).userId,
                res.cookies.single.value == jwt,
              ];
              await auth.logout()(req, res);
              return ['done'];
            },
          ),
        ),
      );
      var got = await send('POST', '/callback', body: right);
      expect(got.body, '["done"]');
      expect(got.cookies.single.value, isEmpty);
      expect(seen, ['alice', 'alice', 'alice', true]);
      await pumpEventQueue();
      expect(told, ['alice', 'out alice']);
    },
  );

  group('a login whose user cannot be loaded for the answer', () {
    test('is refused', () async {
      isDown = true;
      var got = await send('POST', '/login', body: right);
      expect(got.status, 503);
      expect(got.cookies, isEmpty);
      await pumpEventQueue();
      expect(told, isEmpty);

      isDown = false;
      got = await send('POST', '/login', body: right);
      expect(got.status, 200);
      expect((json.decode(got.body) as Map)['data'], {'id': 'alice'});
      expect(got.cookies, hasLength(1));
      await pumpEventQueue();
      expect(told, ['alice']);
    });

    test('leaves the request as it was', () async {
      app.post('/caught', (RequestContext req, ResponseContext res) async {
        await req.parseBody();
        await expectLater(
          () => auth.authenticate('local')(req, res),
          throwsA(isA<AngelHttpException>()),
        );
        return [auth.currentUser(req)?.id, auth.currentToken(req)?.userId];
      });
      isDown = true;
      var got = await send('POST', '/caught', body: right);
      expect(got.body, '[null,null]');
      expect(got.cookies, isEmpty);
    });

    test('is not, if another answers', () async {
      app.post(
        '/callback',
        auth.authenticate(
          'local',
          AngelAuthOptions(callback: (req, res, jwt) => 'done'),
        ),
      );
      isDown = true;
      var got = await send('POST', '/callback', body: right);
      expect((got.status, got.body), (200, '"done"'));
      expect(got.cookies, hasLength(1));
    });
  });

  test('several Authorization headers are a 400', () async {
    var bearer = 'Bearer ${jwtOf('alice')}';
    const basic = 'Basic YWxpY2U6cmlnaHQ=';

    // An HttpClient sends only the last.
    Future<String> statusOf(
      String method,
      String path,
      List<String> authorizations,
    ) async {
      var socket = await Socket.connect(server.address, server.port);
      socket.write(
        [
          '$method $path HTTP/1.1',
          'Host: localhost',
          'Connection: close',
          'Accept: application/json',
          for (var value in authorizations) 'Authorization: $value',
          'Content-Type: application/json',
          'Content-Length: ${method == 'POST' ? right.length : 0}',
          '',
          if (method == 'POST') right else '',
        ].join('\r\n'),
      );
      var answer = await utf8.decodeStream(socket);
      socket.destroy();
      return answer.split(' ')[1];
    }

    for (var (method, path) in [
      ('GET', '/user'),
      ('GET', '/basic'),
      ('POST', '/login'),
      ('POST', '/auth/token'),
    ]) {
      expect(
        await statusOf(method, path, [bearer, basic]),
        '400',
        reason: path,
      );
    }
    expect(await statusOf('GET', '/user', [bearer]), '200');
    expect(await statusOf('POST', '/login', [basic]), '200');
  });

  test(
    'an OPTIONS request of several request methods is no preflight',
    () async {
      app
        ..options(
          '/user',
          (req, res) => 'ok',
          middleware: [requireAuthentication<User>()],
        )
        ..options(
          '/basic',
          (req, res) => 'ok',
          middleware: [forceBasicAuth<User>()],
        )
        ..options('/role', (req, res) => 'ok', middleware: [requireRole('a')]);
      const method = ('access-control-request-method', 'GET');
      for (var path in ['/user', '/basic', '/role']) {
        var got = await send('OPTIONS', path, headers: [method]);
        expect(got.status, 204, reason: path);
        got = await send('OPTIONS', path, headers: [method, method]);
        expect(got.status, 401, reason: path);
      }
      var got = await send(
        'OPTIONS',
        '/user',
        headers: [
          method,
          method,
          ('authorization', 'Bearer ${jwtOf('alice')}'),
        ],
      );
      expect((got.status, got.body), (200, '"ok"'));
    },
  );

  for (var allowCookie in [true, false]) {
    for (var isKnown in [false, true]) {
      test('a login of a payload that is no JSON '
          '${allowCookie ? 'leaves the request as it was' : 'needs no JWT'}'
          '${allowCookie ? '' : ', without a cookie'}'
          '${isKnown ? ', of a user' : ''}', () async {
        var other = Angel();
        auth = AngelAuth<User>(
          jwtKey: key,
          serializer: (user) => user.id,
          deserializer: User.new,
          allowCookie: allowCookie,
          enforceIp: false,
        );
        auth.onLogin.listen((user) => told.add(user.id));
        await other.configure(auth.configureServer);
        other.get('/', (RequestContext req, ResponseContext res) async {
          if (isKnown) {
            req.container!.registerSingleton<User>(const User('bob'));
          }
          Object? error;
          try {
            await auth.login(
              AuthToken(userId: 'bob', payload: {'since': DateTime.now()}),
              req,
              res,
            );
          } catch (e) {
            error = e;
          }
          await pumpEventQueue();
          return [
            error is JsonUnsupportedObjectError,
            auth.currentUser(req)?.id,
            auth.currentToken(req)?.userId,
            res.cookies.length,
            ...told,
          ];
        });
        await server.close(force: true);
        server = await AngelHttp(other, useZone: false).startServer();
        var got = await send('GET', '/');
        expect(
          json.decode(got.body),
          allowCookie
              ? [true, isKnown ? 'bob' : null, null, 0]
              : [false, 'bob', 'bob', 0, 'bob'],
        );
      });
    }
  }

  group('the body of a login', () {
    for (var (name, body, type, isChunked, status) in [
      ('of malformed JSON', '{bad', 'application/json', false, 400),
      ('of malformed JSON, chunked', '{bad', 'application/json', true, 400),
      (
        'of a malformed form',
        'username=%zz',
        'application/x-www-form-urlencoded',
        false,
        400,
      ),
      ('that is empty', '', 'application/json', false, 401),
      ('of a list', '[1]', 'application/json', false, 401),
      ('of text', 'x', 'text/plain', false, 401),
      (
        'of a wrong password',
        '{"username":"a"}',
        'application/json',
        false,
        401,
      ),
    ]) {
      test('$name is a $status', () async {
        var got = await send(
          'POST',
          '/login',
          body: body,
          type: type,
          isChunked: isChunked,
        );
        expect(got.status, status, reason: got.body);

        // A browser is asked for a password anyway.
        got = await send(
          'POST',
          '/forced',
          body: body,
          type: type,
          isChunked: isChunked,
        );
        expect(got.status, 401);
        expect(got.headers.value('www-authenticate'), startsWith('Basic '));
      });
    }

    test('that is too large is a 413', () async {
      app.fallback((req, res) => true);
      app.post(
        '/small',
        auth.authenticate('local'),
        middleware: [
          (RequestContext req, res) {
            req.maxBodySize = 10;
            return true;
          },
        ],
      );
      expect((await send('POST', '/small', body: right)).status, 413);
    });

    test('that a handler has read is no login, and no crash', () async {
      app.post(
        '/read',
        auth.authenticate('local'),
        middleware: [
          (RequestContext req, res) async {
            await req.body!.drain<void>();
            return true;
          },
        ],
      );
      expect((await send('POST', '/read', body: right)).status, 401);
    });
  });

  group('a very long lifeSpan', () {
    const latest = 8640000000000000;
    for (var lifeSpan in <num>[
      9000000000000000,
      10000000000000000,
      9223372036854775807,
      1e300,
      double.infinity,
    ]) {
      test('of $lifeSpan ends at the latest date', () async {
        var token = AuthToken(userId: 'alice', lifeSpan: lifeSpan);
        expect(token.isExpired(), isFalse);
        expect(token.expiresAt!.millisecondsSinceEpoch, latest);
        var jwt = token.serialize(auth.hmac);
        expect(AuthToken.parse(jwt).isExpired(), isFalse);
        var got = await send(
          'GET',
          '/user',
          headers: [('authorization', 'Bearer $jwt')],
        );
        expect(got.status, 200);
      });

      if (!lifeSpan.isFinite) continue;
      test('of $lifeSpan is a jwtLifeSpan', () async {
        await server.close(force: true);
        await start(
          jwtLifeSpan: lifeSpan,
          reviveGracePeriod: const Duration(days: 7),
        );
        var got = await send('POST', '/login', body: right);
        expect(got.status, 200, reason: got.body);
        var cookie = got.cookies.single;
        expect(cookie.maxAge, const Duration(days: 400).inSeconds);
        got = await send(
          'GET',
          '/user',
          headers: [('cookie', 'token=${cookie.value}')],
        );
        expect(got.status, 200);
        expect(
          auth.protectCookie(Cookie('a', '')).maxAge,
          const Duration(days: 400).inSeconds,
        );
      });
    }

    test('that is infinite the other way has expired', () {
      var token = AuthToken(userId: 'a', lifeSpan: double.negativeInfinity);
      expect(token.isExpired(), isTrue);
      expect(token.serialize(auth.hmac), isNotEmpty);
    });

    test('that is not finite is not one of AngelAuth', () {
      for (var value in [double.infinity, double.nan]) {
        expect(() => authOf(jwtLifeSpan: value), throwsArgumentError);
        expect(() => authOf(maxRenewedLifeSpan: value), throwsArgumentError);
      }
    });
  });

  for (var claims in [
    '"iat":1e300',
    '"iat":-1e300',
    '"iat":1e999',
    '"iat":8640000000001',
    '"iat":0,"exp":1e307',
    '"iat":"nope"',
  ]) {
    test('a JWT of $claims is a 401', () async {
      var data = 'e30.${base64Url.encode(utf8.encode('{"sub":"1",$claims}'))}';
      var signature = base64Url.encode(auth.hmac.convert(data.codeUnits).bytes);
      var jwt = '$data.$signature';
      expect(
        () => AuthToken.parse(jwt),
        throwsA(
          isA<AngelHttpException>().having((e) => e.statusCode, 'status', 401),
        ),
      );
      var got = await send(
        'GET',
        '/user',
        headers: [('authorization', 'Bearer $jwt')],
      );
      expect(got.status, 401);
    });
  }

  for (var (name, unit, isWarned) in [
    ('of ASCII', 'a', false),
    ('of Latin-1', '\u00e9', false),
    ('beyond Latin-1', '\u4e00', true),
  ]) {
    test('a jwtKey $name is ${isWarned ? '' : 'not '}warned about', () async {
      var warnings = <String>[];
      var sub = Logger('AngelAuth').onRecord
          .where((record) => record.level >= Level.WARNING)
          .listen((record) => warnings.add(record.message));
      authOf(jwtKey: unit * 32);
      await sub.cancel();
      expect(warnings, isWarned ? [contains('Latin-1')] : isEmpty);
    });
  }

  // As the README says, for a second factor.
  for (var isIn in [false, true]) {
    test('a tokenCallback that answers itself sets ${isIn ? 'the' : 'no'} '
        'cookie ${isIn ? 'by a login' : 'otherwise'}', () async {
      app.post(
        '/second',
        auth.authenticate(
          'local',
          AngelAuthOptions(
            tokenCallback: (req, res, token, user) async {
              if (isIn) await auth.login(token, req, res);
              return {'needs': 'code'};
            },
          ),
        ),
      );
      var got = await send('POST', '/second', body: right);
      expect((got.status, got.body), (200, '{"needs":"code"}'));
      expect(got.cookies, hasLength(isIn ? 1 : 0));
    });
  }
}
