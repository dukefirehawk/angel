import 'dart:async';
import 'dart:convert';
import 'dart:io' show Cookie;

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_container/angel3_container.dart' show Container;
import 'package:angel3_framework/angel3_framework.dart';
import 'package:test/test.dart';

import 'regression_test.dart' show Got, User, login, send;

const users = {
  'alice': User('alice', {'admin'}),
  'bob': User('bob', {'editor'}, {'posts:write'}),
};

/// A caller that an app finds itself, as by an API key.
class ApiClient {
  final String id;
  ApiClient(this.id);
}

/// The user and the roles of a request over logins, logouts, refused logins
/// and the actions of a socket, of a typed and an untyped [AngelAuth].
void main() {
  sessions<User>('typed');
  sessions<dynamic>('untyped');

  for (var (kind, mounted, injected) in [
    for (var kind in ['singleton', 'factory', 'lazy singleton'])
      for (var mounted in [false, true])
        for (var injected in [false, true]) (kind, mounted, injected),
  ]) {
    test('a $kind of the ${mounted ? 'parent ' : ''}app is no user'
        '${injected ? ', once injected' : ''}', () async {
      var parent = Angel();
      var app = mounted ? Angel() : parent;
      var settings = <String, dynamic>{'id': 'settings'};
      switch (kind) {
        case 'singleton':
          parent.container.registerSingleton<Map<String, dynamic>>(settings);
        case 'factory':
          parent.container.registerFactory<Map<String, dynamic>>(
            (_) => {...settings},
          );
        default:
          parent.container.registerLazySingleton<Map<String, dynamic>>(
            (_) => {...settings},
          );
      }
      var auth = AngelAuth<Map<String, dynamic>>(
        jwtKey: 'key',
        serializer: (user) => user['id'] as String,
        deserializer: (id) => {'id': id},
        authoritiesOf: (user, token) => Authorities(roles: {'user'}),
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) => password == 'right' ? {'id': username} : null,
      );
      // The container of a request is a child of that of the parent.
      await parent.configure(auth.configureServer);
      // A lazy singleton is kept in the container that asks for it first.
      if (injected) {
        app.fallback((req, res) {
          expect(req.container!.make<Map<String, dynamic>>(), settings);
          return true;
        });
      }
      var posts = app.use('/posts', MapService()) as HookedService;
      posts.beforeAll(
        restrictToOwner(
          field: 'authorId',
          idOf: (Map<String, dynamic> user) => user['id'],
        ),
      );
      app
        ..get(
          '/user',
          (RequestContext req, res) =>
              req.container!.make<Map<String, dynamic>>(),
          middleware: [requireAuthentication<Map<String, dynamic>>()],
        )
        ..get('/role', (req, res) => 'ok', middleware: [requireRole('user')])
        ..post('/login', auth.authenticate('local'))
        ..post(
          '/refused',
          (req, res) => 'ok',
          middleware: [
            (req, res) async {
              var refused = auth.authenticate(
                'local',
                AngelAuthOptions(
                  tokenCallback: (req, res, token, user) =>
                      throw AngelHttpException.forbidden(),
                ),
              );
              await expectLater(
                () => refused(req, res),
                throwsA(isA<AngelHttpException>()),
              );
              return true;
            },
            requireAuthentication<Map<String, dynamic>>(),
          ],
        );
      if (mounted) parent.mount('/sub', app);
      var at = mounted ? '/sub' : '';

      for (var path in ['/user', '/role', '/posts']) {
        expect((await send(parent, 'GET', '$at$path')).status, 401);
      }
      var got = await send(
        parent,
        'POST',
        '$at/login',
        body: login('bob', 'wrong'),
      );
      expect(got.status, 401);
      expect(got.cookies, isEmpty);

      got = await send(parent, 'POST', '$at/refused', body: login('bob'));
      expect(got.status, 401);
      expect(got.cookies, isEmpty);

      got = await send(parent, 'POST', '$at/login', body: login('bob'));
      expect(got.status, 200);
      var jwt = got.cookies.single.value;
      got = await send(parent, 'GET', '$at/user', cookie: jwt);
      expect(got.body, '{"id":"bob"}');
      expect((await send(parent, 'GET', '$at/posts', cookie: jwt)).body, '[]');
    });
  }

  for (var lazy in [false, true]) {
    test('a ${lazy ? 'lazy singleton' : 'factory'} of the request is its user, '
        'and one of the app is not asked', () async {
      var app = Angel();
      app.container.registerFactory<User>((_) => fail('It ran.'));
      var auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
      );
      await app.configure(auth.configureServer);
      app
        ..fallback((req, res) {
          if (req.headers!.value('x-user') case var id?) {
            User make(_) => users[id]!;
            lazy
                ? req.container!.registerLazySingleton<User>(make)
                : req.container!.registerFactory<User>(make);
          }
          return true;
        })
        ..get(
          '/user',
          (RequestContext req, res) => req.container!.make<User>(),
          middleware: [requireAuthentication<User>()],
        );
      expect((await send(app, 'GET', '/user')).status, 401);
      var got = await send(app, 'GET', '/user', headers: {'x-user': 'alice'});
      expect(got.body, '{"id":"alice"}');
    });
  }

  group('findUser, of a request that has a user,', () {
    late Angel app;
    late AngelAuth<User> auth;

    setUp(() async {
      app = Angel();
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
        authoritiesOf: (user, token) => Authorities(roles: user.roles),
        enforceIp: false,
      );
      await app.configure(auth.configureServer);
    });

    Future<String> whoami(RequestContext req) async =>
        '${auth.currentUser(req)?.id} ${auth.currentToken(req)?.userId} '
        '${(await req.authorities).roles.join()}';

    /// What [handler] gives, of a request with alice as its `Future<User>`.
    Future<Object?> run(
      Future<Object?> Function(
        RequestContext req,
        ResponseContext res,
        Completer<User> alice,
      )
      handler,
    ) async {
      app.get('/', (RequestContext req, ResponseContext res) {
        var alice = Completer<User>();
        req.container!.registerSingleton<Future<User>>(alice.future);
        return handler(req, res, alice);
      });
      var got = await send(app, 'GET', '/');
      expect(got.status, 200, reason: got.body);
      return json.decode(got.body);
    }

    test('of a login, keeps it', () async {
      var got = await run((req, res, alice) async {
        alice.complete(users['alice']);
        await auth.login(AuthToken(userId: 'bob'), req, res);
        return '${await auth.findUser(req)} ${await whoami(req)}';
      });
      expect(got, 'true bob bob editor');
    });

    test('of a login made meanwhile, keeps it', () async {
      var got = await run((req, res, alice) async {
        var finding = auth.findUser(req);
        await auth.login(AuthToken(userId: 'bob'), req, res);
        alice.complete(users['alice']);
        return '${await finding} ${await whoami(req)}';
      });
      expect(got, 'true bob bob editor');
    });

    test('that a handler registered, keeps it', () async {
      var got = await run((req, res, alice) async {
        alice.complete(users['alice']);
        req.container!.registerSingleton<User>(users['bob']!);
        return '${await auth.findUser(req)} ${auth.currentUser(req)?.id}';
      });
      expect(got, 'true bob');
    });

    test('that was logged out meanwhile, finds none', () async {
      var got = await run((req, res, alice) async {
        var finding = auth.findUser(req);
        // Which waits for alice, to tell onLogout.
        var logout = auth.logout()(req, res);
        alice.complete(users['alice']);
        await logout;
        await finding;
        return '${await auth.findUser(req)} ${auth.currentUser(req)?.id}';
      });
      expect(got, 'false null');
    });

    test('finds it if there is none yet, once', () async {
      var got = await run((req, res, alice) async {
        alice.complete(users['alice']);
        return '${await auth.findUser(req)} ${await auth.findUser(req)} '
            '${auth.currentUser(req)?.id}';
      });
      expect(got, 'true true alice');
    });
  });

  group('the token cookie, with a grace period,', () {
    const grace = Duration(days: 7), short = 900000;
    late Angel app;

    Future<AngelAuth<User>> configure({
      num? jwtLifeSpan,
      Duration reviveGracePeriod = grace,
    }) async {
      app = Angel();
      var auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
        jwtLifeSpan: jwtLifeSpan,
        reviveGracePeriod: reviveGracePeriod,
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) => password == 'right' ? users[username] : null,
      );
      await app.configure(auth.configureServer);
      app
        ..post('/login', auth.authenticate('local'))
        ..post(
          '/short',
          auth.authenticate(
            'local',
            AngelAuthOptions(
              tokenCallback: (req, res, token, user) {
                token.lifeSpan = short;
              },
            ),
          ),
        )
        ..get(
          '/user',
          (RequestContext req, res) => req.container!.make<User>(),
          middleware: [requireAuthentication<User>()],
        );
      return auth;
    }

    void lasts(Got got, Duration time) {
      var cookie = got.cookies.singleWhere((c) => c.name == 'token');
      expect(cookie.maxAge, closeTo(time.inSeconds, 5));
      expect(
        cookie.expires!.difference(DateTime.now()).inSeconds,
        closeTo(time.inSeconds, 5),
      );
    }

    test('outlives its JWT by it, once logged in and once renewed', () async {
      var life = const Duration(milliseconds: short);
      await configure();
      var got = await send(app, 'POST', '/short', body: login('bob'));
      lasts(got, life + grace);
      var jwt = got.cookies.single.value;
      got = await send(app, 'POST', '/auth/token', cookie: jwt);
      lasts(got, life + grace);
    });

    test('of a JWT of the default lifespan too', () async {
      await configure(jwtLifeSpan: short);
      var got = await send(app, 'POST', '/login', body: login('bob'));
      lasts(got, const Duration(milliseconds: short) + grace);
    });

    test('lasts as long as its JWT without one', () async {
      await configure(reviveGracePeriod: Duration.zero);
      var got = await send(app, 'POST', '/short', body: login('bob'));
      lasts(got, const Duration(milliseconds: short));
    });

    test('of a JWT that expired signs no one in, but is renewed', () async {
      var auth = await configure();
      var jwt = AuthToken(
        userId: 'bob',
        lifeSpan: short,
        issuedAt: DateTime.now().subtract(const Duration(hours: 1)),
      ).serialize(auth.hmac);
      expect((await send(app, 'GET', '/user', cookie: jwt)).status, 401);
      var got = await send(
        app,
        'POST',
        '/login',
        cookie: jwt,
        body: login('alice', 'wrong'),
      );
      expect(got.status, 401);
      got = await send(
        app,
        'POST',
        '/login',
        cookie: jwt,
        body: login('alice'),
      );
      expect(AuthToken.parse(got.cookies.single.value).userId, 'alice');
      got = await send(app, 'POST', '/auth/token', cookie: jwt);
      expect(got.status, 200);
      got = await send(app, 'GET', '/user', cookie: got.cookies.single.value);
      expect(got.body, '{"id":"bob"}');
    });
  });

  test('onSessionChange tells of an app after others that shut down', () async {
    var auth = AngelAuth<User>(
      jwtKey: 'key',
      serializer: (user) => user.id,
      deserializer: (id) => users[id]!,
      enforceIp: false,
    );
    var told = <String?>[];
    var listening = auth.onSessionChange.listen(
      (req) => told.add(auth.currentUser(req)?.id),
    );
    for (var id in ['alice', 'bob']) {
      var app = Angel();
      await app.configure(auth.configureServer);
      app.get('/', (RequestContext req, ResponseContext res) async {
        await auth.loginById(id, req, res);
        return 'ok';
      });
      expect((await send(app, 'GET', '/')).status, 200);
      await app.runShutdownHooks();
    }
    expect(told, ['alice', 'bob']);
    await listening.cancel();
  });

  group('after a logout,', () {
    late AngelAuth<User> auth;

    /// What the serializer waits for, if anything.
    Completer<void>? serializing;

    /// As [serializing], of the deserializer.
    Completer<void>? deserializing;

    /// What [handler] answers, of an app of [auth].
    Future<Object?> run(
      Future<Object?> Function(RequestContext req, ResponseContext res)
      handler, {
      String as = 'bob',
    }) async {
      var app = Angel();
      serializing = deserializing = null;
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) async {
          await serializing?.future;
          return user.id;
        },
        deserializer: (id) async {
          await deserializing?.future;
          return users[id]!;
        },
        authoritiesOf: (user, token) => Authorities.fromClaims(token.payload),
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) => users[username],
      );
      await app.configure(auth.configureServer);
      app.post('/', handler);
      var got = await send(app, 'POST', '/', body: login(as));
      expect(got.status, 200, reason: got.body);
      return json.decode(got.body);
    }

    for (var (name, error) in <(String, Object Function())>[
      ('a 503', AngelHttpException.unavailable),
      ('an Error', () => StateError('down')),
    ]) {
      for (var isFuture in [false, true]) {
        test('of a user that a ${isFuture ? 'Future' : 'factory'} fails to '
            'give with $name, there is none', () async {
          var got = await run((req, res) async {
            var container = req.container!;
            isFuture
                ? container.registerFactory<Future<User>>(
                    (_) async => throw error(),
                  )
                : container.registerFactory<User>((_) => throw error());
            expect(await auth.logout()(req, res), isTrue);
            Object? status;
            try {
              await requireAuthentication<User>()(req, res);
            } on AngelHttpException catch (e) {
              status = e.statusCode;
            }
            return [
              for (var cookie in res.cookies) [cookie.name, cookie.maxAge],
              auth.isLoggedOut(req),
              status,
            ];
          });
          expect(got, [
            ['token', 0],
            true,
            401,
          ]);
        });
      }
    }

    AuthToken tokenOf(String id) => AuthToken(
      userId: id,
      payload: {
        'roles': ['of $id'],
      },
    );

    /// Whom [req] is of, as handlers, the checks and the browser have it.
    Future<List<Object?>> all(RequestContext req, ResponseContext res) async {
      Future<Object?> of(Future<Object?> Function() get) async {
        try {
          return switch (await get()) {
            User user => user.id,
            AuthToken token => token.userId,
            Authorities authorities => authorities.roles.join(),
            var other => other,
          };
        } on AngelHttpException catch (e) {
          return e.statusCode;
        }
      }

      var jwt = [
        for (var cookie in res.cookies)
          if (cookie.name == 'token') cookie.value,
      ].single;
      return [
        await of(() => req.container!.makeAsync<User>()),
        await of(() => req.container!.makeAsync<AuthToken>()),
        await of(() => req.authorities),
        await of(() async => await requireAuthentication<User>()(req, res)),
        auth.currentUser(req)?.id,
        auth.currentToken(req)?.userId,
        auth.isLoggedOut(req),
        jwt.isEmpty ? null : AuthToken.validate(jwt, auth.hmac).userId,
      ];
    }

    void registerUser(RequestContext req, String kind, String id) {
      var container = req.container!;
      switch (kind) {
        case 'singleton':
          container.registerSingleton<User>(User(id));
        case 'factory':
          container.registerFactory<User>((_) => User(id));
        case 'lazy singleton':
          container.registerLazySingleton<User>((_) => User(id));
      }
    }

    for (var kind in ['no user', 'singleton', 'factory', 'lazy singleton']) {
      for (var byId in [false, true]) {
        test('a ${byId ? 'loginById' : 'login'} that ends after it signs its '
            'user in, beside a registered $kind', () async {
          var got = await run((req, res) async {
            registerUser(req, kind, 'bob');
            var isWaiting = Completer<void>();
            // Without a user, it does not ask the serializer.
            if (kind == 'no user') {
              deserializing = isWaiting;
            } else {
              serializing = isWaiting;
            }
            var token = tokenOf('bob');
            Future<Object?> login() async => byId
                ? auth.loginById('bob', req, res)
                : auth.login(token, req, res);
            var pending = login();
            await pumpEventQueue();
            serializing = null;
            await auth.logout()(req, res);
            isWaiting.complete();
            await pending;
            return all(req, res);
          });
          expect(got, [
            'bob',
            'bob',
            byId ? '' : 'of bob',
            true,
            'bob',
            'bob',
            false,
            'bob',
          ]);
        });
      }
    }

    test('a login that ends during it leaves no JWT to the browser of a '
        'request that is logged out', () async {
      // Whichever is first, by however many steps.
      for (var steps = 0; steps < 12; steps++) {
        var got = await run((req, res) async {
          var pending = auth.login(tokenOf('bob'), req, res);
          for (var i = 0; i < steps; i++) {
            await null;
          }
          await auth.logout()(req, res);
          await pending;
          return all(req, res);
        });
        got as List;
        expect(got.last, got[4], reason: '$steps steps');
        expect(got[6], got[4] == null, reason: '$steps steps');
      }
    });

    test('a login does not sign its user in beside another, registered while '
        'it waited', () async {
      var got = await run((req, res) async {
        registerUser(req, 'singleton', 'bob');
        var isWaiting = serializing = Completer<void>();
        var pending = auth.login(tokenOf('bob'), req, res);
        await pumpEventQueue();
        serializing = null;
        req.container!.replaceSingleton<User>(const User('alice'));
        isWaiting.complete();
        await pending;
        return [auth.currentUser(req)?.id, auth.currentToken(req)?.userId];
      });
      expect(got, ['alice', null]);
    });

    for (var kind in ['singleton', 'factory']) {
      for (var isRight in [false, true]) {
        test('an authenticate that began before it checks the '
            '${isRight ? 'right' : 'wrong'} credentials, beside a registered '
            '$kind', () async {
          var got = await run((req, res) async {
            await req.parseBody();
            registerUser(req, kind, 'bob');
            var isWaiting = serializing = Completer<void>();
            Future<Object?> authenticate() async {
              try {
                return await auth.authenticate(
                  'local',
                  AngelAuthOptions(callback: (req, res, jwt) => 'done'),
                )(req, res);
              } on AngelHttpException catch (e) {
                return e.statusCode;
              }
            }

            var pending = authenticate();
            await pumpEventQueue();
            serializing = null;
            await auth.logout()(req, res);
            isWaiting.complete();
            return [await pending, ...await all(req, res)];
          }, as: isRight ? 'alice' : 'nobody');
          expect(
            got,
            isRight
                ? [
                    'done',
                    'alice',
                    'alice',
                    '',
                    true,
                    'alice',
                    'alice',
                    false,
                    'alice',
                  ]
                : [401, 401, 401, 401, 401, null, null, true, null],
          );
        });
      }
    }

    Future<Object?> idOf(FutureOr<Object?> Function() get) async {
      try {
        return switch (await get()) {
          AuthToken token => token.userId,
          User user => user.id,
          ApiClient client => client.id,
          Authorities authorities => authorities.roles.join(),
          var other => other,
        };
      } on AngelHttpException catch (e) {
        return e.statusCode;
      }
    }

    Future<Object?> check<T>(RequestContext req, ResponseContext res) async =>
        await (requireAuthentication<T>() as Function)(
          req,
          res,
          throwError: false,
        );

    Future<Object?> token(RequestContext req) =>
        idOf(() => req.container!.makeAsync<AuthToken>());

    for (var kind in ['of a login', 'singleton', 'factory', 'lazy singleton']) {
      for (var scoped in [false, true]) {
        test('no handler gets the token $kind'
            '${scoped ? ', of a scope' : ''}', () async {
          var got = await run((req, res) async {
            var container = req.container!;
            if (kind == 'of a login') {
              await auth.login(tokenOf('alice'), req, res);
            } else {
              container.registerSingleton<User>(users['alice']!);
            }
            switch (kind) {
              case 'singleton':
                container.registerSingleton<AuthToken>(tokenOf('alice'));
              case 'factory':
                container.registerFactory<AuthToken>((_) => tokenOf('alice'));
              case 'lazy singleton':
                container.registerLazySingleton<AuthToken>(
                  (_) => tokenOf('alice'),
                );
            }
            var before = await token(req);
            Future<List<Object?>> out() async {
              await auth.logout()(req, res);
              var after = [await token(req), auth.currentToken(req)];
              // Of a login since, as another.
              await auth.login(tokenOf('bob'), req, res);
              return [
                ...after,
                await token(req),
                await idOf(() => req.authorities),
              ];
            }

            return [
              before,
              ...scoped ? await container.runScoped(out) : await out(),
              await token(req),
            ];
          });
          expect(got, [
            'alice',
            401,
            null,
            'bob',
            'of bob',
            scoped ? 'alice' : 'bob',
          ]);
        });
      }

      test('the token $kind is back once the login is refused', () async {
        var got = await run((req, res) async {
          if (kind == 'of a login') {
            await auth.login(tokenOf('alice'), req, res);
          } else {
            var container = req.container!
              ..registerSingleton<User>(users['alice']!);
            switch (kind) {
              case 'singleton':
                container.registerSingleton<AuthToken>(tokenOf('alice'));
              case 'factory':
                container.registerFactory<AuthToken>((_) => tokenOf('alice'));
              case 'lazy singleton':
                container.registerLazySingleton<AuthToken>(
                  (_) => tokenOf('alice'),
                );
            }
          }
          Object? within;
          var refused = auth.authenticate(
            'local',
            AngelAuthOptions(
              tokenCallback: (req, res, token_, user) async {
                await auth.logout()(req, res);
                within = await token(req);
                throw AngelHttpException.forbidden();
              },
            ),
          );
          await expectLater(
            () => refused(req, res),
            throwsA(isA<AngelHttpException>()),
          );
          return [within, await token(req), await idOf(() => req.authorities)];
        });
        expect(got, [401, 'alice', 'of alice']);
      });
    }

    test('a login of a user registered since gets its token', () async {
      var got = await run((req, res) async {
        req.container!
          ..registerSingleton<User>(users['alice']!)
          ..registerFactory<AuthToken>((_) => tokenOf('alice'));
        await auth.logout()(req, res);
        req.container!.registerSingleton<User>(users['bob']!);
        await auth.login(tokenOf('bob'), req, res);
        return [await token(req), await idOf(() => req.authorities)];
      });
      expect(got, ['bob', 'of bob']);
    });

    test('a user is refused with a 403 for a role it lacks', () async {
      var got = await run((req, res) async {
        req.container!
          ..registerSingleton<User>(users['alice']!)
          ..registerFactory<AuthToken>((_) => tokenOf('alice'));
        await auth.logout()(req, res);
        await auth.login(tokenOf('bob'), req, res);
        return [
          await idOf(() => requireRole('admin')(req, res)),
          await idOf(() => requireRole('of bob')(req, res)),
        ];
      });
      expect(got, [403, true]);
    });

    for (var kind in [
      'singleton',
      'factory',
      'lazy singleton',
      'Future',
      'factory of a Future',
      'lazy Future',
    ]) {
      void register(RequestContext req, String id) {
        var user = users[id]!, container = req.container!;
        switch (kind) {
          case 'singleton':
            container.registerSingleton<User>(user);
          case 'factory':
            container.registerFactory<User>((_) => user);
          case 'lazy singleton':
            container.registerLazySingleton<User>((_) => user);
          case 'Future':
            container.registerSingleton<Future<User>>(Future.value(user));
          case 'factory of a Future':
            container.registerFactory<Future<User>>((_) async => user);
          default:
            container.registerLazySingleton<Future<User>>((_) async => user);
        }
      }

      test('a user registered since as a $kind counts, until another '
          'logout', () async {
        var got = await run((req, res) async {
          await auth.login(tokenOf('alice'), req, res);
          await auth.logout()(req, res);
          var out = await check<User>(req, res);
          register(req, 'bob');
          var since = [
            await check<User>(req, res),
            auth.currentUser(req)?.id,
            await idOf(() => req.container!.makeAsync<User>()),
            // It has no token.
            await idOf(() => req.authorities),
          ];
          await auth.logout()(req, res);
          return [
            out,
            ...since,
            await check<User>(req, res),
            await idOf(() => req.container!.makeAsync<User>()),
          ];
        });
        expect(got, [false, true, 'bob', 'bob', 401, false, 401]);
      });

      test('a user registered before as a $kind does not count', () async {
        for (var scoped in [false, true]) {
          var got = await run((req, res) async {
            register(req, 'alice');
            Future<List<Object?>> out() async {
              await auth.logout()(req, res);
              return [
                await check<User>(req, res),
                await auth.findUser(req),
                auth.currentUser(req)?.id,
                await idOf(() => req.container!.makeAsync<User>()),
              ];
            }

            return scoped ? await req.container!.runScoped(out) : await out();
          });
          expect(got, [false, false, null, 401], reason: 'scoped: $scoped');
        }
      });
    }

    test('a Future that was asked for before it does not count', () async {
      var got = await run((req, res) async {
        var alice = Completer<User>();
        req.container!.registerSingleton<Future<User>>(alice.future);
        var finding = auth.findUser(req);
        // Before it is known, so of no user.
        await auth.login(tokenOf('bob'), req, res);
        await auth.logout()(req, res);
        alice.complete(users['alice']);
        return [await finding, auth.currentUser(req)?.id];
      });
      expect(got, [false, null]);
    });

    test('a user of another type stays, as logout is not of it', () async {
      for (var isFuture in [false, true]) {
        for (var scoped in [false, true]) {
          var got = await run((req, res) async {
            isFuture
                ? req.container!.registerFactory<Future<ApiClient>>(
                    (_) async => ApiClient('key'),
                  )
                : req.container!.registerSingleton<ApiClient>(ApiClient('key'));
            Future<Object?> out() async {
              await auth.logout()(req, res);
              return [await check<ApiClient>(req, res)];
            }

            return scoped ? await req.container!.runScoped(out) : await out();
          });
          expect(got, [true], reason: 'a Future: $isFuture, scoped: $scoped');
        }
      }
    });
  });

  group('an expired token cookie, in its grace period,', () {
    late Angel app;
    late AngelAuth<User> auth;

    String jwtOf(String id, {Duration age = Duration.zero}) => AuthToken(
      userId: id,
      lifeSpan: const Duration(hours: 1).inMilliseconds,
      issuedAt: DateTime.now().subtract(age),
    ).serialize(auth.hmac);

    String expired(String id) => jwtOf(id, age: const Duration(hours: 2));

    setUp(() async {
      app = Angel();
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
        reviveGracePeriod: const Duration(days: 7),
        allowTokenInQuery: true,
        enforceIp: false,
      );
      await app.configure(auth.configureServer);
      app
        ..get(
          '/user',
          (RequestContext req, res) => req.container!.make<User>(),
          middleware: [requireAuthentication<User>()],
        )
        ..get('/basic', (req, res) => 'ok', middleware: [forceBasicAuth()])
        ..get(
          '/typed',
          (req, res) => 'ok',
          middleware: [forceBasicAuth<User>()],
        );
    });

    test('gives way to a JWT of the query, as a valid one does not', () async {
      Future<Got> get(String cookie, String query) =>
          send(app, 'GET', '/user?token=$query', cookie: cookie);
      var got = await get(expired('bob'), jwtOf('alice'));
      expect(got.body, '{"id":"alice"}');
      got = await get(jwtOf('bob'), jwtOf('alice'));
      expect(got.body, '{"id":"bob"}');
      expect((await get(expired('bob'), '')).status, 401);
      expect((await get(expired('bob'), expired('alice'))).status, 401);
      // One of a wrong signature signs no one in either.
      expect((await get('nope', jwtOf('alice'))).body, '{"id":"alice"}');
      expect((await get('nope', '')).status, 401);
    });

    test('gives way to a JWT of the body, to be renewed', () async {
      Future<String> renewed(String cookie, Object? body) async {
        var got = await send(
          app,
          'POST',
          '/auth/token',
          cookie: cookie,
          body: body,
        );
        expect(got.status, 200, reason: got.body);
        return AuthToken.parse(got.cookies.single.value).userId;
      }

      expect(await renewed(expired('bob'), {'token': jwtOf('alice')}), 'alice');
      expect(await renewed(jwtOf('bob'), {'token': jwtOf('alice')}), 'bob');
      for (var body in [
        null,
        <String, Object?>{},
        {'token': ''},
        ['a list'],
      ]) {
        expect(await renewed(expired('bob'), body), 'bob', reason: '$body');
      }
    });

    test('is asked for a password by forceBasicAuth', () async {
      Future<String?> challenge(
        String path, {
        String? cookie,
        Map<String, String> headers = const {},
      }) async {
        var got = await send(
          app,
          'GET',
          path,
          cookie: cookie,
          headers: headers,
        );
        expect(got.status, 401);
        return got.headers.value('www-authenticate');
      }

      for (var path in ['/typed', '/basic']) {
        expect(await challenge(path), startsWith('Basic'));
      }
      expect(
        await challenge('/typed', cookie: expired('bob')),
        startsWith('Basic'),
      );
      // Of clients that send a JWT, which they can renew.
      expect(
        await challenge(
          '/typed',
          headers: {'authorization': 'Bearer ${expired('bob')}'},
        ),
        'Bearer',
      );
      expect(await challenge('/typed?token=${expired('bob')}'), 'Bearer');
      var got = await send(app, 'GET', '/typed', cookie: jwtOf('bob'));
      expect(got.status, 200);
    });
  });

  group('a login replaces the Future of a user of a middleware', () {
    late AngelAuth<User> auth;

    /// The users that a handler gets after [login], of a request of alice's
    /// key, or of none.
    Future<List<Object?>> after(
      Future<void> Function(RequestContext req, ResponseContext res) login, {
      required bool hasKey,
      required String kind,
    }) async {
      var app = Angel();
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) => users[username],
      );
      await app.configure(auth.configureServer);
      Future<User> find() async => hasKey
          ? users['alice']!
          : throw AngelHttpException.notAuthenticated();
      Future<Object?> user(RequestContext req) async {
        try {
          return (await req.container!.make<Future<User>>()).id;
        } on AngelHttpException catch (e) {
          return e.statusCode;
        }
      }

      app.post('/', (RequestContext req, ResponseContext res) async {
        switch (kind) {
          case 'singleton':
            req.container!.registerSingleton<Future<User>>(find()..ignore());
          case 'lazy singleton':
            req.container!.registerLazySingleton<Future<User>>((_) => find());
          default:
            req.container!.registerFactory<Future<User>>((_) => find());
        }
        await login(req, res);
        return [await user(req), auth.currentUser(req)?.id];
      });
      var got = await send(
        app,
        'POST',
        '/',
        body: {'username': 'bob', 'password': 'right'},
      );
      expect(got.status, 200, reason: got.body);
      return json.decode(got.body) as List<Object?>;
    }

    Future<void> authenticate(
      RequestContext req,
      ResponseContext res, [
      Future<void> Function(RequestContext req, ResponseContext res)? callback,
    ]) async {
      await auth.authenticate(
        'local',
        AngelAuthOptions(
          tokenCallback: callback == null
              ? null
              : (req, res, token, user) => callback(req, res),
          canRespondWithJson: false,
        ),
      )(req, res);
    }

    for (var kind in ['singleton', 'lazy singleton', 'factory']) {
      for (var hasKey in [false, true]) {
        var of = 'a $kind ${hasKey ? 'of alice' : 'that is a 401'}';
        test('of $of', () async {
          for (var login
              in <Future<void> Function(RequestContext, ResponseContext)>[
                (req, res) async => auth.loginById('bob', req, res),
                (req, res) => auth.login(AuthToken(userId: 'bob'), req, res),
                (req, res) => authenticate(req, res),
                (req, res) => authenticate(req, res, (req, res) async {}),
                (req, res) async =>
                    auth.signIn(req, AuthToken(userId: 'bob'), users['bob']!),
              ]) {
            var got = await after(login, hasKey: hasKey, kind: kind);
            expect(got, ['bob', 'bob']);
          }
        });

        test('of $of, unless it is refused', () async {
          for (var callback
              in <Future<void> Function(RequestContext, ResponseContext)>[
                (req, res) async {},
                (req, res) async => auth.loginById('bob', req, res),
                (req, res) => authenticate(req, res, (req, res) async {}),
                (req, res) async {
                  await auth.logout()(req, res);
                  await auth.loginById('bob', req, res);
                },
              ]) {
            var got = await after(
              (req, res) => expectLater(
                () => authenticate(req, res, (req, res) async {
                  await callback(req, res);
                  throw AngelHttpException.forbidden();
                }),
                throwsA(isA<AngelHttpException>()),
              ),
              hasKey: hasKey,
              kind: kind,
            );
            expect(got, [hasKey ? 'alice' : 401, null]);
          }
        });
      }
    }

    test('but gives the user of a later logout and login', () async {
      var got = await after(
        (req, res) async {
          await auth.loginById('bob', req, res);
          await auth.logout()(req, res);
        },
        hasKey: true,
        kind: 'factory',
      );
      expect(got, [401, null]);
      got = await after(
        (req, res) async {
          await auth.loginById('bob', req, res);
          await auth.logout()(req, res);
          await auth.loginById('alice', req, res);
        },
        hasKey: false,
        kind: 'factory',
      );
      expect(got, ['alice', 'alice']);
    });
  });

  group('a token cookie of the app,', () {
    late AngelAuth<User> auth;

    /// The `token` cookies of a response to which the app added one of its
    /// own, `app`, before a login with [callback], whose error it caught.
    Future<List<String>> cookies(
      Future<void> Function(RequestContext req, ResponseContext res) callback,
    ) async {
      var app = Angel();
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) => users[username],
      );
      await app.configure(auth.configureServer);
      app.post('/', (RequestContext req, ResponseContext res) async {
        res.cookies.add(Cookie('token', 'app'));
        try {
          await auth.authenticate(
            'local',
            AngelAuthOptions(
              tokenCallback: (req, res, token, user) => callback(req, res),
              canRespondWithJson: false,
            ),
          )(req, res);
        } on AngelHttpException catch (e) {
          expect(e.statusCode, 403);
        }
        return 'ok';
      });
      var got = await send(app, 'POST', '/', body: login('bob'));
      expect(got.status, 200, reason: got.body);
      return [
        for (var cookie in got.cookies)
          if (cookie.name == 'token') cookie.value,
      ];
    }

    test('is back once a login that logged out is refused', () async {
      for (var times in [1, 2]) {
        var got = await cookies((req, res) async {
          for (var i = 0; i < times; i++) {
            await auth.logout()(req, res);
          }
          throw AngelHttpException.forbidden();
        });
        expect(got, ['app'], reason: '$times logouts');
      }
    });

    test('is back if the logout was of a login in the callback', () async {
      var got = await cookies((req, res) async {
        await auth.logout()(req, res);
        await auth.authenticate(
          'local',
          AngelAuthOptions(
            tokenCallback: (req, res, token, user) async {
              res.cookies
                ..removeWhere((cookie) => cookie.name == 'token')
                ..add(Cookie('token', 'inner'));
              await auth.logout()(req, res);
              await auth.loginById('alice', req, res);
            },
            canRespondWithJson: false,
          ),
        )(req, res);
        throw AngelHttpException.forbidden();
      });
      expect(got, ['inner']);
    });

    test('gives way to one that the app set after the logout', () async {
      var got = await cookies((req, res) async {
        await auth.logout()(req, res);
        res.cookies
          ..removeWhere((cookie) => cookie.name == 'token')
          ..add(Cookie('token', 'newer'));
        throw AngelHttpException.forbidden();
      });
      expect(got, ['newer']);
    });

    test('is gone after a logout that is not refused', () async {
      var got = await cookies((req, res) async {
        await auth.logout()(req, res);
        await auth.loginById('alice', req, res);
      });
      expect(AuthToken.parse(got.single).userId, 'alice');
    });
  });

  group('a user registered as null', () {
    late Angel app;
    late AngelAuth<User?> auth;

    setUp(() async {
      app = Angel();
      auth = AngelAuth<User?>(
        jwtKey: 'key',
        serializer: (user) => user!.id,
        deserializer: (id) => users[id],
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy<User?>(
        (username, password) => password == 'right' ? users[username] : null,
      );
      await app.configure(auth.configureServer);
      app
        ..fallback((req, res) {
          req.container!.registerSingleton<User?>(null);
          return true;
        })
        ..get(
          '/user',
          (RequestContext req, res) => req.container!.make<User?>(),
          middleware: [requireAuthentication<User?>()],
        )
        ..post('/login', auth.authenticate('local'))
        ..post('/refused', (RequestContext req, ResponseContext res) async {
          var refused = auth.authenticate(
            'local',
            AngelAuthOptions(
              tokenCallback: (req, res, token, user) =>
                  throw AngelHttpException.forbidden(),
            ),
          );
          await expectLater(
            () => refused(req, res),
            throwsA(isA<AngelHttpException>()),
          );
          return '${req.container!.has<User?>()} '
              '${req.container!.make<User?>()}';
        });
    });

    test('is no user', () async {
      expect((await send(app, 'GET', '/user')).status, 401);
      var jwt = AuthToken(userId: 'bob').serialize(auth.hmac);
      var got = await send(app, 'GET', '/user', cookie: jwt);
      expect(got.body, '{"id":"bob"}');
    });

    test('signs in with a password', () async {
      var got = await send(app, 'POST', '/login', body: login('bob'));
      expect(got.status, 200);
      expect(AuthToken.parse(got.cookies.single.value).userId, 'bob');
      got = await send(app, 'POST', '/login', body: login('bob', 'wrong'));
      expect(got.status, 401);
    });

    test('stays registered after a refused login', () async {
      var got = await send(app, 'POST', '/refused', body: login('bob'));
      expect(got.body, '"true null"');
    });
  });

  group('owner hooks of a user that the app finds itself', () {
    late Angel app;
    late AngelAuth<User> auth;

    setUp(() async {
      app = Angel();
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
        enforceIp: false,
      );
      await app.configure(auth.configureServer);
      app.container.registerFactory<Future<ApiClient>>((container) async {
        var key = container.make<RequestContext>().headers!.value('x-key');
        if (key == null) throw AngelHttpException.notAuthenticated();
        return ApiClient(key);
      });
      var records = app.use('/records', MapService()) as HookedService;
      records
        ..beforeAll(
          restrictToOwner(field: 'client', idOf: (ApiClient c) => c.id),
        )
        ..beforeCreated.listen(
          associateCurrentUser(field: 'client', idOf: (ApiClient c) => c.id),
        );
      await records.create(<String, dynamic>{'client': 'other'});
    });

    for (var signedIn in [false, true]) {
      test('read it, ${signedIn ? 'also with' : 'without'} a JWT', () async {
        var headers = {
          'x-key': 'mine',
          if (signedIn)
            'authorization':
                'Bearer ${AuthToken(userId: 'bob').serialize(auth.hmac)}',
        };
        var got = await send(
          app,
          'POST',
          '/records',
          headers: headers,
          body: {'a': 1},
        );
        expect(got.status, 201);
        got = await send(app, 'GET', '/records', headers: headers);
        expect(got.status, 200);
        expect(got.body, contains('"client":"mine"'));
        expect(got.body, isNot(contains('other')));
        headers.remove('x-key');
        got = await send(app, 'GET', '/records', headers: headers);
        expect(got.status, 401);
      });
    }
  });

  group('a User that a middleware registers', () {
    late Angel app;
    late AngelAuth<User> auth;

    setUp(() async {
      app = Angel();
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
        enforceIp: false,
      );
      await app.configure(auth.configureServer);
      app
        ..fallback((req, res) {
          req.container!.registerSingleton<User>(User('bob'));
          return true;
        })
        // As a handler with a User parameter gets it, by dart:mirrors.
        ..get('/user', (req, res) => req.container!.make<Future<User>>())
        ..get(
          '/token',
          (RequestContext req, res) async =>
              (await req.container!.makeAsync<AuthToken>()).userId,
        );
    });

    for (var as in [null, 'alice', 'bob']) {
      test('is the Future<User>, with the JWT of $as', () async {
        var jwt = as == null
            ? null
            : AuthToken(userId: as).serialize(auth.hmac);
        var got = await send(app, 'GET', '/user', cookie: jwt);
        expect(got.body, '{"id":"bob"}');
        // The token is of that user, or none.
        got = await send(app, 'GET', '/token', cookie: jwt);
        expect(got.status, as == 'bob' ? 200 : 401);
      });
    }
  });

  group('a request that a handler signs in', () {
    late Angel app;
    late AngelAuth<User> auth;

    setUp(() async {
      app = Angel();
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) => users[username],
      );
      await app.configure(auth.configureServer);
    });

    /// Runs [body], as a handler of a request signed in as `alice`.
    Future<void> signedIn(
      Future<void> Function(RequestContext req, ResponseContext res) body,
    ) async {
      app.post('/', (RequestContext req, ResponseContext res) async {
        auth.signIn(req, AuthToken(userId: 'alice'), users['alice']!);
        await body(req, res);
        return 'ok';
      });
      var got = await send(app, 'POST', '/', body: login('bob'));
      expect(got.body, '"ok"');
    }

    test('has the roles of the user of its new token, also with an own '
        'object', () async {
      await signedIn((req, res) async {
        var own = User('alice', {'admin'});
        req.container!.registerSingleton<User>(own);
        expect((await req.authorities).roles, {'admin'});
        for (var roles in [
          {'viewer'},
          <String>{},
          {'editor'},
        ]) {
          var token = AuthToken(userId: 'alice');
          auth.signIn(req, token, User('alice', roles));
          expect((await req.authorities).roles, roles);
          expect(auth.currentUser(req), same(own));
          expect(await req.container!.make<Future<User>>(), same(own));
          // Of the same token, too.
          auth.signIn(req, token, User('alice', {'other'}));
          expect((await req.authorities).roles, {'other'});
        }
      });
    });

    test('has no roles of its token with an own object of another', () async {
      await signedIn((req, res) async {
        req.container!.registerSingleton<User>(users['bob']!);
        auth.signIn(req, AuthToken(userId: 'alice'), users['alice']!);
        await expectLater(
          () => req.authorities,
          throwsA(
            isA<AngelHttpException>().having((e) => e.statusCode, '', 401),
          ),
        );
      });
    });

    test('has no token in a scope that logged it out', () async {
      await signedIn((req, res) async {
        var container = req.container!;
        await container.runScoped(() async {
          await auth.logout()(req, res);
          expect(auth.isLoggedOut(req), isTrue);
          expect(auth.currentUser(req), isNull);
          expect(auth.currentToken(req), isNull);
          // Of a user registered since, but not of the token before.
          container.registerSingleton<User>(users['alice']!);
          await expectLater(
            () => req.authorities,
            throwsA(isA<AngelHttpException>()),
          );
          var own = container.registerSingleton<AuthToken>(
            AuthToken(userId: 'alice'),
          );
          expect(auth.currentToken(req), same(own));
          expect((await req.authorities).roles, {'admin'});
        });
        expect(auth.currentToken(req)!.userId, 'alice');
      });
    });

    test('has the user registered after a logout in a scope too', () async {
      await signedIn((req, res) async {
        var container = req.container!;
        Future<Object> check() async {
          try {
            await requireAuthentication<User>()(req, res);
            return (await req.authorities).roles.single;
          } on AngelHttpException catch (e) {
            return e.statusCode;
          }
        }

        await auth.logout()(req, res);
        expect(await container.runScoped(check), 401);
        container
          ..registerSingleton<User>(users['bob']!)
          ..registerSingleton<AuthToken>(AuthToken(userId: 'bob'));
        expect(await check(), 'editor');
        expect(await container.runScoped(check), 'editor');
        await container.runScoped(() async {
          expect(auth.currentToken(req)!.userId, 'bob');
          // A logout of the scope is of what is outside it.
          await auth.logout()(req, res);
          expect(await check(), 401);
          expect(auth.currentToken(req), isNull);
          expect(await container.runScoped(check), 401);
        });
        expect(await check(), 'editor');
      });
    });

    test('lets handlers register their own after a refused login', () async {
      await signedIn((req, res) async {
        var refused = auth.authenticate(
          'local',
          AngelAuthOptions(
            tokenCallback: (req, res, token, user) =>
                throw AngelHttpException.forbidden(),
          ),
        );
        await expectLater(
          () => refused(req, res),
          throwsA(isA<AngelHttpException>()),
        );
        expect(auth.currentUser(req), users['alice']);
        req.container!
          ..registerSingleton<User>(const User('alice'))
          ..registerSingleton<AuthToken>(AuthToken(userId: 'alice'));
      });
    });

    test('tells each listener of a change that a listener makes', () async {
      var told = <String?>[], errors = <Object>[];
      runZonedGuarded(() {
        auth.onSessionChange.listen((req) {
          if (auth.currentUser(req)?.id == 'alice') {
            auth.signIn(req, AuthToken(userId: 'bob'), users['bob']!);
          }
        });
        auth.onSessionChange.listen(
          (req) => told.add(auth.currentToken(req)?.userId),
        );
      }, (e, st) => errors.add(e));
      await signedIn((req, res) async {
        expect(auth.currentUser(req), users['bob']);
      });
      expect(errors, isEmpty);
      // Of both changes, each with the user of then.
      expect(told, ['bob', 'bob']);
    });
  });

  group('a Future of a user, beside a JWT of another,', () {
    late AngelAuth<User> auth;
    late int asked;
    late List<String> out;

    /// What [handler] gives, of a request of a JWT of bob, and a `Future<User>`
    /// of [id], or that is a 401 of `null`, which [reads] the JWT first.
    Future<Object?> run(
      String? id,
      Future<Object?> Function(RequestContext req, ResponseContext res)
      handler, {
      bool reads = false,
      bool isFactory = false,
      Map<String, Object?> payload = const {
        'roles': ['of the JWT'],
      },
    }) async {
      var app = Angel();
      asked = 0;
      out = [];
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
        authoritiesOf: (user, token) => Authorities.fromClaims(token.payload),
        enforceIp: false,
      );
      await app.configure(auth.configureServer);
      auth.onLogout.listen((user) => out.add(user.id));
      Future<User> find(Container container) async {
        asked++;
        if (reads) await container.makeAsync<AuthToken>();
        return id == null
            ? throw AngelHttpException.notAuthenticated()
            : id == 'down'
            ? throw AngelHttpException.unavailable()
            : User(id);
      }

      app.get('/', (RequestContext req, ResponseContext res) {
        isFactory
            ? req.container!.registerFactory<Future<User>>(find)
            : req.container!.registerLazySingleton<Future<User>>(find);
        return handler(req, res);
      });
      var jwt = AuthToken(userId: 'bob', payload: {...payload});
      var got = await send(
        app,
        'GET',
        '/',
        cookie: jwt.serialize(auth.hmac),
      ).timeout(const Duration(seconds: 5));
      expect(got.status, 200, reason: got.body);
      return json.decode(got.body);
    }

    Future<Object?> of(FutureOr<Object?> Function() get) async {
      try {
        return switch (await get()) {
          AuthToken token => token.userId,
          User user => user.id,
          Authorities authorities => authorities.roles.join(),
          var other => other,
        };
      } on AngelHttpException catch (e) {
        return e.statusCode;
      }
    }

    Future<Object?> token(RequestContext req) =>
        of(() => req.container!.makeAsync<AuthToken>());

    /// The user, the token and the roles of [req], as handlers get them.
    Future<List<Object?>> all(RequestContext req) async => [
      await of(() => req.container!.makeAsync<User>()),
      await of(() => req.container!.make<Future<User>>()),
      auth.currentUser(req)?.id,
      auth.currentToken(req)?.userId,
      await token(req),
      await of(() => req.authorities),
    ];

    Future<Object?> ownerOf(RequestContext req, ResponseContext res) async {
      var posts = HookedService(MapService());
      for (var by in ['alice', 'bob']) {
        await posts.create(<String, dynamic>{'by': by});
      }
      posts.beforeAll(restrictToOwner(field: 'by', idOf: (User u) => u.id));
      var found = await posts.index({
        '__requestctx': req,
        '__responsectx': res,
      });
      return (found.single as Map)['by'];
    }

    for (var (id, isRead, user, payload, runs)
        in <(String?, bool, Object?, Object?, int)>[
          // Another user, of whom the JWT is not.
          ('alice', true, 'alice', <String, Object?>{}, 0),
          (
            'bob',
            true,
            'bob',
            {
              'roles': ['of the JWT'],
            },
            0,
          ),
          (
            null,
            true,
            'bob',
            {
              'roles': ['of the JWT'],
            },
            0,
          ),
          ('down', true, 503, null, 0),
          // Of a request whose user is not known yet, a strategy runs.
          ('alice', false, 'carol', <String, Object?>{}, 1),
        ]) {
      test(
        'authenticate gives a JWT of the user of ${id ?? 'no one'}'
        '${isRead ? ', once a handler read the token' : ', unread'}',
        () async {
          var ran = 0;
          var got = await run(id, (req, res) async {
            auth.strategies['test'] = LocalAuthStrategy((_, _) {
              ran++;
              return const User('carol');
            });
            if (isRead) await token(req);
            await req.parseBody();
            req.bodyAsMap.addAll({'username': 'carol', 'password': 'right'});
            AuthToken? issued;
            var answer = await of(
              () async => await auth.authenticate(
                'test',
                AngelAuthOptions(
                  callback: (req, res, jwt) {
                    issued = AuthToken.validate(jwt, auth.hmac);
                    return 'done';
                  },
                ),
              )(req, res),
            );
            return [
              answer == 'done' ? issued!.userId : answer,
              issued?.payload,
              ran,
              auth.currentUser(req)?.id,
              auth.currentToken(req)?.userId,
            ];
          });
          expect(got, [
            user,
            payload,
            runs,
            user == 503 ? 'bob' : user,
            user == 503 ? 'bob' : user,
          ]);
        },
      );
    }

    var checks =
        <String, Future<Object?> Function(RequestContext, ResponseContext)>{
          'requireAuthentication': (req, res) async {
            expect(await requireAuthentication<User>()(req, res), isTrue);
            return auth.currentUser(req)?.id;
          },
          'forceBasicAuth': (req, res) async {
            expect(await forceBasicAuth<User>()(req, res), isTrue);
            return auth.currentUser(req)?.id;
          },
          'a role check': (req, res) async {
            await of(() => req.authorities);
            return auth.currentUser(req)?.id;
          },
          'findUser': (req, res) async {
            await auth.findUser(req);
            return auth.currentUser(req)?.id;
          },
          'an owner hook': ownerOf,
        };

    for (var MapEntry(key: name, value: check) in checks.entries) {
      for (var reads in [false, true]) {
        test('is the user of $name${reads ? ', if it reads the JWT' : ''}, '
            'also once the token was read', () async {
          for (var isFirst in [false, true]) {
            for (var isFactory in [false, true]) {
              var got = await run(
                'alice',
                (req, res) async {
                  if (isFirst) expect(await token(req), 'bob');
                  return [await check(req, res), ...await all(req)];
                },
                reads: reads,
                isFactory: isFactory,
              );
              expect(got, [
                'alice',
                'alice',
                'alice',
                'alice',
                null,
                401,
                401,
              ], reason: 'token first: $isFirst, a factory: $isFactory');
            }
          }
        });
      }

      // It does not read the JWT.
      if (name == 'findUser') continue;
      test('that is a 401 leaves the user of the JWT to $name', () async {
        for (var isFirst in [false, true]) {
          var got = await run(null, (req, res) async {
            if (isFirst) await token(req);
            var by = await check(req, res);
            for (var again in checks.values) {
              await again(req, res);
            }
            return [
              by,
              auth.currentUser(req)?.id,
              auth.currentToken(req)?.userId,
              await token(req),
              await of(() => req.authorities),
            ];
          }, isFactory: true);
          expect(got, ['bob', 'bob', 'bob', 'bob', 'of the JWT']);
          // Not by each check.
          expect(asked, lessThan(3), reason: 'token first: $isFirst');
        }
      });
    }

    test('of the user of the JWT keeps its token and roles', () async {
      for (var reads in [false, true]) {
        for (var isFirst in [false, true]) {
          var got = await run('bob', (req, res) async {
            if (isFirst) await token(req);
            await requireAuthentication<User>()(req, res);
            // The object of the Future, not that of the deserializer.
            expect(auth.currentUser(req), isNot(same(users['bob'])));
            return [
              auth.currentUser(req)?.id,
              await token(req),
              await of(() => req.authorities),
              auth.currentToken(req)?.userId,
            ];
          }, reads: reads);
          expect(got, ['bob', 'bob', 'of the JWT', 'bob']);
        }
      }
    });

    test('that fails is an error, also once the token was read', () async {
      var got = await run('down', (req, res) async {
        await token(req);
        return [
          await of(() => requireAuthentication<User>()(req, res)),
          await of(() => req.authorities),
        ];
      });
      expect(got, [503, 503]);
    });

    test('is the one that is logged out', () async {
      for (var isFirst in [false, true]) {
        var got = await run('alice', (req, res) async {
          if (isFirst) await token(req);
          await auth.logout()(req, res);
          return all(req);
        });
        expect(got, [401, 401, null, null, 401, 401]);
        await pumpEventQueue();
        expect(out, ['alice']);
      }
    });

    test('may be read by a handler itself, once the token was', () async {
      var got = await run('alice', (req, res) async {
        await token(req);
        return [
          await of(() => req.container!.make<Future<User>>()),
          await token(req),
          await of(() => requireAuthentication<User>()(req, res)),
          auth.currentUser(req)?.id,
        ];
      }, reads: true);
      expect(got, ['alice', 'bob', true, 'alice']);
    });

    test('of a scope is of that scope', () async {
      var got = await run('alice', (req, res) async {
        await token(req);
        return [
          ...await req.container!.runScoped(() async {
            await auth.findUser(req);
            return all(req);
          }),
          auth.currentUser(req)?.id,
          auth.currentToken(req)?.userId,
        ];
      });
      expect(got, ['alice', 'alice', 'alice', null, 401, 401, 'bob', 'bob']);
    });

    test('gives way to a login that came between', () async {
      var got = await run('alice', (req, res) async {
        await requireAuthentication<User>()(req, res);
        await auth.logout()(req, res);
        await auth.login(AuthToken(userId: 'bob'), req, res);
        return [await auth.findUser(req), auth.currentUser(req)?.id];
      }, reads: true);
      expect(got, [true, 'bob']);
    });

    for (var kind in ['singleton', 'lazy singleton', 'factory', 'scope']) {
      test(
        'registered as a $kind, after one that gave none, is asked',
        () async {
          for (var isFirst in [false, true]) {
            var got = await run(null, (req, res) async {
              if (isFirst) await token(req);
              await requireAuthentication<User>()(req, res);
              var before = auth.currentUser(req)?.id,
                  container = req.container!;
              var alice = User('alice');
              Future<Object?> check() async {
                await requireAuthentication<User>()(req, res);
                return all(req);
              }

              var after = switch (kind) {
                'scope' => await container.runScoped(() {
                  container.registerFactory<Future<User>>((_) async => alice);
                  return check();
                }),
                _ => await () {
                  switch (kind) {
                    case 'singleton':
                      container.replaceSingleton<Future<User>>(
                        Future.value(alice),
                      );
                    case 'lazy singleton':
                      container.replaceFactory<Future<User>>((c) {
                        return c.replaceSingleton<Future<User>>(
                          Future.value(alice),
                        );
                      });
                    default:
                      container.replaceFactory<Future<User>>(
                        (_) async => alice,
                      );
                  }
                  return check();
                }(),
              };
              return [before, after, auth.currentUser(req)?.id];
            }, isFactory: true);
            expect(got, [
              'bob',
              ['alice', 'alice', 'alice', null, 401, 401],
              kind == 'scope' ? 'bob' : 'alice',
            ], reason: 'token first: $isFirst');
          }
        },
      );
    }

    test('that gave none is not asked again in a scope', () async {
      var got = await run(null, (req, res) async {
        await requireAuthentication<User>()(req, res);
        var before = asked;
        await req.container!.runScoped(
          () async => requireAuthentication<User>()(req, res),
        );
        return [asked - before, auth.currentUser(req)?.id];
      }, isFactory: true);
      expect(got, [0, 'bob']);
    });
  });

  group('a JWT that is still being read', () {
    late AngelAuth<User> auth;
    late Completer<void> isRead;

    /// What [handler] gives, of a request whose JWT, of bob, it started to
    /// read: it goes on once [isRead] completes.
    Future<Got> run(
      Future<Object?> Function(
        RequestContext req,
        ResponseContext res,
        Future<Object?> reading,
      )
      handler, {
      String as = 'bob',
      bool reads = true,
      bool sendsJwt = true,
    }) async {
      var app = Angel();
      isRead = Completer();
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) async {
          await isRead.future;
          return users[id]!;
        },
        authoritiesOf: (user, token) => Authorities.fromClaims(token.payload),
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) => users[username],
      );
      await app.configure(auth.configureServer);
      app.post('/', (RequestContext req, ResponseContext res) async {
        await req.parseBody();
        var reading = !reads
            ? Future<Object?>.value()
            : req.container!.makeAsync<AuthToken>().then<Object?>(
                (token) => token.userId,
                onError: (Object e) => (e as AngelHttpException).statusCode,
              );
        return handler(req, res, reading);
      });
      var jwt = AuthToken(
        userId: 'bob',
        lifeSpan: 60000,
        payload: {
          'roles': ['old'],
        },
      );
      return await send(
        app,
        'POST',
        '/',
        cookie: sendsJwt ? jwt.serialize(auth.hmac) : null,
        body: login(as),
      ).timeout(const Duration(seconds: 5));
    }

    Future<Object?> check(RequestContext req, ResponseContext res) async {
      try {
        return await requireAuthentication<User>()(req, res);
      } on AngelHttpException catch (e) {
        return e.statusCode;
      }
    }

    test('does not sign in a request that was logged out', () async {
      var got = await run((req, res, reading) async {
        // Of an API key, so that the logout does not wait for the JWT.
        req.container!.registerSingleton<User>(const User('alice'));
        await auth.logout()(req, res);
        isRead.complete();
        return [
          await reading,
          auth.isLoggedOut(req),
          auth.currentUser(req)?.id,
          auth.currentToken(req)?.userId,
          await check(req, res),
        ];
      });
      expect(json.decode(got.body), [401, true, null, null, 401]);
    });

    test('does not replace a login after a logout', () async {
      var got = await run((req, res, reading) async {
        req.container!.registerSingleton<User>(const User('alice'));
        await auth.logout()(req, res);
        auth.signIn(req, AuthToken(userId: 'alice'), users['alice']!);
        isRead.complete();
        return [
          await reading,
          auth.currentUser(req)?.id,
          auth.currentToken(req)?.userId,
        ];
      });
      expect(json.decode(got.body), ['alice', 'alice', 'alice']);
    });

    /// What code of a handler that waits for the JWT gets.
    Future<List<Object?>> waiting(RequestContext req, ResponseContext res) {
      Future<Object?> of(Future<Object?> value) => value.then(
        (value) => switch (value) {
          User user => user.id,
          AuthToken token => token.userId,
          _ => value,
        },
        onError: (Object e) => (e as AngelHttpException).statusCode,
      );
      Future<Object?> owned() async {
        var posts = HookedService(MapService());
        for (var by in ['alice', 'bob']) {
          await posts.create(<String, dynamic>{'by': by});
        }
        posts.beforeAll(restrictToOwner(field: 'by', idOf: (User u) => u.id));
        var found = await posts.index({
          '__requestctx': req,
          '__responsectx': res,
        });
        return found.isEmpty ? 'none' : (found.single as Map)['by'];
      }

      return Future.wait([
        of(req.container!.makeAsync<User>()),
        of(req.container!.makeAsync<AuthToken>()),
        of(owned()),
        of(req.authorities.then((of) => of.roles.join())),
      ]);
    }

    test('gives those who wait for it the user of a login since', () async {
      var got = await run((req, res, reading) async {
        var values = waiting(req, res);
        await pumpEventQueue();
        await auth.authenticate(
          'local',
          AngelAuthOptions(
            tokenCallback: (req, res, token, user) {
              token.payload['roles'] = ['new'];
            },
            callback: (req, res, jwt) => true,
          ),
        )(req, res);
        isRead.complete();
        return values;
      }, as: 'alice');
      expect(json.decode(got.body), ['alice', 'alice', 'alice', 'new']);
    });

    // The user of the login, too, is one that there was before it, if any.
    for (var (first, prepare, expected, after)
        in <
          (
            String,
            FutureOr<Object?> Function(RequestContext, ResponseContext),
            List<Object>,
            List<String?>,
          )
        >[
          (
            'the JWT',
            (req, res) => null,
            ['bob', 'bob', 'bob', 'old'],
            ['alice', 'bob'],
          ),
          (
            'a registered user',
            (req, res) =>
                req.container!.registerSingleton<User>(const User('key')),
            ['key', 401, 'none', 401],
            ['key', 'key'],
          ),
          (
            'a registered user of the JWT',
            (req, res) => req.container!.registerSingleton<User>(User('bob')),
            ['bob', 'bob', 'bob', 'old'],
            ['bob', 'bob'],
          ),
          (
            'an earlier login',
            (req, res) => auth.signIn(
              req,
              AuthToken(
                userId: 'key',
                payload: {
                  'roles': ['of key'],
                },
              ),
              const User('key'),
            ),
            ['key', 'key', 'none', 'of key'],
            ['key', 'key'],
          ),
          (
            'a logout',
            (req, res) {
              req.container!.registerSingleton<User>(const User('key'));
              return auth.logout()(req, res);
            },
            [401, 401, 401, 401],
            ['alice', null],
          ),
          (
            'an ignored JWT',
            (req, res) => auth.ignoreRequestJwt(req),
            [401, 401, 401, 401],
            ['alice', null],
          ),
        ]) {
      for (var isRefused in [false, true]) {
        test(
          'gives those who wait for it, during a login that is '
          '${isRefused ? 'refused' : 'accepted'} later, the user of $first',
          () async {
            var got = await run((req, res, reading) async {
              var values = waiting(req, res);
              await pumpEventQueue();
              await prepare(req, res);
              late List<Object?> during;
              var login = auth.authenticate(
                'local',
                AngelAuthOptions(
                  tokenCallback: (req, res, token, user) async {
                    isRead.complete();
                    // Not after the login, which would never end.
                    during = await values;
                    if (isRefused) throw AngelHttpException.forbidden();
                    return null;
                  },
                  callback: (req, res, jwt) => true,
                ),
              );
              if (isRefused) {
                await expectLater(
                  () => login(req, res),
                  throwsA(isA<AngelHttpException>()),
                );
              } else {
                await login(req, res);
              }
              await check(req, res);
              return [during, auth.currentUser(req)?.id];
            }, as: 'alice');
            expect(got.status, 200, reason: got.body);
            expect(json.decode(got.body), [expected, after[isRefused ? 1 : 0]]);
          },
        );
      }
    }

    // As of a middleware, by an API key that it looks up in a database.
    for (var (id, sendsJwt, expected, after)
        in <(String?, bool, List<Object>, String?)>[
          (null, true, [401, 'bob', 'bob', 'old', true], 'bob'),
          (null, false, [401, 401, 401, 401, 401], null),
          ('key', true, ['key', 'bob', 'none', 401, true], 'key'),
          ('key', false, ['key', 401, 'none', 401, true], 'key'),
          ('bob', true, ['bob', 'bob', 'bob', 'old', true], 'bob'),
        ]) {
      for (var jwt in [
        if (sendsJwt) ...['read', 'reading'],
        'unread',
      ]) {
        for (var isRefused in [false, true]) {
          test('gives those who wait for a Future of '
              '${id ?? 'no user'}${sendsJwt ? '' : ', without a JWT'}'
              ', of a JWT that is $jwt, during a login that is '
              '${isRefused ? 'refused' : 'accepted'} later, no user of the '
              'login', () async {
            // A request that is signed in already renews its own JWT.
            var by = jwt == 'read' ? id ?? 'bob' : 'alice';
            var got = await run(
              (req, res, reading) async {
                if (jwt == 'read') {
                  isRead.complete();
                  await reading;
                }
                var isFound = Completer<void>();
                // A login of a request that has the user of its JWT asks for
                // this one too, and is not to wait for its own callback.
                var isPrompt = false;
                Future<User> find(Container _) async {
                  if (!isPrompt) await isFound.future;
                  return id == null
                      ? throw AngelHttpException.notAuthenticated()
                      : User(id);
                }

                jwt == 'read'
                    ? req.container!.registerFactory<Future<User>>(find)
                    : req.container!.registerLazySingleton<Future<User>>(find);
                var values = Future.wait([waiting(req, res), check(req, res)]);
                await pumpEventQueue();
                isPrompt = true;
                late List<Object?> during;
                var login = auth.authenticate(
                  'local',
                  AngelAuthOptions(
                    tokenCallback: (req, res, token, user) async {
                      isFound.complete();
                      await pumpEventQueue();
                      if (jwt != 'read') isRead.complete();
                      during = await values;
                      // Code of the callback itself has the user of the login.
                      expect(await check(req, res), true);
                      expect((await waiting(req, res)).take(3), [
                        by,
                        by,
                        by == 'key' ? 'none' : by,
                      ]);
                      if (isRefused) throw AngelHttpException.forbidden();
                      return null;
                    },
                    callback: (req, res, jwt) => true,
                  ),
                );
                if (isRefused) {
                  await expectLater(
                    () => login(req, res),
                    throwsA(
                      isA<AngelHttpException>().having(
                        (e) => e.statusCode,
                        'statusCode',
                        403,
                      ),
                    ),
                  );
                } else {
                  await login(req, res);
                }
                await check(req, res);
                return [
                  [...during.first as List, during.last],
                  auth.currentUser(req)?.id,
                ];
              },
              as: 'alice',
              reads: jwt != 'unread',
              sendsJwt: sendsJwt,
            );
            expect(got.status, 200, reason: got.body);
            expect(json.decode(got.body), [
              // The container has the user of a JWT that was read.
              [jwt == 'read' ? 'bob' : expected.first, ...expected.skip(1)],
              isRefused ? after : by,
            ]);
          });
        }
      }
    }

    for (var (id, isRefused, expected) in <(String?, bool, List<Object>)>[
      (null, false, [401, 'alice', 'alice', 'new']),
      (null, true, [401, 'bob', 'bob', 'old']),
      ('key', false, ['key', 'alice', 'none', 'new']),
      ('key', true, ['key', 'bob', 'none', 401]),
    ]) {
      test(
        'gives those who waited for a Future of ${id ?? 'no user'} first the '
        'user of the request once a login that began meanwhile is '
        '${isRefused ? 'refused' : 'accepted'}',
        () async {
          var got = await run(
            (req, res, reading) async {
              var isFound = Completer<void>();
              req.container!.registerLazySingleton<Future<User>>((_) async {
                await isFound.future;
                return id == null
                    ? throw AngelHttpException.notAuthenticated()
                    : User(id);
              });
              var values = waiting(req, res);
              await pumpEventQueue();
              var login = auth.authenticate(
                'local',
                AngelAuthOptions(
                  tokenCallback: (req, res, token, user) async {
                    token.payload['roles'] = ['new'];
                    isFound.complete();
                    await pumpEventQueue();
                    if (isRefused) throw AngelHttpException.forbidden();
                    return null;
                  },
                  callback: (req, res, jwt) => true,
                ),
              );
              try {
                await login(req, res);
              } on AngelHttpException catch (e) {
                expect((isRefused, e.statusCode), (true, 403));
              }
              isRead.complete();
              return values;
            },
            as: 'alice',
            reads: false,
          );
          expect(got.status, 200, reason: got.body);
          expect(json.decode(got.body), expected);
        },
      );
    }

    test('gives those who waited for a Future of no user first no user of a '
        'second login, after one that was refused', () async {
      var got = await run(
        (req, res, reading) async {
          var isFound = Completer<void>();
          req.container!.registerLazySingleton<Future<User>>((_) async {
            await isFound.future;
            throw AngelHttpException.notAuthenticated();
          });
          var values = waiting(req, res);
          await pumpEventQueue();
          late List<Object?> during;
          for (var completer in [isFound, isRead]) {
            var login = auth.authenticate(
              'local',
              AngelAuthOptions(
                tokenCallback: (req, res, token, user) async {
                  completer.complete();
                  await pumpEventQueue();
                  if (completer == isRead) during = await values;
                  throw AngelHttpException.forbidden();
                },
              ),
            );
            await expectLater(
              () => login(req, res),
              throwsA(isA<AngelHttpException>()),
            );
          }
          return during;
        },
        as: 'alice',
        reads: false,
      );
      expect(got.status, 200, reason: got.body);
      expect(json.decode(got.body), [401, 'bob', 'bob', 'old']);
    });

    test('gives those who wait for it a user registered since', () async {
      var got = await run((req, res, reading) async {
        var values = waiting(req, res);
        await pumpEventQueue();
        req.container!.registerSingleton<User>(const User('alice'));
        isRead.complete();
        return values;
      });
      expect(json.decode(got.body), ['alice', 401, 'alice', 401]);
    });

    for (var isKnown in [false, true]) {
      test('does not count once it is ignored'
          '${isKnown ? ', beside a registered user' : ''}', () async {
        var got = await run((req, res, reading) async {
          var values = waiting(req, res);
          await pumpEventQueue();
          // Of the same user, but not with the roles of the JWT.
          if (isKnown) req.container!.registerSingleton<User>(User('bob'));
          auth.ignoreRequestJwt(req);
          isRead.complete();
          return [
            await values,
            await check(req, res),
            auth.currentUser(req)?.id,
            auth.currentToken(req)?.userId,
            await waiting(req, res),
          ];
        });
        var none = isKnown ? ['bob', 401, 'bob', 401] : [401, 401, 401, 401];
        expect(json.decode(got.body), [
          none,
          isKnown ? true : 401,
          isKnown ? 'bob' : null,
          null,
          none,
        ]);
      });
    }

    test('that was read keeps its user once it is ignored', () async {
      var got = await run((req, res, reading) async {
        isRead.complete();
        await reading;
        auth.ignoreRequestJwt(req);
        return waiting(req, res);
      });
      expect(json.decode(got.body), ['bob', 'bob', 'bob', 'old']);
    });

    test('that is ignored during a login that is refused stays so', () async {
      var got = await run((req, res, reading) async {
        await expectLater(
          () => auth.authenticate(
            'local',
            AngelAuthOptions(
              tokenCallback: (req, res, token, user) {
                auth.ignoreRequestJwt(req);
                throw AngelHttpException.forbidden();
              },
            ),
          )(req, res),
          throwsA(isA<AngelHttpException>()),
        );
        isRead.complete();
        return [await reading, await check(req, res)];
      });
      expect(json.decode(got.body), [401, 401]);
    });

    for (var logsOut in [false, true]) {
      test('during a login that is refused is of the request after it'
          '${logsOut ? ', also if that logged out' : ''}', () async {
        var got = await run((req, res, reading) async {
          await expectLater(
            () => auth.authenticate(
              'local',
              AngelAuthOptions(
                tokenCallback: (req, res, token, user) async {
                  if (logsOut) await auth.logout()(req, res);
                  isRead.complete();
                  await reading;
                  throw AngelHttpException.forbidden();
                },
              ),
            )(req, res),
            throwsA(isA<AngelHttpException>()),
          );
          return [
            await check(req, res),
            auth.currentUser(req)?.id,
            auth.currentToken(req)?.userId,
            [...(await req.authorities).roles],
          ];
        });
        expect(got.status, 200, reason: got.body);
        expect(json.decode(got.body), [
          true,
          'bob',
          'bob',
          ['old'],
        ]);
      });
    }

    test('that is ignored stays so after a login that is refused', () async {
      // For its [auth], as it reads the JWT before it can be ignored.
      await run((req, res, reading) async => isRead.complete());
      var app = Angel();
      await app.configure(auth.configureServer);
      app.post('/', (RequestContext req, ResponseContext res) async {
        await req.parseBody();
        auth.ignoreRequestJwt(req);
        await expectLater(
          () => auth.authenticate(
            'local',
            AngelAuthOptions(
              tokenCallback: (req, res, token, user) =>
                  throw AngelHttpException.forbidden(),
            ),
          )(req, res),
          throwsA(isA<AngelHttpException>()),
        );
        return [await check(req, res)];
      });
      var got = await send(
        app,
        'POST',
        '/',
        cookie: AuthToken(userId: 'bob').serialize(auth.hmac),
        body: login('bob'),
      );
      expect(json.decode(got.body), [401]);
    });

    test('does not take the place of the token of a login', () async {
      late AuthToken ofLogin;
      var isKept = false;
      Set<String>? roles;
      var got = await run((req, res, reading) async {
        var answer = await auth.authenticate(
          'local',
          AngelAuthOptions(
            tokenCallback: (req, res, token, user) async {
              ofLogin = token;
              token.payload['roles'] = ['new'];
              isRead.complete();
              await reading;
              isKept = identical(auth.currentToken(req), token);
              return null;
            },
          ),
        )(req, res);
        isKept = isKept && identical(auth.currentToken(req), ofLogin);
        roles = (await req.authorities).roles;
        return answer;
      });
      var answer = json.decode(got.body) as Map;
      var token = AuthToken.validate(answer['token'] as String, auth.hmac);
      expect(token.payload['roles'], ['new']);
      expect(roles, {'new'});
      expect(isKept, isTrue);
      expect(token.lifeSpan, AngelAuth.defaultJwtLifeSpan);
    });
  });

  group('a Future of the user that a middleware registers', () {
    late Angel app;
    late AngelAuth<User> auth;
    late RequestHandler register;
    late List<String> out;

    setUp(() async {
      app = Angel();
      auth = AngelAuth<User>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) => users[username],
      );
      await app.configure(auth.configureServer);
      out = [];
      auth.onLogout.listen((user) => out.add(user.id));
      register = (req, res) {
        var key = req.headers!.value('x-key');
        if (key == null) return true;
        req.container!.registerLazySingleton<Future<User>>(
          (_) async => key == 'bad'
              ? throw AngelHttpException.notAuthenticated()
              : key == 'down'
              ? throw AngelHttpException.unavailable()
              : User(key),
        );
        return true;
      };
      app.fallback((req, res) => register(req, res));
      var posts = app.use('/posts', MapService()) as HookedService;
      posts.beforeAll(restrictToOwner(field: 'by', idOf: (User u) => u.id));
      for (var by in ['key', 'bob', 'alice']) {
        await posts.create(<String, dynamic>{'by': by});
      }
      app
        ..get(
          '/user',
          (RequestContext req, res) => req.container!.makeAsync<User>(),
          middleware: [requireAuthentication<User>()],
        )
        ..get('/role', (req, res) => 'ok', middleware: [requireRole('editor')])
        ..get('/out', (RequestContext req, ResponseContext res) async {
          await auth.logout()(req, res);
          return requireAuthentication<User>()(req, res);
        });
    });

    Future<Got> get(String path, {String? key, String? as}) => send(
      app,
      'GET',
      path,
      headers: {'x-key': ?key},
      cookie: as == null ? null : AuthToken(userId: as).serialize(auth.hmac),
    );

    for (var as in [null, 'bob']) {
      test(
        'is the user${as == null ? '' : ', and not that of a JWT'}',
        () async {
          var got = await get('/posts', key: 'key', as: as);
          expect(got.body, contains('"by":"key"'));
          expect(got.body, isNot(contains('bob')));
          expect((await get('/user', key: 'key', as: as)).body, '{"id":"key"}');
          // The roles are of a token, which is of another user, or none.
          expect((await get('/role', key: 'key', as: as)).status, 401);
          expect((await get('/out', key: 'key', as: as)).status, 401);
          expect(out, ['key']);
        },
      );

      test(
        'that is a 401 is no user${as == null ? '' : ', but the JWT has '
                  'one'}',
        () async {
          var got = await get('/posts', key: 'bad', as: as);
          expect(got.status, as == null ? 401 : 200);
          if (as != null) expect(got.body, contains('"by":"bob"'));
          expect((await get('/posts', key: 'down', as: as)).status, 503);
        },
      );
    }

    test('of the user of the JWT has its roles', () async {
      expect((await get('/role', key: 'bob', as: 'bob')).status, 200);
      expect((await get('/role', key: 'alice', as: 'alice')).status, 403);
    });

    test('may read the JWT itself', () async {
      register = (req, res) {
        req.container!.registerLazySingleton<Future<User>>((container) async {
          var token = await container.makeAsync<AuthToken>();
          await req.authorities;
          return User(token.userId, {'editor'});
        });
        return true;
      };
      expect((await get('/posts')).status, 401);
      expect((await get('/role')).status, 401);
      var got = await get('/posts', as: 'alice');
      expect(got.body, contains('"by":"alice"'));
      expect(got.body, isNot(contains('bob')));
      expect((await get('/role', as: 'alice')).status, 200);
      expect((await get('/user', as: 'alice')).body, '{"id":"alice"}');
    });

    test('is gone after a logout, until a login', () async {
      register = (req, res) {
        switch (req.headers!.value('x-kind')) {
          case 'future':
            req.container!.registerSingleton<Future<User>>(
              Future.value(User('key')),
            );
          case 'lazy future':
            req.container!.registerLazySingleton<Future<User>>(
              (_) async => User('key'),
            );
          case 'factory':
            req.container!.registerFactory<User>((_) => User('key'));
          case 'lazy':
            req.container!.registerLazySingleton<User>((_) => User('key'));
        }
        return true;
      };
      app.get('/again', (RequestContext req, ResponseContext res) async {
        var container = req.container!;
        Future<String> idOf(FutureOr<User> Function() find) async {
          try {
            return (await find()).id;
          } on AngelHttpException catch (e) {
            return '${e.statusCode}';
          } on UnsupportedError {
            // Not registered, and not made by reflection.
            return 'none';
          }
        }

        Future<List<String>> found() async => [
          await idOf(() => container.makeAsync<User>()),
          await idOf(() => container.make<Future<User>>()),
          await idOf(() => container.make<User>()),
        ];
        var out = anyOf(equals('401'), equals('none'));
        // Of a scope only, and then of the request, more than once.
        await container.runScoped(() async {
          await auth.logout()(req, res);
          expect(await found(), everyElement(out));
        });
        expect((await found()).first, 'key');
        for (var id in ['alice', 'bob']) {
          await auth.logout()(req, res);
          expect(await found(), everyElement(out));
          await auth.loginById(id, req, res);
          expect(await found(), [id, id, id]);
        }
        return 'ok';
      });
      for (var kind in ['future', 'lazy future', 'factory', 'lazy']) {
        var got = await send(app, 'GET', '/again', headers: {'x-kind': kind});
        expect(got.body, '"ok"', reason: kind);
      }
    });

    test('is back once a login that logged it out is refused', () async {
      for (var kind in ['future', 'factory']) {
        for (var nested in [false, true]) {
          app.post('/$kind$nested', (
            RequestContext req,
            ResponseContext res,
          ) async {
            var container = req.container!;
            RequestHandler login(
              FutureOr<void> Function(RequestContext, ResponseContext) body,
            ) => auth.authenticate(
              'local',
              AngelAuthOptions(
                canRespondWithJson: false,
                tokenCallback: (req, res, token, user) async {
                  await body(req, res);
                  return null;
                },
              ),
            );
            Future<void> logOut(RequestContext req, ResponseContext res) async {
              await auth.logout()(req, res);
              await expectLater(
                () => container.makeAsync<User>(),
                throwsA(isA<AngelHttpException>()),
              );
            }

            kind == 'future'
                ? container.registerFactory<Future<User>>(
                    (_) async => User('key'),
                  )
                : container.registerFactory<User>((_) => User('key'));
            // Of a request whose user is not known yet, as a strategy runs.
            var refused = kind == 'future'
                ? login((req, res) async {
                    if (nested) {
                      await auth.logout()(req, res);
                      await login((req, res) async {
                        await logOut(req, res);
                        await auth.loginById('alice', req, res);
                      })(req, res);
                    } else {
                      await logOut(req, res);
                    }
                    throw AngelHttpException.forbidden();
                  })
                : login((req, res) async {
                    await logOut(req, res);
                    throw AngelHttpException.forbidden();
                  });
            await expectLater(
              () => refused(req, res),
              throwsA(isA<AngelHttpException>()),
            );
            return container.makeAsync<User>();
          });
          var got = await send(
            app,
            'POST',
            '/$kind$nested',
            body: login('bob'),
          );
          expect(got.body, '{"id":"key"}', reason: '$kind, nested: $nested');
        }
      }
    });

    test('gives way to a login', () async {
      app.post('/login', (RequestContext req, ResponseContext res) async {
        await auth.authenticate(
          'local',
          AngelAuthOptions(canRespondWithJson: false),
        )(req, res);
        return auth.currentUser(req);
      });
      var got = await send(
        app,
        'POST',
        '/login',
        headers: {'x-key': 'key'},
        body: login('bob'),
      );
      expect(got.body, '{"id":"bob"}');
    });
  });

  test('forceBasicAuth answers a preflight, and no other OPTIONS', () async {
    var app = Angel(), ran = 0;
    app.all(
      '/',
      (req, res) => 'ran ${++ran}',
      middleware: [forceBasicAuth<User>()],
    );
    var got = await send(
      app,
      'OPTIONS',
      '/',
      headers: {'access-control-request-method': 'GET'},
    );
    expect(got.status, 204);
    expect(got.body, isEmpty);
    expect((await send(app, 'OPTIONS', '/')).status, 401);
    expect((await send(app, 'GET', '/')).status, 401);
    expect(ran, 0);
  });

  test('a Future that gives no user is no user', () async {
    var app = Angel();
    app.container.registerFactory<Future<ApiClient?>>((container) async {
      var key = container.make<RequestContext>().headers!.value('x-key');
      return key == null ? null : ApiClient(key);
    });
    app
      ..get(
        '/',
        (req, res) => 'ok',
        middleware: [requireAuthentication<ApiClient?>()],
      )
      ..get('/ask', (req, res) async {
        var ask = requireAuthentication<ApiClient?>() as Function;
        return '${await ask(req, res, throwError: false)}';
      });
    expect((await send(app, 'GET', '/')).status, 401);
    expect((await send(app, 'GET', '/ask')).body, '"false"');
    var headers = {'x-key': 'k'};
    expect((await send(app, 'GET', '/', headers: headers)).status, 200);
  });

  for (var type in ['none', 'of another type']) {
    test(
      'owner hooks take no user of the app, with an AngelAuth $type',
      () async {
        var app = Angel();
        app.container.registerSingleton<User>(const User('guest'));
        var auth = AngelAuth<Map<String, String>>(
          jwtKey: 'key',
          serializer: (user) => user['id']!,
          deserializer: (id) => {'id': id},
          enforceIp: false,
        );
        if (type != 'none') await app.configure(auth.configureServer);
        app.fallback((req, res) {
          if (req.headers!.value('x-user') case var id?) {
            req.container!.registerSingleton<User>(User(id));
          }
          return true;
        });
        var posts = app.use('/posts', MapService()) as HookedService;
        posts
          ..beforeAll(restrictToOwner(field: 'by', idOf: (User u) => u.id))
          ..beforeCreated.listen(
            associateCurrentUser(field: 'by', idOf: (User u) => u.id),
          );
        await posts.create(<String, dynamic>{'by': 'guest'});
        var jwt = AuthToken(userId: 'x').serialize(auth.hmac);
        for (var cookie in [null, jwt]) {
          for (var (method, path) in [
            ('GET', '/posts'),
            ('DELETE', '/posts/0'),
          ]) {
            expect((await send(app, method, path, cookie: cookie)).status, 401);
          }
          var got = await send(
            app,
            'POST',
            '/posts',
            cookie: cookie,
            body: {'a': 1},
          );
          expect(got.status, 401);
        }
        var got = await send(
          app,
          'GET',
          '/posts',
          headers: {'x-user': 'guest'},
        );
        expect(got.body, contains('"by":"guest"'));
      },
    );
  }

  test('a factory of the user that throws a 401 is no user', () async {
    var app = Angel();
    var auth = AngelAuth<User>(
      jwtKey: 'key',
      serializer: (user) => user.id,
      deserializer: (id) => users[id]!,
      enforceIp: false,
    );
    auth.strategies['local'] = LocalAuthStrategy(
      (username, password) => password == 'right' ? users[username] : null,
    );
    await app.configure(auth.configureServer);
    var status = 401;
    app
      ..fallback((req, res) {
        req.container!.registerFactory<User>(
          (_) => throw AngelHttpException(statusCode: status, message: ''),
        );
        return true;
      })
      ..get(
        '/',
        (req, res) => 'ok',
        middleware: [requireAuthentication<User>()],
      )
      ..get('/ignored', (RequestContext req, res) {
        auth.ignoreRequestJwt(req);
        return '${auth.currentUser(req)}';
      })
      ..post('/login', auth.authenticate('local'));
    expect((await send(app, 'GET', '/')).status, 401);
    expect((await send(app, 'GET', '/ignored')).body, '"null"');
    var got = await send(app, 'POST', '/login', body: login('bob'));
    expect(got.status, 200);
    got = await send(app, 'POST', '/login', body: login('bob', 'wrong'));
    expect(got.status, 401);
    // Another error is not of a request without a user.
    status = 503;
    expect((await send(app, 'GET', '/')).status, 503);
  });

  group('claims', () {
    test('of an exp before iat are refused', () {
      var now = DateTime.now().millisecondsSinceEpoch / 1000;
      for (var (iat, exp) in [
        (now + 3600, now - 3600),
        (now, 0),
        ('2026-01-01T00:00:00.000', -5),
      ]) {
        expect(
          () => AuthToken.fromMap({'sub': 'a', 'iat': iat, 'exp': exp}),
          throwsFormatException,
        );
      }
    });

    test('of an exp at iat are read, as expired', () {
      var token = AuthToken.fromMap({'sub': 'a', 'iat': 1000, 'exp': 1000});
      expect(token.isExpired(), isTrue);
    });
  });
}

