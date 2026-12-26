import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'regression_test.dart' show Got, User, login, send;

const key = '0123456789abcdef0123456789abcdef';

/// The payload of a JWT issued in place of another, and the key of JWTs.
void main() {
  group('a JWT issued in place of another', () {
    late Angel app;
    late AngelAuth<User> auth;
    late Set<String> roles;
    late List<String> renewed;
    FutureOr<Map<String, dynamic>> Function(User user, AuthToken token)? renew;
    void Function(AuthToken token)? tokenCallback;

    setUp(() async {
      roles = {'admin'};
      renewed = [];
      renew = (user, token) {
        renewed.add('${user.id} ${token.userId}');
        return {...token.payload, 'roles': user.roles.toList()};
      };
      tokenCallback = null;
    });

    Future<void> start({bool isSet = true}) async {
      app = Angel();
      auth = AngelAuth<User>(
        jwtKey: key,
        serializer: (user) => user.id,
        deserializer: (id) => User(id, roles),
        authoritiesOf: (user, token) => Authorities.fromClaims(token.payload),
        renewPayload: isSet ? (user, token) => renew!(user, token) : null,
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) =>
            password == 'right' ? User(username!, roles) : null,
      );
      await app.configure(auth.configureServer);
      app
        ..get('/admin', (req, res) => 'ok', middleware: [requireRole('admin')])
        ..post(
          '/login',
          auth.authenticate(
            'local',
            AngelAuthOptions(
              tokenCallback: (req, res, token, user) {
                // Only adds a role, as one that is not told of a renewal.
                if (roles.contains('admin')) token.payload['roles'] = ['admin'];
                tokenCallback?.call(token);
              },
            ),
          ),
          middleware: [
            (RequestContext req, res) async {
              if (auth.getJwt(req) != null) {
                await req.container!.makeAsync<User>();
              }
              return true;
            },
          ],
        );
    }

    String jwtOf(Map<String, dynamic> payload) => AuthToken(
      userId: 'alice',
      lifeSpan: 60000,
      payload: payload,
    ).serialize(auth.hmac);

    String cookieOf(Got got) =>
        got.cookies.singleWhere((cookie) => cookie.name == 'token').value;

    for (var path in ['/auth/token', '/login']) {
      Future<Got> renewAt(String jwt) => send(
        app,
        'POST',
        path,
        cookie: jwt,
        body: path == '/login' ? login('alice') : null,
      );

      test(
        'has the roles of the user since, of renewPayload, at $path',
        () async {
          await start();
          var jwt = jwtOf({
            'roles': ['admin'],
            'tenant': 'red',
          });
          expect((await send(app, 'GET', '/admin', cookie: jwt)).status, 200);

          roles = {'editor'};
          var got = await renewAt(jwt);
          expect(got.status, 200, reason: got.body);
          var token = AuthToken.validate(cookieOf(got), auth.hmac);
          expect(token.payload, {
            'roles': ['editor'],
            'tenant': 'red',
          });
          expect(token.lifeSpan, closeTo(60000, 1));
          expect(renewed, ['alice alice']);
          got = await send(app, 'GET', '/admin', cookie: cookieOf(got));
          expect(got.status, 403);
        },
      );

      test('keeps the payload without a renewPayload, at $path', () async {
        await start(isSet: false);
        roles = {};
        var got = await renewAt(jwtOf({'tenant': 'red'}));
        expect(AuthToken.parse(cookieOf(got)).payload, {'tenant': 'red'});
      });

      test('is not issued if renewPayload throws, at $path', () async {
        await start();
        renew = (user, token) => throw AngelHttpException.unavailable();
        var got = await renewAt(jwtOf({}));
        expect(got.status, 503);
        expect(got.cookies, isEmpty);
      });
    }

    test('may be changed by a tokenCallback, whatever map it is', () async {
      await start();
      roles = {};
      renew = (user, token) async => const <String, List<String>>{'groups': []};
      tokenCallback = (token) {
        (token.payload['groups'] as List).add(1);
        token.payload['tenant'] = 'red';
      };
      var got = await send(
        app,
        'POST',
        '/login',
        cookie: jwtOf({}),
        body: login('alice'),
      );
      expect(got.status, 200, reason: got.body);
      expect(AuthToken.parse(cookieOf(got)).payload, {
        'groups': [1],
        'tenant': 'red',
      });
    });

    test('is not of a new login', () async {
      await start();
      var got = await send(app, 'POST', '/login', body: login('alice'));
      expect(got.status, 200, reason: got.body);
      expect(renewed, isEmpty);
    });

    test('renewPayload changes no token of the request', () async {
      await start();
      renew = (user, token) {
        (token.payload['roles'] as List).clear();
        throw AngelHttpException.unavailable();
      };
      app.post('/', (RequestContext req, ResponseContext res) async {
        await req.container!.makeAsync<User>();
        await expectLater(
          () => auth.authenticate('local')(req, res),
          throwsA(isA<AngelHttpException>()),
        );
        return (await req.authorities).roles.join();
      });
      var jwt = jwtOf({
        'roles': ['admin'],
      });
      expect((await send(app, 'POST', '/', cookie: jwt)).body, '"admin"');
    });

    test('is not issued after a logout while renewPayload ran', () async {
      await start();
      var isRunning = Completer<void>(), isDone = Completer<void>();
      renew = (user, token) async {
        isRunning.complete();
        await isDone.future;
        return token.payload;
      };
      app.post('/', (RequestContext req, ResponseContext res) async {
        await req.parseBody();
        await req.container!.makeAsync<User>();
        var pending = expectLater(
          () => auth.authenticate('local')(req, res),
          throwsA(
            isA<AngelHttpException>().having(
              (e) => e.statusCode,
              'status',
              401,
            ),
          ),
        );
        await isRunning.future;
        await auth.logout()(req, res);
        isDone.complete();
        await pending;
        return [auth.isLoggedOut(req)];
      });
      var got = await send(
        app,
        'POST',
        '/',
        cookie: jwtOf({}),
        body: login('alice', 'wrong'),
      );
      expect(got.body, '[true]');
    });
  });

  group('a renewal by authenticate, while the request gets another user,', () {
    for (var (name, change, expected)
        in <
          (
            String,
            FutureOr<Object?> Function(
              AngelAuth<User>,
              RequestContext,
              ResponseContext,
            ),
            String,
          )
        >[
          (
            'by a logout and a signIn',
            (auth, req, res) async {
              await auth.logout()(req, res);
              auth.signIn(req, AuthToken(userId: 'bob'), const User('bob'));
              return null;
            },
            'bob',
          ),
          (
            'by a logout and a login',
            (auth, req, res) async {
              await auth.logout()(req, res);
              return auth.loginById('bob', req, res);
            },
            'bob',
          ),
          (
            'by a signIn',
            (auth, req, res) =>
                auth.signIn(req, AuthToken(userId: 'bob'), const User('bob')),
            'bob',
          ),
          (
            'by a handler',
            (auth, req, res) =>
                req.container!.replaceSingleton<User>(const User('bob')),
            'bob',
          ),
          ('by nothing', (auth, req, res) => null, 'alice'),
        ]) {
      for (var isRegistered in [false, true]) {
        for (var waitsFor in [
          'serializer',
          if (!isRegistered) 'renewPayload',
        ]) {
          test('$name, is of that one: '
              '${isRegistered ? 'a registered user' : 'that of a JWT'}, '
              '$waitsFor', () async {
            Completer<void>? serializing, renewing;
            var app = Angel();
            var auth = AngelAuth<User>(
              jwtKey: key,
              serializer: (user) async {
                await serializing?.future;
                return user.id;
              },
              deserializer: User.new,
              renewPayload: (user, token) async {
                await renewing?.future;
                return {'of': user.id};
              },
              enforceIp: false,
            );
            auth.strategies['local'] = LocalAuthStrategy(
              (username, password) => null,
            );
            await app.configure(auth.configureServer);
            app.post('/', (RequestContext req, ResponseContext res) async {
              await req.parseBody();
              isRegistered
                  ? req.container!.registerFactory<User>((_) => User('alice'))
                  : await req.container!.makeAsync<User>();
              var isWaiting = Completer<void>();
              waitsFor == 'serializer'
                  ? serializing = isWaiting
                  : renewing = isWaiting;
              late AuthToken issued;
              var pending = Future.sync(
                () => auth.authenticate(
                  'local',
                  AngelAuthOptions(
                    callback: (req, res, jwt) =>
                        issued = AuthToken.validate(jwt, auth.hmac),
                  ),
                )(req, res),
              );
              await pumpEventQueue();
              serializing = renewing = null;
              await change(auth, req, res);
              isWaiting.complete();
              await pending;
              return [
                issued.userId,
                auth.currentUser(req)?.id,
                auth.currentToken(req)?.userId,
                for (var cookie in res.cookies)
                  AuthToken.validate(cookie.value, auth.hmac).userId,
              ];
            });
            var got = await send(
              app,
              'POST',
              '/',
              cookie: isRegistered
                  ? null
                  : AuthToken(
                      userId: 'alice',
                      lifeSpan: 60000,
                    ).serialize(auth.hmac),
              body: login('alice', 'wrong'),
            ).timeout(const Duration(seconds: 5));
            expect(got.status, 200, reason: got.body);
            expect(json.decode(got.body), List.filled(4, expected));
          });
        }
      }
    }
  });

  group('the token cookie of POST /auth/token', () {
    late HttpServer server;
    late AngelAuth<User> auth;
    late HttpClient client;

    setUp(() async {
      var app = Angel();
      auth = AngelAuth<User>(
        jwtKey: key,
        serializer: (user) => user.id,
        deserializer: User.new,
        allowTokenInQuery: true,
        enforceIp: false,
      );
      await app.configure(auth.configureServer);
      server = await AngelHttp(app, useZone: false).startServer();
      client = HttpClient();
    });

    tearDown(() async {
      client.close(force: true);
      await server.close(force: true);
    });

    const form = 'application/x-www-form-urlencoded';
    for (var (name, type, sentIn, isSet) in [
      ('a form', form, 'body', false),
      ('a multipart form', 'multipart/form-data; boundary=x', 'body', false),
      ('JSON', 'application/json', 'body', true),
      ('the query, of a form', form, 'query', false),
      ('the query, of no content type', null, 'query', false),
      ('the query, of JSON', 'application/json', 'query', true),
      ('the cookie, of a form', form, 'cookie', true),
      ('the cookie, of no content type', null, 'cookie', true),
      ('a header, of a form', form, 'header', true),
      // As a browser adds it itself, of a password it asked for.
      ('a form, beside a Basic header', form, 'body', false),
      ('a form, beside a Bearer header of none', form, 'body', false),
      ('JSON, beside a Basic header', 'application/json', 'body', true),
    ]) {
      test('is ${isSet ? '' : 'not '}set of a JWT of $name', () async {
        var jwt = AuthToken(
          userId: 'mallory',
          lifeSpan: 60000,
        ).serialize(auth.hmac);
        var request = await client.postUrl(
          Uri(
            scheme: 'http',
            host: server.address.address,
            port: server.port,
            path: '/auth/token',
            queryParameters: sentIn == 'query' ? {'token': jwt} : null,
          ),
        );
        if (type != null) request.headers.set('content-type', type);
        if (sentIn == 'cookie') request.cookies.add(Cookie('token', jwt));
        if (sentIn == 'header') {
          request.headers.set('authorization', 'Bearer $jwt');
        }
        if (name.contains('Basic')) {
          request.headers.set('authorization', 'Basic YWxpY2U6cmlnaHQ=');
        } else if (name.contains('Bearer')) {
          request.headers.set('authorization', 'Bearer ');
        }
        if (sentIn == 'body') {
          request.write(switch (type) {
            'application/json' => json.encode({'token': jwt}),
            form => 'token=${Uri.encodeQueryComponent(jwt)}',
            _ =>
              '--x\r\nContent-Disposition: form-data; name="token"\r\n\r\n'
                  '$jwt\r\n--x--\r\n',
          });
        } else if (type == 'application/json') {
          request.write('{}');
        }
        var response = await request.close();
        var body = await utf8.decodeStream(response);
        expect(response.statusCode, 200, reason: body);
        // The client gets the new JWT either way.
        var token = (json.decode(body) as Map)['token'] as String;
        expect(AuthToken.validate(token, auth.hmac).userId, 'mallory');
        expect(response.cookies, hasLength(isSet ? 1 : 0));
      });
    }
  });

  group('the token cookie of authenticate', () {
    late Angel app;
    late AngelAuth<User> auth;

    String jwtOf(String id) =>
        AuthToken(userId: id, lifeSpan: 60000).serialize(auth.hmac);

    setUp(() async {
      app = Angel();
      auth = AngelAuth<User>(
        jwtKey: key,
        serializer: (user) => user.id,
        deserializer: User.new,
        allowTokenInQuery: true,
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) => password == 'right' ? User(username!) : null,
      );
      await app.configure(auth.configureServer);
      var signIn = auth.authenticate('local');
      Future<bool> read(RequestContext req, ResponseContext res) async {
        await auth.findUser(req);
        if (auth.currentUser(req) == null && auth.getJwt(req) != null) {
          await req.container!.makeAsync<User>();
        }
        return true;
      }

      bool register(RequestContext req, ResponseContext res) {
        var id = req.headers!.value('x-user')!;
        req.container!.registerSingleton<User>(User(id));
        return true;
      }

      // One that reads the JWT itself.
      bool find(RequestContext req, ResponseContext res) {
        req.container!.registerLazySingleton<Future<User>>(
          (container) async =>
              User((await container.makeAsync<AuthToken>()).userId),
        );
        return true;
      }

      app
        ..post('/login', signIn)
        ..get('/read', signIn, middleware: [read])
        ..post('/read', signIn, middleware: [read])
        ..post('/registered', signIn, middleware: [register])
        ..post('/found', signIn, middleware: [find, read]);
    });

    for (var (name, method, path, user, sentIn, isJson, expected)
        in <(String, String, String, String?, String, bool, String?)>[
          ('the query', 'POST', '/read', null, 'query', false, null),
          ('the query, of a link', 'GET', '/read', null, 'query', false, null),
          (
            'the query, of a Future that reads it',
            'POST',
            '/found',
            null,
            'query',
            false,
            null,
          ),
          (
            'the query, of a registered user of it',
            'POST',
            '/registered',
            'mallory',
            'query',
            false,
            null,
          ),
          (
            'the query, of a registered user of another',
            'POST',
            '/registered',
            'alice',
            'query',
            false,
            'alice',
          ),
          (
            'the query, of JSON',
            'POST',
            '/read',
            null,
            'query',
            true,
            'mallory',
          ),
          ('the cookie', 'POST', '/read', null, 'cookie', false, 'mallory'),
          ('a header', 'POST', '/read', null, 'header', false, 'mallory'),
          // The credentials are what counts, not the JWT.
          ('the query, not read', 'POST', '/login', null, 'query', true, 'bob'),
        ]) {
      test('is ${expected == null ? 'not ' : ''}set, of a JWT of '
          '$name', () async {
        var jwt = jwtOf('mallory');
        var got = await send(
          app,
          method,
          sentIn == 'query'
              ? '$path?token=${Uri.encodeQueryComponent(jwt)}'
              : path,
          headers: {
            'x-user': ?user,
            if (sentIn == 'header') 'authorization': 'Bearer $jwt',
          },
          cookie: sentIn == 'cookie' ? jwt : null,
          body: isJson ? login('bob') : null,
        );
        expect(got.status, 200, reason: got.body);
        var token = (json.decode(got.body) as Map)['token'] as String;
        expect(
          AuthToken.validate(token, auth.hmac).userId,
          expected ?? 'mallory',
        );
        expect(
          [
            for (var cookie in got.cookies)
              AuthToken.validate(cookie.value, auth.hmac).userId,
          ],
          [?expected],
        );
      });
    }
  });

  group('jwtKey', () {
    AngelAuth<User> of(String? key) => AngelAuth<User>(
      jwtKey: key,
      serializer: (user) => user.id,
      deserializer: User.new,
    );

    test('may not be empty', () => expect(() => of(''), throwsArgumentError));

    for (var (name, value, isWarned) in [
      ('none', null, false),
      ('one of 32 characters', key, false),
      ('a shorter one', key.substring(1), true),
    ]) {
      test('$name is ${isWarned ? '' : 'not '}warned about', () async {
        var warnings = <String>[];
        var sub = Logger('AngelAuth').onRecord
            .where((record) => record.level >= Level.WARNING)
            .listen((record) => warnings.add(record.message));
        of(value);
        await sub.cancel();
        expect(warnings, hasLength(isWarned ? 1 : 0));
        // Never the key itself.
        if (isWarned) expect(warnings.single, isNot(contains(value!)));
      });
    }
  });
}
