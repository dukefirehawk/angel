import 'dart:convert';
import 'dart:io';

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_mock_request/angel3_mock_request.dart';
import 'package:test/test.dart';

import 'regression_test.dart' show Got, User, send;

const key = '0123456789abcdef0123456789abcdef';

AngelAuth<User> authOf({String jwtKey = key, bool enforceIp = true}) =>
    AngelAuth<User>(
      jwtKey: jwtKey,
      serializer: (user) => user.id,
      deserializer: (id) =>
          id == 'gone' ? throw AngelHttpException.notFound() : User(id),
      allowTokenInQuery: true,
      enforceIp: enforceIp,
    );

/// The tokens that `login` takes, cookies that sign no one in, and the lifespan
/// of cookies.
void main() {
  late Angel app;
  late AngelAuth<User> auth;
  late String ip;

  Future<void> start({bool enforceIp = true}) async {
    app = Angel();
    auth = authOf(enforceIp: enforceIp);
    auth.strategies['basic'] = LocalAuthStrategy(
      (username, password) => password == 'right' ? User(username!) : null,
      allowBasic: true,
    );
    await app.configure(auth.configureServer);
    app
      ..get('/ip', (RequestContext req, res) => [req.ip])
      ..get(
        '/user',
        (RequestContext req, res) => req.container!.makeAsync<User>(),
        middleware: [requireAuthentication<User>()],
      )
      ..get('/basic', (req, res) => 'ok', middleware: [forceBasicAuth<User>()])
      ..post('/exchange', (RequestContext req, ResponseContext res) async {
        await req.parseBody();
        var jwt = req.bodyAsMap['jwt'] as String;
        Object? status;
        try {
          await auth.login(AuthToken.validate(jwt, auth.hmac), req, res);
        } on AngelHttpException catch (e) {
          status = e.statusCode;
        }
        return [status, auth.currentUser(req)?.id];
      });
    ip = (json.decode((await send(app, 'GET', '/ip')).body) as List).single;
  }

  setUp(start);

  AuthToken tokenOf(String id, {String? of, bool isExpired = false}) =>
      AuthToken(
        userId: id,
        ipAddress: of ?? ip,
        lifeSpan: 60000,
        issuedAt: isExpired ? DateTime.utc(2020) : null,
      );

  String? cookieOf(Got got) =>
      got.cookies.where((cookie) => cookie.name == 'token').firstOrNull?.value;

  group('login', () {
    for (var (name, of, isExpired, enforceIp, isIn) in [
      ('that is valid', null, false, true, true),
      ('that has expired', null, true, true, false),
      ('that has expired, without enforceIp', null, true, false, false),
      ('of another IP address', '9.9.9.9', false, true, false),
      ('of another, without enforceIp', '9.9.9.9', false, false, true),
    ]) {
      test('${isIn ? 'takes' : 'refuses'} a token $name', () async {
        await start(enforceIp: enforceIp);
        var token = tokenOf('alice', of: of, isExpired: isExpired);
        var got = await send(
          app,
          'POST',
          '/exchange',
          body: {'jwt': token.serialize(auth.hmac)},
        );
        expect(json.decode(got.body), isIn ? [null, 'alice'] : [401, null]);
        expect(got.cookies, hasLength(isIn ? 1 : 0));
        if (isIn) {
          got = await send(app, 'GET', '/user', cookie: cookieOf(got));
          expect(got.body, '{"id":"alice"}');
        }
      });
    }

    for (var isCallback in [false, true]) {
      test('of a token without an IP address lasts'
          '${isCallback ? ', in a tokenCallback' : ''}', () async {
        app.post(
          '/own',
          isCallback
              ? auth.authenticate(
                  'basic',
                  AngelAuthOptions(
                    tokenCallback: (req, res, token, user) =>
                        auth.login(AuthToken(userId: user.id), req, res),
                  ),
                )
              : (RequestContext req, ResponseContext res) async {
                  await auth.login(AuthToken(userId: 'alice'), req, res);
                  return {'token': cookieFrom(res)};
                },
        );
        var got = await send(
          app,
          'POST',
          '/own',
          headers: {
            'authorization': 'Basic ${base64.encode('alice:right'.codeUnits)}',
          },
        );
        expect(got.status, 200, reason: got.body);
        // The JWT of the answer, too.
        var ofBody = (json.decode(got.body) as Map)['token'] as String;
        for (var jwt in [cookieOf(got), ofBody]) {
          expect((await send(app, 'GET', '/user', cookie: jwt)).status, 200);
        }
      });
    }

    test('of one token, of several IP addresses, lasts for each', () async {
      var token = AuthToken(
        userId: 'guest',
        payload: {
          'tags': ['a'],
        },
      );
      app.post('/own', (RequestContext req, ResponseContext res) async {
        await auth.login(token, req, res);
        (auth.currentToken(req)!.payload['tags'] as List).add('b');
        return 'ok';
      });
      for (var from in ['1.1.1.1', '2.2.2.2']) {
        var rq = MockHttpRequest('POST', Uri.parse('/own'))
          ..connectionInfo = MockHttpConnectionInfo(
            remoteAddress: InternetAddress(from),
          );
        await rq.close();
        await AngelHttp(app).handleRequest(rq);
        expect(rq.response.statusCode, 200);
        var jwt = rq.response.cookies.single.value;
        expect(AuthToken.validate(jwt, auth.hmac).ipAddress, from);
      }
      expect(token.ipAddress, isNull);
      expect(token.payload, {
        'tags': ['a'],
      });
    });

    test('adds no IP address without enforceIp', () async {
      await start(enforceIp: false);
      var token = AuthToken(userId: 'alice');
      app.post('/own', (RequestContext req, ResponseContext res) async {
        await auth.login(token, req, res);
        return 'ok';
      });
      await send(app, 'POST', '/own');
      expect(token.ipAddress, isNull);
    });
  });

  group('a token cookie', () {
    String cookie(String kind) => switch (kind) {
      'that has expired' => tokenOf(
        'bob',
        isExpired: true,
      ).serialize(auth.hmac),
      'of another key' => tokenOf(
        'bob',
      ).serialize(authOf(jwtKey: key.split('').reversed.join()).hmac),
      'of another IP address' => tokenOf(
        'bob',
        of: '9.9.9.9',
      ).serialize(auth.hmac),
      'of a deleted user' => tokenOf('gone').serialize(auth.hmac),
      'that is malformed' => 'abc',
      _ => tokenOf('bob').serialize(auth.hmac),
    };

    for (var kind in [
      'that has expired',
      'of another key',
      'of another IP address',
      'of a deleted user',
      'that is malformed',
    ]) {
      test('$kind has forceBasicAuth ask for a password', () async {
        var got = await send(app, 'GET', '/basic', cookie: cookie(kind));
        expect(got.status, 401);
        expect(got.headers.value('www-authenticate'), startsWith('Basic '));

        // Not a client that sent the JWT itself.
        got = await send(
          app,
          'GET',
          '/basic',
          headers: {'authorization': 'Bearer ${cookie(kind)}'},
        );
        expect(got.status, 401);
        expect(got.headers.value('www-authenticate'), 'Bearer');
      });

      if (kind == 'of a deleted user') continue;

      test('$kind gives way to a JWT of the query', () async {
        var jwt = tokenOf('alice').serialize(auth.hmac);
        var got = await send(
          app,
          'GET',
          '/user?token=${Uri.encodeQueryComponent(jwt)}',
          cookie: cookie(kind),
        );
        expect(got.body, '{"id":"alice"}');
      });

      test('$kind gives way to a JWT of the body, to renew', () async {
        var got = await send(
          app,
          'POST',
          '/auth/token',
          cookie: cookie(kind),
          body: {'token': tokenOf('alice').serialize(auth.hmac)},
        );
        expect(got.status, 200, reason: got.body);
        expect(AuthToken.parse(cookieOf(got)!).userId, 'alice');

        got = await send(app, 'POST', '/auth/token', cookie: cookie(kind));
        expect(got.status, 401);
      });
    }

    test('that is valid goes before both', () async {
      var jwt = tokenOf('alice').serialize(auth.hmac);
      var got = await send(
        app,
        'GET',
        '/user?token=${Uri.encodeQueryComponent(jwt)}',
        cookie: cookie('valid'),
      );
      expect(got.body, '{"id":"bob"}');
      got = await send(
        app,
        'POST',
        '/auth/token',
        cookie: cookie('valid'),
        body: {'token': jwt},
      );
      expect(AuthToken.parse(cookieOf(got)!).userId, 'bob');
    });
  });

  group('a lifeSpan', () {
    for (var (lifeSpan, isValid) in <(num, bool)>[
      (-1, true),
      (60000, true),
      (0, false),
      (-0.5, false),
      (-2, false),
      (-86400000, false),
    ]) {
      test('of $lifeSpan is ${isValid ? 'valid' : 'expired'}', () async {
        var token = AuthToken(
          userId: 'alice',
          ipAddress: ip,
          lifeSpan: lifeSpan,
        );
        expect(token.isExpired(), !isValid);
        expect(token.toJson().containsKey('exp'), lifeSpan != -1);
        var jwt = token.serialize(auth.hmac);
        var status = isValid ? 200 : 401;
        expect((await send(app, 'GET', '/user', cookie: jwt)).status, status);
        var got = await send(app, 'POST', '/auth/token', cookie: jwt);
        expect(got.status, status);

        app.post(
          '/login',
          auth.authenticate(
            'basic',
            AngelAuthOptions(
              tokenCallback: (req, res, token, user) {
                token.lifeSpan = lifeSpan;
              },
            ),
          ),
        );
        got = await send(
          app,
          'POST',
          '/login',
          headers: {
            'authorization': 'Basic ${base64.encode('alice:right'.codeUnits)}',
          },
        );
        var cookie = got.cookies.single;
        expect(cookie.maxAge, isValid ? greaterThan(0) : 0);
        got = await send(app, 'GET', '/user', cookie: cookie.value);
        expect(got.status, status);
      });
    }

    for (var (lifeSpan, isRefused) in [
      (-1, false),
      (0, false),
      (null, false),
      (-2, true),
      (-86400000, true),
    ]) {
      test('of $lifeSpan is ${isRefused ? 'not ' : ''}one of AngelAuth', () {
        var matcher = isRefused ? throwsArgumentError : returnsNormally;
        AngelAuth<User> of({num? jwtLifeSpan, num? maxRenewedLifeSpan}) =>
            AngelAuth<User>(
              jwtKey: key,
              serializer: (user) => user.id,
              deserializer: User.new,
              jwtLifeSpan: jwtLifeSpan,
              maxRenewedLifeSpan: maxRenewedLifeSpan,
            );
        expect(() => of(jwtLifeSpan: lifeSpan), matcher);
        expect(() => of(maxRenewedLifeSpan: lifeSpan), matcher);
      });
    }
  });

  group('onLogout, if a Future of a user fails,', () {
    for (var (name, error) in <(String, Object Function())>[
      ('with a 503', AngelHttpException.unavailable),
      ('with an Error', () => StateError('down')),
    ]) {
      for (var isRead in [false, true]) {
        test('$name, is ${isRead ? '' : 'not '}told of the user of a JWT that '
            'was ${isRead ? '' : 'not '}read', () async {
          var out = <String>[];
          auth.onLogout.listen((user) => out.add(user.id));
          app.post('/logout', (RequestContext req, ResponseContext res) async {
            req.container!.registerFactory<Future<User>>(
              (_) async => throw error(),
            );
            if (isRead) await req.container!.makeAsync<AuthToken>();
            await auth.logout()(req, res);
            return [auth.isLoggedOut(req)];
          });
          var got = await send(
            app,
            'POST',
            '/logout',
            cookie: tokenOf('bob').serialize(auth.hmac),
          );
          expect(got.body, '[true]');
          expect(cookieOf(got), isEmpty);
          await pumpEventQueue();
          expect(out, [if (isRead) 'bob']);
        });
      }
    }
  });

  group('protectCookie', () {
    test('keeps an expires', () {
      var expires = DateTime.utc(1970);
      var cookie = auth.protectCookie(Cookie('a', '')..expires = expires);
      expect((cookie.expires, cookie.maxAge), (expires, null));
    });

    test('keeps a maxAge', () {
      var cookie = auth.protectCookie(Cookie('a', '')..maxAge = 300);
      expect((cookie.expires, cookie.maxAge), (null, 300));
    });

    test('has a cookie of neither last as long as a JWT', () {
      var cookie = auth.protectCookie(Cookie('a', ''));
      expect(cookie.maxAge, 86400);
      expect(
        cookie.expires!.difference(DateTime.now()).inSeconds,
        closeTo(86400, 5),
      );
    });
  });
}

String cookieFrom(ResponseContext res) =>
    res.cookies.singleWhere((cookie) => cookie.name == 'token').value;