void sessions<U>(String kind) => group('$kind:', () {
  late Angel app;
  late AngelAuth<U> auth;
  late List<String> events;
  var claims = false;

  AngelAuth<U> create({num? jwtLifeSpan, num? maxRenewedLifeSpan}) =>
      AngelAuth<U>(
        jwtKey: 'key',
        serializer: (user) => (user as User).id,
        deserializer: (id) => users[id] as U,
        authoritiesOf: (user, token) => claims
            ? Authorities.fromClaims(token.payload)
            : Authorities(roles: (user as User).roles),
        enforceIp: false,
        jwtLifeSpan: jwtLifeSpan,
        maxRenewedLifeSpan: maxRenewedLifeSpan,
      );

  String jwtOf(String id, {num lifeSpan = -1, Map<String, dynamic>? payload}) =>
      AuthToken(
        userId: id,
        lifeSpan: lifeSpan,
        payload: payload,
      ).serialize(auth.hmac);

  /// The user of the `token` cookie: `null` without one, `''` if expired.
  String? cookieOf(Got got) {
    var cookies = got.cookies.where((c) => c.name == 'token').toList();
    if (cookies.isEmpty) return null;
    var value = cookies.single.value;
    return value.isEmpty ? '' : AuthToken.parse(value).userId;
  }

  RequestHandler authenticate([AngelAuthTokenCallback<U>? callback]) =>
      auth.authenticate(
        'local',
        AngelAuthOptions<U>(tokenCallback: callback, canRespondWithJson: false),
      );

  /// Runs [handler], and goes on if it throws, as an optional login does.
  RequestHandler optional(RequestHandler handler) => (req, res) async {
    try {
      await handler(req, res);
    } on AngelHttpException catch (e) {
      events.add('refused ${e.statusCode}');
    }
    return true;
  };

  Never refuse(req, res, token, user) => throw AngelHttpException.forbidden();

  Future<Object> rolesOf(RequestContext req) async {
    try {
      return (await req.authorities).roles.join();
    } on AngelHttpException catch (e) {
      return e.statusCode;
    }
  }

  /// Answers the user registered in the request, and its roles.
  Future<Object?> whoami(RequestContext req, ResponseContext res) async {
    var container = req.container!;
    // First, as it reads the JWT.
    var roles = await rolesOf(req);
    var user = container.has<User>() ? container.make<User>().id : null;
    return '$user $roles';
  }

  Future<Got> run(
    List<RequestHandler> handlers, {
    String? as,
    String user = 'bob',
    String password = 'right',
  }) {
    app.post('/run', whoami, middleware: handlers);
    return send(
      app,
      'POST',
      '/run',
      cookie: as == null ? null : jwtOf(as),
      body: login(user, password),
    );
  }

  Future<void> configure(AngelAuth<U> of) async {
    app = Angel();
    auth = of;
    auth.strategies['local'] = LocalAuthStrategy<U>(
      (username, password) =>
          password == 'right' ? users[username] as U? : null,
    );
    await app.configure(auth.configureServer);
    events = [];
    auth.onLogin.listen((user) => events.add('in ${(user as User).id}'));
    auth.onLogout.listen((user) => events.add('out ${(user as User).id}'));
  }

  setUp(() async {
    claims = false;
    await configure(create());
  });

  group('login', () {
    for (var after in [false, true]) {
      test('keeps the JWT its tokenCallback logs in with'
          '${after ? ', after a logout' : ''}', () async {
        var got = await run([
          if (after) auth.logout(),
          authenticate((req, res, token, user) async {
            var own = AuthToken(
              userId: token.userId,
              lifeSpan: 1000,
              payload: {'mine': 1},
            );
            await auth.login(own, req, res);
          }),
        ]);
        var cookie = got.cookies.singleWhere((c) => c.name == 'token');
        var token = AuthToken.parse(cookie.value);
        expect(token.lifeSpan, closeTo(1000, 1));
        expect(token.payload, {'mine': 1});
      });
    }

    for (var (kind, isOwn) in [
      ('logs in with', true),
      ('logs in with in a login of its own', true),
      ('registers', false),
    ]) {
      for (var signedIn in [false, true]) {
        test(
          'answers with ${isOwn ? '' : 'its JWT, not '}the one that its '
          'tokenCallback $kind${signedIn ? ', of a user who was signed in' : ''}',
          () async {
            late AuthToken own;
            FutureOr<Object?> callback(
              RequestContext req,
              ResponseContext res,
              AuthToken token,
              U user,
            ) async {
              own = AuthToken(
                userId: token.userId,
                lifeSpan: 5000,
                payload: {'mine': 1},
              );
              if (kind == 'registers') {
                req.container!.replaceSingleton<AuthToken>(own);
              } else if (kind == 'logs in with') {
                await auth.login(own, req, res);
              } else {
                await auth.authenticate(
                  'local',
                  AngelAuthOptions<U>(
                    canRespondWithJson: false,
                    tokenCallback: (req, res, token, user) async {
                      await auth.login(own, req, res);
                      return null;
                    },
                  ),
                )(req, res);
              }
              return null;
            }

            app
              ..post(
                '/json',
                auth.authenticate(
                  'local',
                  AngelAuthOptions<U>(tokenCallback: callback),
                ),
                middleware: [if (signedIn) requireRole('editor')],
              )
              ..post(
                '/callback',
                auth.authenticate(
                  'local',
                  AngelAuthOptions<U>(
                    tokenCallback: callback,
                    callback: (req, res, jwt) => {'token': jwt},
                  ),
                ),
                middleware: [if (signedIn) requireRole('editor')],
              );
            for (var path in ['/json', '/callback']) {
              var got = await send(
                app,
                'POST',
                path,
                cookie: signedIn ? jwtOf('bob') : null,
                body: login('bob'),
              );
              expect(got.status, 200);
              var jwt = (json.decode(got.body) as Map)['token'] as String;
              expect(got.cookies.single.value, jwt);
              var token = AuthToken.parse(jwt);
              expect(token.payload, isOwn ? {'mine': 1} : isEmpty);
              expect(token.lifeSpan < 6000, isOwn);
            }
          },
        );
      }
    }

    test('tells onLogin of one in its tokenCallback once accepted', () async {
      await run([
        authenticate((req, res, token, user) async {
          await auth.login(token, req, res);
          await Future<void>.delayed(Duration.zero);
          events.add('callback');
        }),
      ]);
      expect(events, ['callback', 'in bob', 'in bob']);
    });

    for (var as in [null, 'bob']) {
      test('with a logout in its tokenCallback is a 401 without a JWT'
          '${as == null ? '' : ', of a user who was signed in'}', () async {
        var called = false;
        for (var callback in [null, (req, res, jwt) => called = true]) {
          await configure(create());
          var got = await run([
            if (as != null) requireRole('editor'),
            auth.authenticate(
              'local',
              AngelAuthOptions<U>(
                tokenCallback: (req, res, token, user) async {
                  await auth.logout()(req, res);
                },
                callback: callback,
              ),
            ),
          ], as: as);
          expect(got.status, 401);
          expect(got.body, isNot(contains('token')));
          expect(cookieOf(got), '');
          expect(events, ['out bob']);
        }
        expect(called, isFalse);
      });
    }

    for (var how in ['signIn', 'authenticate']) {
      for (var out in [false, true]) {
        test('whose tokenCallback signs its user in, by $how'
            '${out ? ' after a logout' : ''}, is told of once', () async {
          auth.strategies['guest'] = LocalAuthStrategy<U>(
            (username, password) => users['bob'] as U?,
          );
          var got = await run([
            authenticate((req, res, token, user) async {
              if (out) await auth.logout()(req, res);
              if (how == 'signIn') {
                auth.signIn(req, token, const User('bob', {'viewer'}) as U);
              } else {
                await auth.authenticate(
                  'guest',
                  AngelAuthOptions<U>(canRespondWithJson: false),
                )(req, res);
              }
            }),
          ]);
          expect(got.body, how == 'signIn' ? '"bob viewer"' : '"bob editor"');
          expect(cookieOf(got), 'bob');
          expect(events, [if (out) 'out bob', 'in bob']);
        });
      }
    }

    for (var how in ['loginById', 'signIn', 'authenticate']) {
      test('whose tokenCallback signs another user in, by $how, gives the JWT '
          'of that one', () async {
        String? given;
        for (var callback in [
          null,
          (RequestContext req, ResponseContext res, String jwt) {
            given = AuthToken.parse(jwt).userId;
            return true;
          },
        ]) {
          await configure(create());
          auth.strategies['guest'] = LocalAuthStrategy<U>(
            (username, password) => users['bob'] as U?,
          );
          var got = await run([
            auth.authenticate(
              'local',
              AngelAuthOptions<U>(
                tokenCallback: (req, res, token, user) async {
                  await auth.logout()(req, res);
                  switch (how) {
                    case 'loginById':
                      await auth.loginById('bob', req, res);
                    case 'signIn':
                      auth.signIn(
                        req,
                        AuthToken(userId: 'bob'),
                        users['bob'] as U,
                      );
                    default:
                      await auth.authenticate(
                        'guest',
                        AngelAuthOptions<U>(canRespondWithJson: false),
                      )(req, res);
                  }
                },
                callback: callback,
              ),
            ),
          ], user: 'alice');
          expect(got.status, 200);
          if (callback == null) {
            var body = json.decode(got.body) as Map;
            expect(body['data'], {'id': 'bob'});
            expect(AuthToken.parse(body['token'] as String).userId, 'bob');
          }
          // One of signIn sets no cookie, but the login that it is in does.
          expect(cookieOf(got), 'bob');
          expect(events, ['out alice', if (how != 'signIn') 'in bob']);
        }
        expect(given, 'bob');
      });
    }

    test('with a logout in its tokenCallback may be answered by it, or '
        'redirect', () async {
      var got = await run([
        authenticate((req, res, token, user) async {
          await auth.logout()(req, res);
          return {'suspended': true};
        }),
      ]);
      expect(got.body, '{"suspended":true}');

      await configure(create());
      got = await run([
        auth.authenticate(
          'local',
          AngelAuthOptions<U>(
            failureRedirect: '/suspended',
            tokenCallback: (req, res, token, user) async {
              await auth.logout()(req, res);
            },
          ),
        ),
      ]);
      expect(got.status, 302);
      expect(got.headers.value('location'), '/suspended');
      expect(cookieOf(got), '');
    });

    test('of no user before', () async {
      var got = await run([authenticate()]);
      expect(got.body, '"bob editor"');
      expect(cookieOf(got), 'bob');
      expect(events, ['in bob']);
    });

    test('over the cookie of another, which no handler read', () async {
      var got = await run([authenticate()], as: 'alice');
      expect(got.body, '"bob editor"');
      expect(cookieOf(got), 'bob');
    });

    test('over a user who is signed in keeps that user', () async {
      var got = await run([requireRole('admin'), authenticate()], as: 'alice');
      expect(got.body, '"alice admin"');
      expect(cookieOf(got), 'alice');
      expect(events, isEmpty);
    });

    test('answered true by its tokenCallback goes on, signed in', () async {
      var got = await run([authenticate((req, res, token, user) => true)]);
      expect(got.body, '"bob editor"');
    });

    test(
      'reads roles that its tokenCallback adds after reading them',
      () async {
        claims = true;
        Object? before;
        var got = await run([
          authenticate((req, res, token, user) async {
            before = await rolesOf(req);
            token.payload['roles'] = ['admin'];
          }),
          requireRole('admin'),
        ]);
        expect(before, '');
        expect(got.body, '"bob admin"');
      },
    );
  });

  group('logout', () {
    for (var read in [false, true]) {
      var before = [if (read) null];
      List<RequestHandler> after(List<RequestHandler> handlers) => [
        for (var _ in before) requireRole('admin'),
        auth.logout(),
        ...handlers,
      ];

      group(read ? 'of a user read before,' : 'of a user not read,', () {
        test('then a login checks the credentials', () async {
          Object? inCallback;
          var got = await run(
            after([
              authenticate((req, res, token, user) async {
                inCallback = await rolesOf(req);
              }),
            ]),
            as: 'alice',
          );
          expect(got.status, 200);
          expect(cookieOf(got), 'bob');
          expect(inCallback, 'editor');
          expect(events, ['out alice', 'in bob']);
          expect(got.body, '"bob editor"');
        });

        test('then a wrong password is a 401', () async {
          var got = await run(
            after([authenticate()]),
            as: 'alice',
            password: 'wrong',
          );
          expect(got.status, 401);
          expect(cookieOf(got), isNot('alice'));
          expect(events, ['out alice']);
        });

        test('then a login of the same user', () async {
          var got = await run(
            after([authenticate()]),
            as: 'alice',
            user: 'alice',
          );
          expect(got.body, '"alice admin"');
          expect(cookieOf(got), 'alice');
          expect(events, ['out alice', 'in alice']);
        });

        test('then loginById', () async {
          var got = await run(
            after([
              (req, res) async {
                await auth.loginById('bob', req, res);
                return true;
              },
            ]),
            as: 'alice',
          );
          expect(cookieOf(got), 'bob');
          expect(got.body, '"bob editor"');
        });

        test('there is no user', () async {
          var got = await run(after([]), as: 'alice');
          expect(got.body, '"null 401"');
          expect(cookieOf(got), '');
          for (var check in [
            requireRole('admin'),
            requireAuthentication<User>(),
            requireAuthentication<U>(),
          ]) {
            await configure(create());
            expect((await run(after([check]), as: 'alice')).status, 401);
          }
        });

        test('a second one tells of no user', () async {
          await run(after([auth.logout()]), as: 'alice');
          expect(events, ['out alice']);
        });

        test('then a refused login leaves it logged out', () async {
          var got = await run(
            after([optional(authenticate(refuse))]),
            as: 'alice',
          );
          expect(got.body, '"null 401"');
          expect(cookieOf(got), '');
        });

        test('the tokenCallback of a login has only the new user', () async {
          var got = await run(
            after([
              authenticate((req, res, token, user) async {
                var container = req.container!;
                events.addAll([
                  container.make<User>().id,
                  (await container.makeAsync<User>()).id,
                  (await container.makeAsync<AuthToken>()).userId,
                  '${await rolesOf(req)}',
                ]);
              }),
            ]),
            as: 'alice',
          );
          expect(got.body, '"bob editor"');
          expect(events, [
            'out alice',
            'bob',
            'bob',
            'bob',
            'editor',
            'in bob',
          ]);
        });
      });
    }

    test('then a login has owner hooks of the new user', () async {
      var posts = app.use('/posts', MapService()) as HookedService;
      posts
        ..beforeCreated.listen(
          associateCurrentUser(field: 'authorId', idOf: (User u) => u.id),
        )
        ..beforeAll(
          restrictToOwner(
            field: 'authorId',
            idOf: (User u) => u.id,
            bypassRoles: ['admin'],
          ),
        );
      await posts.create(<String, dynamic>{'authorId': 'alice'});
      Object? owner;
      List? listed;
      var got = await run([
        requireRole('admin'),
        auth.logout(),
        authenticate((req, res, token, user) async {
          var params = {'__requestctx': req, '__responsectx': res};
          var post = await posts.create(<String, dynamic>{'a': 1}, params);
          owner = post['authorId'];
          listed = await posts.index(params);
        }),
      ], as: 'alice');
      expect(got.status, 200);
      expect(owner, 'bob');
      expect(listed!.map((post) => post['authorId']), ['bob']);
    });

    test('of no user, then a login', () async {
      var got = await run([auth.logout(), authenticate()]);
      expect(got.body, '"bob editor"');
      expect(cookieOf(got), 'bob');
    });
  });

  group('a login that tokenCallback refuses', () {
    for (var as in [null, 'bob']) {
      var kindOf = as == null ? 'without a cookie' : 'over another\'s cookie';

      test('leaves the request as it was, $kindOf', () async {
        var got = await run(
          [optional(authenticate(refuse))],
          as: as,
          user: 'alice',
        );
        expect(got.body, as == null ? '"null 401"' : '"bob editor"');
        expect(cookieOf(got), isNull);
        expect(events, ['refused 403']);
      });

      test('leaves nothing to inject, $kindOf', () async {
        await run(
          [
            optional(authenticate(refuse)),
            (req, res) {
              events.add('${req.container!.has<User>()}');
              events.add('${req.container!.has<AuthToken>()}');
              return true;
            },
          ],
          as: as,
          user: 'alice',
        );
        expect(events, ['refused 403', 'false', 'false']);
      });

      test('passes checks only as the user of the JWT, $kindOf', () async {
        for (var (check, status) in [
          (requireRole('admin'), as == null ? 401 : 403),
          (requireAuthentication<U>(), as == null ? 401 : 200),
        ]) {
          await configure(create());
          var got = await run(
            [optional(authenticate(refuse)), check],
            as: as,
            user: 'alice',
          );
          expect(got.status, status);
          if (status == 200) expect(got.body, '"bob editor"');
        }
      });

      test('gives owner hooks the user of the JWT, $kindOf', () async {
        var posts = app.use('/posts', MapService()) as HookedService;
        posts.beforeAll(
          restrictToOwner(field: 'authorId', idOf: (User u) => u.id),
        );
        await posts.create({'authorId': 'alice'});
        await posts.create({'authorId': 'bob'});
        app.fallback(optional(authenticate(refuse)));
        app.post('/list', (RequestContext req, ResponseContext res) async {
          List listed = await posts.index({
            '__requestctx': req,
            '__responsectx': res,
          });
          return listed.map((post) => post['authorId']).join();
        });
        var got = await send(
          app,
          'POST',
          '/list',
          cookie: as == null ? null : jwtOf(as),
          body: login('alice'),
        );
        expect(got.status, as == null ? 401 : 200);
        if (as != null) expect(got.body, '"bob"');
      });
    }

    for (var user in ['alice', 'bob']) {
      test('lets a login of $user after it sign in', () async {
        var got = await run([
          optional(authenticate(refuse)),
          (req, res) async {
            await auth.loginById(user, req, res);
            return true;
          },
          requireAuthentication<User>(),
          requireAuthentication<U>(),
        ], user: 'alice');
        expect(got.body, user == 'alice' ? '"alice admin"' : '"bob editor"');
        expect(cookieOf(got), user);
        expect(events, ['refused 403', 'in $user']);
      });
    }

    test('undoes one that the callback made itself', () async {
      for (var id in ['alice', 'bob']) {
        await configure(create());
        var got = await run([
          optional(
            authenticate((req, res, token, user) async {
              await auth.loginById(id, req, res);
              throw AngelHttpException.forbidden();
            }),
          ),
        ]);
        expect(got.body, '"null 401"');
        expect(cookieOf(got), isNull);
        expect(events, ['refused 403']);
      }
    });

    for (var nested in [false, true]) {
      test('tells of no login after a logout in the callback'
          '${nested ? ', as of authenticate' : ''}', () async {
        for (var refused in [true, false]) {
          await configure(create());
          await run([
            optional(
              authenticate((req, res, token, user) async {
                await auth.logout()(req, res);
                await (nested
                    ? authenticate()(req, res)
                    : auth.loginById('alice', req, res));
                await auth.loginById('bob', req, res);
                await Future<void>.delayed(Duration.zero);
                events.add('callback');
                if (refused) throw AngelHttpException.forbidden();
              }),
            ),
          ]);
          expect(
            events,
            refused
                ? ['callback', 'refused 403']
                : [
                    'callback',
                    'out bob',
                    nested ? 'in bob' : 'in alice',
                    // Of loginById; the first login is of no one any more.
                    'in bob',
                  ],
          );
        }
      });
    }

    test('undoes a logout that the callback made', () async {
      var got = await run([
        requireRole('admin'),
        optional(
          authenticate((req, res, token, user) async {
            await auth.logout()(req, res);
            throw AngelHttpException.forbidden();
          }),
        ),
      ], as: 'alice');
      expect(got.body, '"alice admin"');
      expect(cookieOf(got), isNull);
    });

    test('leaves no roles to what the callback started', () async {
      for (var refused in [true, false]) {
        await configure(create());
        late Future<Object> later;
        await run([
          optional(
            authenticate((req, res, token, user) {
              later = Future.delayed(
                const Duration(milliseconds: 20),
                () => rolesOf(req),
              );
              if (refused) throw AngelHttpException.forbidden();
            }),
          ),
        ]);
        expect(await later, refused ? 401 : 'editor');
      }
    });

    test('then a logout is of the user of the JWT', () async {
      await run(
        [optional(authenticate(refuse)), auth.logout()],
        as: 'bob',
        user: 'alice',
      );
      expect(events, ['refused 403', 'out bob']);
    });

    test('does not change the payload of the request\'s own JWT', () async {
      claims = true;
      app.post(
        '/run',
        whoami,
        middleware: [
          requireRole('editor'),
          optional(
            authenticate((req, res, token, user) {
              (token.payload['roles'] as List).add('admin');
              (token.payload['nested'] as Map)['list'][0]['a'] = 2;
              throw AngelHttpException.forbidden();
            }),
          ),
          (RequestContext req, ResponseContext res) {
            events.add('${req.container!.make<AuthToken>().payload['nested']}');
            return true;
          },
        ],
      );
      var payload = {
        'roles': ['editor'],
        'nested': {
          'list': [
            {'a': 1},
          ],
        },
      };
      var got = await send(
        app,
        'POST',
        '/run',
        cookie: jwtOf('bob', payload: payload),
        body: login('bob'),
      );
      expect(got.body, '"bob editor"');
      expect(events.last, '{list: [{a: 1}]}');
    });

    test('of a user who is signed in keeps them signed in', () async {
      var got = await run([
        requireRole('admin'),
        optional(authenticate(refuse)),
      ], as: 'alice');
      expect(got.body, '"alice admin"');
    });

    test('keeps no AuthToken that makeAsync gave the callback', () async {
      var got = await run([
        optional(
          authenticate((req, res, token, user) async {
            var made = await req.container!.makeAsync<AuthToken>();
            events.add(made.userId);
            throw AngelHttpException.forbidden();
          }),
        ),
        requireRole('editor'),
      ]);
      expect(events, ['bob', 'refused 403']);
      expect(got.status, 401);
    });
  });

  group('the actions of a socket', () {
    /// Runs [actions] of one request, each in a scope, as a WebSocket's.
    Future<List<Object?>> act(
      List<Future<Object?> Function(RequestContext, ResponseContext)> actions, {
      String? as,
      bool atOnce = false,
    }) async {
      var results = <Object?>[];
      app.get('/act', (RequestContext req, ResponseContext res) async {
        Future<Object?> scoped(
          Future<Object?> Function(RequestContext, ResponseContext) action,
        ) => req.container!.runScoped(() => action(req, res));
        if (atOnce) {
          results = await Future.wait(actions.map(scoped));
        } else {
          for (var action in actions) {
            results.add(await scoped(action));
          }
        }
        return 'ok';
      });
      var cookie = as == null ? null : jwtOf(as);
      expect((await send(app, 'GET', '/act', cookie: cookie)).status, 200);
      return results;
    }

    Future<Object?> asAlice(RequestContext req, ResponseContext res) async {
      await auth.loginById('alice', req, res);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      return whoami(req, res);
    }

    Future<Object?> asBob(RequestContext req, ResponseContext res) async {
      await auth.loginById('bob', req, res);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      return whoami(req, res);
    }

    test('do not keep the login of another', () async {
      expect(await act([asAlice, whoami, asBob, whoami]), [
        'alice admin',
        'null 401',
        'bob editor',
        'null 401',
      ]);
    });

    test('at once do not mix their logins', () async {
      expect(await act([asAlice, asBob, whoami], atOnce: true), [
        'alice admin',
        'bob editor',
        'null 401',
      ]);
    });

    test('keep the user of the JWT of the request', () async {
      Future<Object?> roles(RequestContext req, ResponseContext res) =>
          rolesOf(req);
      expect(await act([roles, asAlice, roles], as: 'bob'), [
        'editor',
        'alice admin',
        'editor',
      ]);
    });

    test('may log out and in, or be refused, on their own', () async {
      Future<Object?> out(RequestContext req, ResponseContext res) async {
        await auth.logout()(req, res);
        var after = await rolesOf(req);
        await auth.loginById('alice', req, res);
        return '$after, ${await whoami(req, res)}';
      }

      Future<Object?> roles(RequestContext req, ResponseContext res) =>
          rolesOf(req);

      app.get('/socket', (RequestContext req, ResponseContext res) async {
        // Signed in as a whole, and not only for an action.
        await auth.loginById('bob', req, res);
        var got = [
          await req.container!.runScoped(() => out(req, res)),
          await req.container!.runScoped(() => roles(req, res)),
        ];
        return got.join('; ');
      });
      var got = await send(app, 'GET', '/socket');
      expect(got.body, '"401, alice admin; editor"');
    });

    test('of one user have the roles of their own token', () async {
      claims = true;
      Future<Object?> Function(RequestContext, ResponseContext) withRole(
        String role,
      ) => (req, res) async {
        var payload = {
          'roles': [role],
        };
        await auth.login(AuthToken(userId: 'bob', payload: payload), req, res);
        return whoami(req, res);
      };
      expect(await act([withRole('admin'), withRole('viewer')]), [
        'bob admin',
        'bob viewer',
      ]);
    });
  });

  group('a JWT that never expires, renewed,', () {
    const hour = 3600000;

    Future<(num, int?)> renewed(num? max) async {
      await configure(create(jwtLifeSpan: hour, maxRenewedLifeSpan: max));
      var got = await send(app, 'POST', '/auth/token', cookie: jwtOf('bob'));
      var cookie = got.cookies.single;
      return (AuthToken.parse(cookie.value).lifeSpan, cookie.maxAge);
    }

    test('never expires with no limit, nor does its cookie soon', () async {
      var (lifeSpan, maxAge) = await renewed(-1);
      expect(lifeSpan, -1);
      expect(maxAge, const Duration(days: 400).inSeconds);
    });

    test('has the limit otherwise', () async {
      expect((await renewed(null)).$1, closeTo(hour, 1));
      expect((await renewed(30 * hour)).$1, closeTo(30 * hour, 1));
    });
  });
});
