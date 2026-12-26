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
  }) => AngelAuth<User>(
    jwtKey: jwtKey,
    serializer: (user) => user.id,
    deserializer: (id) =>
        isDown ? throw AngelHttpException.unavailable() : User(id),
    jwtLifeSpan: jwtLifeSpan,
    maxRenewedLifeSpan: maxRenewedLifeSpan,
    reviveGracePeriod: reviveGracePeriod,
    enforceIp: false,
  );

  Future<void> start({
    num? jwtLifeSpan,
    Duration reviveGracePeriod = Duration.zero,
  }) async {
    app = Angel();
    auth = authOf(
      jwtLifeSpan: jwtLifeSpan,
      reviveGracePeriod: reviveGracePeriod,
    );
    told = [];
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

    test('the first that can sign its user in counts', () async {
      var alice = jwtOf('alice'), bob = jwtOf('bob');
      var expired = jwtOf('bob', age: const Duration(hours: 1));
      for (var other in [stale(), expired, 'nope', '']) {
        expect(await user([other, alice]), '{"id":"alice"}');
        expect(await user([alice, other]), '{"id":"alice"}');
      }
      expect(await user([stale(), expired, alice]), '{"id":"alice"}');
      expect(await user([alice, bob]), '{"id":"alice"}');
      expect(await user([stale(), expired]), contains('401'));
    });

    test('or else the first that can be revived is', () async {
      await server.close(force: true);
      await start(reviveGracePeriod: const Duration(days: 1));
      var expired = jwtOf('alice', age: const Duration(hours: 1));
      var tooOld = jwtOf('bob', age: const Duration(days: 9));
      for (var jwts in [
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
