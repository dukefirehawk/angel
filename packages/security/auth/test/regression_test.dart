import 'dart:convert';
import 'dart:io';

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_mock_request/angel3_mock_request.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

class User implements HasAuthorities {
  final String id;
  @override
  final Set<String> roles;
  @override
  final Set<String> permissions;

  const User(this.id, [this.roles = const {}, this.permissions = const {}]);

  Map<String, dynamic> toJson() => {'id': id};
}

/// A subclass of an untyped [AngelAuth].
class UntypedAuth extends AngelAuth {
  UntypedAuth() : super(serializer: (u) => '$u', deserializer: (id) => id);
}

const users = {
  'alice': User('alice', {'admin'}),
  'bob': User('bob', {'editor'}),
};

const day = Duration(days: 1);

typedef Got = ({
  int status,
  String body,
  List<Cookie> cookies,
  HttpHeaders headers,
});

AngelAuth<User> newAuth({num? jwtLifeSpan}) {
  var auth = AngelAuth<User>(
    jwtKey: 'key',
    serializer: (user) => user.id,
    // Throws a 404 of an unknown user, as the `read` of a service does.
    deserializer: (id) => users[id] ?? (throw AngelHttpException.notFound()),
    jwtLifeSpan: jwtLifeSpan,
    enforceIp: false,
  );
  auth.strategies['local'] = LocalAuthStrategy(
    (username, password) => password == 'right' ? users[username] : null,
  );
  return auth;
}

Future<Got> send(
  Angel app,
  String method,
  String path, {
  Map<String, String> headers = const {},
  String? cookie,
  Object? body,
}) async {
  var rq = MockHttpRequest(method, Uri.parse(path));
  if (cookie != null) rq.cookies.add(Cookie('token', cookie));
  rq.headers.add('accept', 'application/json');
  headers.forEach(rq.headers.add);
  if (body != null) {
    rq.headers.contentType = ContentType.json;
    rq.write(json.encode(body));
  }
  await rq.close();
  await AngelHttp(app).handleRequest(rq);
  return (
    status: rq.response.statusCode,
    body: await rq.response.transform(utf8.decoder).join(),
    cookies: rq.response.cookies,
    headers: rq.response.headers,
  );
}

Map<String, String> login(String username, [String password = 'right']) => {
  'username': username,
  'password': password,
};

