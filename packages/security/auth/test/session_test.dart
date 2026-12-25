import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:test/test.dart';

import 'regression_test.dart' show Got, User, login, send;

const users = {
  'alice': User('alice', {'admin'}),
  'bob': User('bob', {'editor'}, {'posts:write'}),
};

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

    test('with a logout in its tokenCallback leaves no user', () async {
      var got = await run([
        authenticate((req, res, token, user) async {
          await auth.logout()(req, res);
        }),
      ]);
      expect(got.body, '"null 401"');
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