void main() {
  late Angel app;
  late AngelAuth<User> auth;

  String jwtOf(String id, {num lifeSpan = -1, Map<String, dynamic>? payload}) =>
      AuthToken(
        userId: id,
        lifeSpan: lifeSpan,
        payload: payload,
      ).serialize(auth.hmac);

  AuthToken tokenOf(Got got) => AuthToken.parse(
    got.cookies.singleWhere((cookie) => cookie.name == 'token').value,
  );

  setUp(() async {
    app = Angel();
    auth = newAuth();
    await app.configure(auth.configureServer);
  });

  group('OPTIONS', () {
    const preflight = {
      'origin': 'https://example.com',
      'access-control-request-method': 'POST',
    };
    var ran = false;

    setUp(() {
      ran = false;
      String handler(RequestContext req, ResponseContext res) {
        ran = true;
        return 'secret';
      }

      app.all('/role', handler, middleware: [requireRole('admin')]);
      app.all('/user', handler, middleware: [requireAuthentication<User>()]);
    });

    for (var path in ['/role', '/user']) {
      test('without a user is a 401 at $path', () async {
        var got = await send(app, 'OPTIONS', path);
        expect(got.status, 401);
        expect(got.headers.value('www-authenticate'), 'Bearer');
        expect(ran, isFalse);
      });

      test('of a preflight is an empty 204 at $path', () async {
        var got = await send(app, 'OPTIONS', path, headers: preflight);
        expect(got.status, 204);
        expect(got.body, isEmpty);
        expect(ran, isFalse);
      });

      test('of a user who is allowed runs the handler at $path', () async {
        var got = await send(
          app,
          'OPTIONS',
          path,
          headers: {'authorization': 'Bearer ${jwtOf('alice')}'},
        );
        expect(got.status, 200);
        expect(ran, isTrue);
      });
    }

    test('of a user without the role is a 403', () async {
      var got = await send(
        app,
        'OPTIONS',
        '/role',
        headers: {'authorization': 'Bearer ${jwtOf('bob')}'},
      );
      expect(got.status, 403);
      expect(ran, isFalse);
    });

    test('of a preflight keeps the headers set before', () async {
      app.all(
        '/cors',
        (req, res) => 'secret',
        middleware: [
          (RequestContext req, ResponseContext res) {
            res.headers['access-control-allow-origin'] = '*';
            return true;
          },
          requireRole('admin'),
        ],
      );
      var got = await send(app, 'OPTIONS', '/cors', headers: preflight);
      expect(got.status, 204);
      expect(got.headers.value('access-control-allow-origin'), '*');
    });

    test('is not answered with throwError: false', () async {
      app.all('/maybe', (RequestContext req, ResponseContext res) async {
        var check = requireAuthentication<User>() as Function;
        var known = await check(req, res, throwError: false);
        return 'known: $known';
      });
      var got = await send(app, 'OPTIONS', '/maybe', headers: preflight);
      expect(got.status, 200);
      expect(got.body, contains('known: false'));
    });
  });

  group('authorities in tokenCallback', () {
    setUp(() {
      app.post(
        '/login',
        auth.authenticate(
          'local',
          AngelAuthOptions(
            tokenCallback: (req, res, token, user) async {
              token.payload['roles'] = (await req.authorities).roles.toList();
              return null;
            },
          ),
        ),
      );
    });

    test('are of the new user, not of the old cookie', () async {
      var got = await send(
        app,
        'POST',
        '/login',
        cookie: jwtOf('alice'),
        body: login('bob'),
      );
      expect(got.status, 200);
      expect(tokenOf(got).userId, 'bob');
      expect(tokenOf(got).payload['roles'], ['editor']);
    });

    test('are known without an old cookie', () async {
      var got = await send(app, 'POST', '/login', body: login('bob'));
      expect(got.status, 200);
      expect(tokenOf(got).payload['roles'], ['editor']);
    });
  });

  test('a JWT of another user gives no roles to a registered user', () async {
    app.get(
      '/admin',
      (req, res) => 'secret',
      middleware: [
        (RequestContext req, ResponseContext res) {
          req.container!.registerSingleton<User>(users['bob']!);
          return true;
        },
        requireRole('admin'),
      ],
    );
    var got = await send(app, 'GET', '/admin', cookie: jwtOf('alice'));
    expect(got.status, 401);
    // Of the same user, the JWT counts.
    got = await send(app, 'GET', '/admin', cookie: jwtOf('bob'));
    expect(got.status, 403);
  });

  test('the JWT reissued to a signed-in user keeps its payload', () async {
    app.post(
      '/login',
      auth.authenticate('local'),
      middleware: [requireAuthentication<User>()],
    );
    var got = await send(
      app,
      'POST',
      '/login',
      cookie: jwtOf('alice', lifeSpan: 300000, payload: {'tenant': 'red'}),
    );
    expect(got.status, 200);
    expect(tokenOf(got).payload, {'tenant': 'red'});
    // Nor does it last longer than the one it replaces was to.
    expect(tokenOf(got).lifeSpan, closeTo(300000, 1));
  });

  group('lifespan', () {
    test('of an exp before iat is expired', () {
      var token = AuthToken.fromMap({'sub': 'a', 'iat': 1700000000, 'exp': 0});
      expect(token.isExpired(), isTrue);
    });

    test('of an exp that is not a number is refused', () {
      for (var iat in [1700000000, '2026-01-01T00:00:00.000']) {
        expect(
          () => AuthToken.fromMap({'sub': 'a', 'iat': iat, 'exp': 'soon'}),
          throwsFormatException,
        );
      }
    });

    test('of no exp, or a -1 before 10.0.0, never expires', () {
      expect(
        AuthToken.fromMap({'sub': 'a', 'iat': 1700000000}).expiresAt,
        isNull,
      );
      expect(
        AuthToken.fromMap({
          'sub': 'a',
          'iat': '2026-01-01T00:00:00.000',
          'exp': -1,
        }).expiresAt,
        isNull,
      );
    });

    test('is kept by a revival', () async {
      var minutes = const Duration(minutes: 5).inMilliseconds;
      var got = await send(
        app,
        'POST',
        '/auth/token',
        cookie: jwtOf('alice', lifeSpan: minutes),
      );
      expect(got.status, 200);
      expect(tokenOf(got).lifeSpan, closeTo(minutes, 1));
    });

    test('of a JWT that never expires is the default once revived', () async {
      var got = await send(app, 'POST', '/auth/token', cookie: jwtOf('alice'));
      expect(tokenOf(got).lifeSpan, closeTo(day.inMilliseconds, 1));
    });

    test('of the token is that of its cookie', () async {
      app.post(
        '/login',
        auth.authenticate(
          'local',
          AngelAuthOptions(
            tokenCallback: (req, res, token, user) {
              token.lifeSpan = (day * 30).inMilliseconds;
            },
          ),
        ),
      );
      var got = await send(app, 'POST', '/login', body: login('bob'));
      var cookie = got.cookies.singleWhere((c) => c.name == 'token');
      expect(cookie.maxAge, closeTo((day * 30).inSeconds, 5));
      expect(
        cookie.expires!.difference(DateTime.now()).inSeconds,
        closeTo((day * 30).inSeconds, 5),
      );
    });
  });

  test('a login after a logout in one request sets the new cookie', () async {
    app.post('/switch', (RequestContext req, ResponseContext res) async {
      await auth.loginById('bob', req, res);
      return 'ok';
    }, middleware: [auth.logout()]);
    var got = await send(app, 'POST', '/switch', cookie: jwtOf('alice'));
    expect(got.status, 200);
    expect(tokenOf(got).userId, 'bob');
  });

  test('a JWT of a user the deserializer throws a 404 of is a 401', () async {
    app.get(
      '/me',
      (req, res) => 'me',
      middleware: [requireAuthentication<User>()],
    );
    var got = await send(app, 'GET', '/me', cookie: jwtOf('gone'));
    expect(got.status, 401);
    expect(got.headers.value('www-authenticate'), 'Bearer');
    got = await send(app, 'POST', '/auth/token', cookie: jwtOf('gone'));
    expect(got.status, 401);
  });

  group('an untyped AngelAuth', () {
    test('logs in with a tokenCallback', () async {
      var app = Angel();
      var auth = AngelAuth<dynamic>(
        serializer: (u) => u['id'] as String,
        deserializer: (id) => {'id': id},
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy((u, p) => {'id': '$u'});
      await app.configure(auth.configureServer);
      app.post(
        '/login',
        auth.authenticate(
          'local',
          AngelAuthOptions(tokenCallback: (req, res, token, user) => null),
        ),
      );
      var got = await send(app, 'POST', '/login', body: login('bob'));
      expect(got.status, 200);
      expect(json.decode(got.body)['data'], {'id': 'bob'});
    });

    test('gives the authorities of the user who logs in', () async {
      var app = Angel();
      var auth = AngelAuth<dynamic>(
        jwtKey: 'key',
        serializer: (u) => u['id'] as String,
        deserializer: (id) => {'id': id},
        authoritiesOf: (user, token) => Authorities(roles: {'${user['id']}'}),
        enforceIp: false,
      );
      auth.strategies['local'] = LocalAuthStrategy((u, p) => {'id': '$u'});
      await app.configure(auth.configureServer);
      Object? roles;
      app.post(
        '/login',
        auth.authenticate(
          'local',
          AngelAuthOptions(
            tokenCallback: (req, res, token, user) async {
              roles = (await req.authorities).roles;
              return null;
            },
          ),
        ),
      );
      var got = await send(
        app,
        'POST',
        '/login',
        cookie: AuthToken(userId: 'alice').serialize(auth.hmac),
        body: login('bob'),
      );
      expect(got.status, 200);
      expect(roles, {'bob'});
    });

    test('may be subclassed', () async {
      var app = Angel();
      var auth = UntypedAuth();
      await app.configure(auth.configureServer);
      expect(app.container.make<AngelAuth>(), same(auth));
    });
  });

  test('a payload may hold maps of any key type', () {
    var hmac = Hmac(sha256, 'key'.codeUnits);
    var jwt = AuthToken(
      userId: 'a',
      payload: {
        'prefs': <dynamic, dynamic>{
          'theme': 'dark',
          1: <Object, Object>{'a': 'b'},
        },
      },
    ).serialize(hmac);
    expect(AuthToken.validate(jwt, hmac).payload, {
      'prefs': {
        'theme': 'dark',
        '1': {'a': 'b'},
      },
    });
  });

  test('restrictToOwner passes the request to hooks it wraps', () async {
    var inner = HookedService(MapService());
    var outer = app.use('/posts', HookedService(inner)) as HookedService;
    var post = await inner.create({'title': 'x', 'authorId': 'bob'});
    inner.beforeAll(restrictToRoles(['editor'], allowInternal: false));
    outer.beforeAll(restrictToOwner(field: 'authorId', idOf: (User u) => u.id));
    for (var method in ['GET', 'PATCH']) {
      var got = await send(
        app,
        method,
        '/posts/${post['id']}',
        headers: {'authorization': 'Bearer ${jwtOf('bob')}'},
        body: method == 'PATCH' ? {'title': 'y'} : null,
      );
      expect(got.status, 200, reason: method);
    }
  });

  test('forceBasic accepts the credentials it asks for', () async {
    auth.strategies['basic'] = LocalAuthStrategy(
      (username, password) => password == 'right' ? users[username] : null,
      forceBasic: true,
    );
    app.get('/basic', auth.authenticate('basic'));
    var got = await send(
      app,
      'GET',
      '/basic',
      headers: {
        'authorization': 'Basic ${base64.encode(utf8.encode('bob:right'))}',
      },
    );
    expect(got.status, 200);
  });

  test('equal ExternalAuthOptions have equal hash codes', () {
    ExternalAuthOptions options(List<String> scopes) => ExternalAuthOptions(
      clientId: 'a',
      clientSecret: 'b',
      redirectUri: 'https://example.com',
      scopes: scopes,
    );
    expect(options(['x', 'y']), options(['y', 'x']));
    expect(options(['x', 'y']).hashCode, options(['y', 'x']).hashCode);
  });
}
