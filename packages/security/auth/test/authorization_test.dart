import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_mock_request/angel3_mock_request.dart';
import 'package:test/test.dart';

class User implements HasAuthorities {
  final String id;
  @override
  final Set<String> roles;
  @override
  final Set<String> permissions;

  const User(this.id, {this.roles = const {}, this.permissions = const {}});
}

/// An ID that is neither a number nor a string, as a `UuidValue`.
class Uuid {
  final String text;
  const Uuid(this.text);
  @override
  bool operator ==(Object other) => other is Uuid && other.text == text;
  @override
  int get hashCode => text.hashCode;
  @override
  String toString() => text;
  String toJson() => text;
}

/// A record that is not a map, as of `angel3_orm_service`.
class Post {
  final String id;
  final String authorId;
  const Post(this.id, this.authorId);
  Map<String, String> toJson() => {'id': id, 'authorId': authorId};
}

/// A service of [Post]s that reads the owner query, as an ORM service does.
class PostService extends Service<String, Post> {
  final posts = [const Post('1', 'alice'), const Post('2', 'bob')];

  /// Whether [index] reads the owner query: a service may not.
  final bool readsQuery;

  PostService({this.readsQuery = true});

  @override
  Future<List<Post>> index([Map<String, dynamic>? params]) async {
    var query = params?['query'] as Map?;
    var authorId = readsQuery ? (query?['authorId']) : null;
    return [
      for (var post in posts)
        if (authorId == null || post.authorId == authorId) post,
    ];
  }

  @override
  Future<Post> read(String id, [Map<String, dynamic>? params]) async =>
      posts.firstWhere((post) => post.id == id);

  @override
  Future<Post> update(
    String id,
    Post data, [
    Map<String, dynamic>? params,
  ]) async {
    posts[posts.indexWhere((post) => post.id == id)] = data;
    return data;
  }

  @override
  Future<Post> modify(String id, Post data, [Map<String, dynamic>? params]) =>
      update(id, data, params);
}

/// A service whose `read` answers `null` for an unknown ID, and keeps the
/// params it was read with.
class NullService extends Service<String, Map<String, dynamic>?> {
  final records = <String, Map<String, dynamic>>{
    '1': {'id': '1', 'authorId': 'bob'},
  };
  final reads = <Map<String, dynamic>?>[];

  @override
  Future<Map<String, dynamic>?> read(
    String id, [
    Map<String, dynamic>? params,
  ]) async {
    reads.add(params);
    return records[id];
  }

  @override
  Future<Map<String, dynamic>?> modify(
    String id,
    Map<String, dynamic>? data, [
    Map<String, dynamic>? params,
  ]) async => records[id]!..addAll(data ?? const {});
}

Post setOwner(Post post, Object id) => Post(post.id, '$id');

Type typeOf<T>() => T;

/// A user type that knows no roles, for `authoritiesOf`.
class Plain {
  final String id;
  const Plain(this.id);
}

final users = {
  'alice': const User('alice', roles: {'admin'}),
  'bob': const User('bob', roles: {'editor'}, permissions: {'posts:write'}),
  'carol': const User('carol'),
};

typedef Got = ({int status, Object? body, HttpHeaders headers});

class Site {
  final Angel app = Angel();
  late final AngelHttp http = AngelHttp(app);
  late final AngelAuth<User> auth;

  Site({
    RoleHierarchy? roleHierarchy,
    FutureOr<Authorities> Function(User, AuthToken)? authoritiesOf,
  }) {
    auth = AngelAuth<User>(
      jwtKey: 'key',
      serializer: (user) => user.id,
      deserializer: (id) =>
          users[id] ?? (throw AngelHttpException.notAuthenticated()),
      enforceIp: false,
      roleHierarchy: roleHierarchy,
      authoritiesOf: authoritiesOf,
    );
  }

  Future<void> start() => app.configure(auth.configureServer);

  String jwtOf(String id) => AuthToken(userId: id).serialize(auth.hmac);

  Future<Got> send(
    String method,
    String path, {
    String? as,
    Object? body,
  }) async {
    var rq = MockHttpRequest(method, Uri.parse(path));
    rq.headers.add('accept', 'application/json');
    if (as != null) rq.headers.add('authorization', 'Bearer ${jwtOf(as)}');
    if (body != null) {
      rq.headers.contentType = ContentType.json;
      rq.write(json.encode(body));
    }
    await rq.close();
    await http.handleRequest(rq);
    var text = await rq.response.transform(utf8.decoder).join();
    Object? decoded;
    try {
      decoded = json.decode(text);
    } on FormatException {
      decoded = text;
    }
    return (
      status: rq.response.statusCode,
      body: decoded,
      headers: rq.response.headers,
    );
  }
}

void main() {
  group('RoleHierarchy', () {
    test('expands roles transitively', () {
      var hierarchy = RoleHierarchy({
        'admin': {'editor'},
        'editor': {'viewer'},
      });
      expect(hierarchy.expand(['admin']), {'admin', 'editor', 'viewer'});
      expect(hierarchy.expand(['editor']), {'editor', 'viewer'});
      expect(hierarchy.expand(['other']), {'other'});
    });

    test('refuses a cycle', () {
      expect(
        () => RoleHierarchy({
          'a': {'b'},
          'b': {'a'},
        }),
        throwsArgumentError,
      );
      expect(
        () => RoleHierarchy({
          'a': {'a'},
        }),
        throwsArgumentError,
      );
    });
  });

  test('Authorities.fromClaims reads lists of strings', () {
    var authorities = Authorities.fromClaims({
      'roles': ['admin', 'editor'],
      'permissions': 'not a list',
    });
    expect(authorities.roles, {'admin', 'editor'});
    expect(authorities.permissions, isEmpty);
  });

  test('RoleMapping maps only the groups it names', () {
    const mapping = RoleMapping({
      'cn=admins': {'admin'},
      'Engineering': {'editor', 'viewer'},
    });
    expect(mapping.rolesOf(['Engineering', 'admin', 'Sales']), {
      'editor',
      'viewer',
    });
  });

  group('middleware', () {
    late Site site;

    setUp(() async {
      site = Site(
        roleHierarchy: RoleHierarchy({
          'admin': {'editor'},
        }),
      );
      await site.start();
      var app = site.app;
      app.get(
        '/admin',
        (req, res) => 'admin',
        middleware: [requireRole('admin')],
      );
      app.get(
        '/edit',
        (req, res) => 'edit',
        middleware: [requireRole('editor')],
      );
      app.get(
        '/any',
        (req, res) => 'any',
        middleware: [
          requireAnyRole(['editor', 'viewer']),
        ],
      );
      app.get(
        '/all',
        (req, res) => 'all',
        middleware: [
          requireAllRoles(['admin', 'editor']),
        ],
      );
      app.get(
        '/write',
        (req, res) => 'write',
        middleware: [requirePermission('posts:write')],
      );
      app.get(
        '/write-any',
        (req, res) => 'write-any',
        middleware: [
          requireAnyPermission(['posts:delete', 'posts:write']),
        ],
      );
      app.get(
        '/bob-only',
        (req, res) => 'bob',
        middleware: [
          requireThat(
            'being an editor without other roles',
            (req, authorities) => authorities.roles.length == 1,
          ),
        ],
      );
      app.get('/whoami', (RequestContext req, res) async {
        return (await req.authorities).roles.toList()..sort();
      });
    });

    test('without a JWT is a 401 that asks for one', () async {
      var got = await site.send('GET', '/admin');
      expect(got.status, 401);
      expect(got.headers.value('www-authenticate'), 'Bearer');
    });

    test('a user without the role is a 403, without naming it', () async {
      var got = await site.send('GET', '/admin', as: 'bob');
      expect(got.status, 403);
      expect('${got.body}', isNot(contains('admin')));
    });

    test('a user with the role passes', () async {
      expect((await site.send('GET', '/admin', as: 'alice')).body, 'admin');
    });

    test('OPTIONS is checked, as other methods are', () async {
      site.app.addRoute(
        'OPTIONS',
        '/preflight',
        (req, res) => 'preflight',
        middleware: [requireRole('admin')],
      );
      expect((await site.send('OPTIONS', '/preflight')).status, 401);
      var got = await site.send('OPTIONS', '/preflight', as: 'alice');
      expect(got.status, 200);
      expect(got.body, 'preflight');
    });

    test('the role hierarchy gives an admin the role editor', () async {
      expect((await site.send('GET', '/edit', as: 'alice')).body, 'edit');
      expect((await site.send('GET', '/edit', as: 'bob')).body, 'edit');
      expect((await site.send('GET', '/edit', as: 'carol')).status, 403);
      expect((await site.send('GET', '/whoami', as: 'alice')).body, [
        'admin',
        'editor',
      ]);
    });

    test('requireAnyRole and requireAllRoles', () async {
      expect((await site.send('GET', '/any', as: 'bob')).body, 'any');
      expect((await site.send('GET', '/any', as: 'carol')).status, 403);
      expect((await site.send('GET', '/all', as: 'alice')).body, 'all');
      expect((await site.send('GET', '/all', as: 'bob')).status, 403);
    });

    test('requirePermission and requireAnyPermission', () async {
      expect((await site.send('GET', '/write', as: 'bob')).body, 'write');
      expect((await site.send('GET', '/write', as: 'alice')).status, 403);
      expect(
        (await site.send('GET', '/write-any', as: 'bob')).body,
        'write-any',
      );
      expect((await site.send('GET', '/write-any', as: 'carol')).status, 403);
    });

    test('requireThat', () async {
      expect((await site.send('GET', '/bob-only', as: 'bob')).body, 'bob');
      expect((await site.send('GET', '/bob-only', as: 'alice')).status, 403);
      expect((await site.send('GET', '/bob-only')).status, 401);
    });

    test('an expired JWT is a 401', () async {
      var expired = AuthToken(
        userId: 'alice',
        lifeSpan: 1000,
        issuedAt: DateTime.now().subtract(const Duration(days: 1)),
      ).serialize(site.auth.hmac);
      var rq = MockHttpRequest('GET', Uri.parse('/admin'))
        ..headers.add('authorization', 'Bearer $expired');
      await rq.close();
      await site.http.handleRequest(rq);
      await rq.response.drain<void>();
      expect(rq.response.statusCode, 401);
    });

    test('of an empty list throw', () {
      expect(() => requireAnyRole([]), throwsArgumentError);
      expect(() => requireAllRoles([]), throwsArgumentError);
      expect(() => requireAnyPermission([]), throwsArgumentError);
      expect(() => restrictToRoles([]), throwsArgumentError);
    });

    test('are tagged with their roles, for documents', () {
      SecurityRequirement of(RequestHandler h) =>
          SecurityRequirement.of(h).single;
      expect(of(requireRole('admin')).roles, [
        ['admin'],
      ]);
      expect(of(requireAnyRole(['a', 'b'])).roles, [
        ['a'],
        ['b'],
      ]);
      expect(of(requireAllRoles(['a', 'b'])).roles, [
        ['a', 'b'],
      ]);
      var that = of(requireThat('at night', (req, a) => true));
      expect(that.description, 'at night');
      expect(that.status, 401);
      expect(that.forbiddenStatus, 403);
    });
  });

  group('annotations', () {
    test('give the middleware of their arguments', () async {
      var site = Site();
      await site.start();
      site.app.get(
        '/admin',
        (req, res) => 'admin',
        middleware: [const RequireRole('admin').handler],
      );
      site.app.get(
        '/write',
        (req, res) => 'write',
        middleware: [const RequirePermission('posts:write').handler],
      );
      expect((await site.send('GET', '/admin', as: 'alice')).body, 'admin');
      expect((await site.send('GET', '/admin', as: 'bob')).status, 403);
      expect((await site.send('GET', '/write', as: 'bob')).body, 'write');

      expect(
        SecurityRequirement.of(const RequireAnyRole(['a', 'b']).handler)
            .single
            .roles,
        [
          ['a'],
          ['b'],
        ],
      );
      expect(const RequireAllRoles(['a']).handler, isA<RequestHandler>());
      expect(const RequireAnyPermission(['p']).handler, isA<RequestHandler>());
    });
  });

  group('resolution', () {
    test('Authorities registered in the app container are not used', () async {
      var site = Site();
      await site.start();
      site.app.container.registerSingleton(const Authorities(roles: {'judge'}));
      site.app.get(
        '/court',
        (req, res) => 'ok',
        middleware: [requireRole('judge')],
      );
      // No JWT: no user, whatever the app's container holds.
      expect((await site.send('GET', '/court')).status, 401);
      expect((await site.send('GET', '/court', as: 'carol')).status, 403);
    });

    test('authoritiesOf is used over HasAuthorities', () async {
      var site = Site(
        authoritiesOf: (user, token) => Authorities(roles: {'from-${user.id}'}),
      );
      await site.start();
      site.app.get(
        '/x',
        (req, res) => 'x',
        middleware: [requireRole('from-carol')],
      );
      expect((await site.send('GET', '/x', as: 'carol')).body, 'x');
      expect((await site.send('GET', '/x', as: 'alice')).status, 403);
    });

    test('a user that is not HasAuthorities, without authoritiesOf, is a '
        '500, never a pass', () async {
      var app = Angel();
      var auth = AngelAuth<Plain>(
        jwtKey: 'key',
        serializer: (user) => user.id,
        deserializer: Plain.new,
        enforceIp: false,
      );
      await app.configure(auth.configureServer);
      app.get('/x', (req, res) => 'x', middleware: [requireRole('admin')]);
      var rq = MockHttpRequest('GET', Uri.parse('/x'))
        ..headers.add(
          'authorization',
          'Bearer ${AuthToken(userId: 'p').serialize(auth.hmac)}',
        );
      await rq.close();
      await AngelHttp(app).handleRequest(rq);
      await rq.response.drain<void>();
      expect(rq.response.statusCode, 500);
    });
  });

  test('Authorities of a request that lives on, as a WebSocket\'s, are of '
      'its user once it signs in', () async {
    var site = Site();
    await site.start();
    var rq = MockHttpRequest('GET', Uri.parse('/'));
    await rq.close();
    var req = await site.http.createRequestContext(rq, rq.response);
    var res = await site.http.createResponseContext(rq, rq.response, req);
    var container = req.container!
      ..registerSingleton<RequestContext>(req)
      ..registerSingleton<ResponseContext>(res);
    Future<Set<String>> roles() async => (await req.authorities).roles;

    // Before it signs in: a 401, not kept.
    await expectLater(
      roles(),
      throwsA(
        isA<AngelHttpException>().having((e) => e.statusCode, 'status', 401),
      ),
    );
    // It signs in, as angel3_websocket's handleAuth registers the user.
    container
      ..registerSingleton<AuthToken>(AuthToken(userId: 'bob'))
      ..registerSingleton<User>(users['bob']!);
    expect(await roles(), {'editor'});
  });

  test('userType is the User type argument', () {
    expect(
      AngelAuth<Map<String, String>?>(
        jwtKey: 'key',
        serializer: (u) => '',
        deserializer: (id) => null,
      ).userType,
      typeOf<Map<String, String>?>(),
    );
    expect(Site().auth.userType, User);
  });

  test('requireAuthentication of throwError: false throws an error that is '
      'not a 401', () async {
    var app = Angel();
    var http = AngelHttp(app);
    var auth = AngelAuth<User>(
      jwtKey: 'key',
      serializer: (user) => user.id,
      // A database that is down.
      deserializer: (id) => throw AngelHttpException(statusCode: 503),
      enforceIp: false,
    );
    await app.configure(auth.configureServer);
    // Called as a function, of `throwError: false`.
    Function check = requireAuthentication<User>();
    app.get('/optional', (req, res) async {
      return {'ok': await check(req, res, throwError: false)};
    });
    var rq = MockHttpRequest('GET', Uri.parse('/optional'));
    rq.headers.add(
      'authorization',
      'Bearer ${AuthToken(userId: 'bob').serialize(auth.hmac)}',
    );
    await rq.close();
    await http.handleRequest(rq);
    await rq.response.drain<void>();
    expect(rq.response.statusCode, 503);
  });

  group('one AngelAuth per app', () {
    test('a second one throws, of any User type', () async {
      var site = Site();
      await site.start();
      var other = AngelAuth<Plain>(
        serializer: (user) => user.id,
        deserializer: Plain.new,
      );
      expect(
        () => site.app.configure(other.configureServer),
        throwsA(isA<StateError>()),
      );
      var same = AngelAuth<User>(
        serializer: (user) => user.id,
        deserializer: (id) => users[id]!,
      );
      expect(
        () => site.app.configure(same.configureServer),
        throwsA(isA<StateError>()),
      );
    });

    test('the same one configured twice returns quietly', () async {
      var site = Site();
      await site.start();
      await site.app.configure(site.auth.configureServer);
    });
  });

  group('hooks', () {
    late Site site;
    late HookedService posts;
    MapService inner() => posts.inner as MapService;

    setUp(() async {
      site = Site();
      await site.start();
      posts = site.app.use('/posts', MapService()) as HookedService;
      posts
        ..beforeAll(restrictToRoles(['admin', 'editor']))
        ..beforeAll(
          restrictToOwner(
            field: 'authorId',
            idOf: (User u) => u.id,
            bypassRoles: ['admin'],
          ),
        )
        ..beforeCreated.listen(
          associateCurrentUser(field: 'authorId', idOf: (User u) => u.id),
        );
      // Calls without a request, as from server code, pass the hooks.
      await posts.create({'title': 'Alice\'s', 'authorId': 'alice'});
      await posts.create({'title': 'Bob\'s', 'authorId': 'bob'});
    });

    String idOf(String title) => inner().items
        .firstWhere((item) => item['title'] == title)['id']
        .toString();

    test('restrictToRoles', () async {
      expect((await site.send('GET', '/posts')).status, 401);
      expect((await site.send('GET', '/posts', as: 'carol')).status, 403);
      expect((await site.send('GET', '/posts', as: 'bob')).status, 200);
    });

    test('restrictToOwner lists only the user\'s records', () async {
      var got = await site.send('GET', '/posts', as: 'bob');
      expect((got.body as List).map((p) => (p as Map)['title']), ['Bob\'s']);
      var forged = await site.send('GET', '/posts?authorId=alice', as: 'bob');
      expect((forged.body as List).map((p) => (p as Map)['title']), ['Bob\'s']);
    });

    test('another\'s record is a 404', () async {
      var alices = idOf('Alice\'s');
      expect((await site.send('GET', '/posts/$alices', as: 'bob')).status, 404);
      expect(
        (await site.send('DELETE', '/posts/$alices', as: 'bob')).status,
        404,
      );
      expect(
        (await site.send(
          'PATCH',
          '/posts/$alices',
          as: 'bob',
          body: {'title': 'Mine'},
        )).status,
        404,
      );
      expect(inner().items.map((p) => p['title']), contains('Alice\'s'));
      var bobs = idOf('Bob\'s');
      expect((await site.send('GET', '/posts/$bobs', as: 'bob')).status, 200);
    });

    test('restrictToOwner drops others\' records of a service that ignores '
        'the query', () async {
      var open =
          site.app.use('/open', MapService(allowQuery: false)) as HookedService;
      open.beforeAll(
        restrictToOwner(field: 'authorId', idOf: (User u) => u.id),
      );
      await open.create({'title': 'Alice\'s', 'authorId': 'alice'});
      await open.create({'title': 'Bob\'s', 'authorId': 'bob'});
      var got = await site.send('GET', '/open', as: 'bob');
      expect(got.status, 200);
      expect((got.body as List).map((p) => (p as Map)['title']), ['Bob\'s']);
    });

    test('restrictToOwner drops others\' records that an after hook lists, of '
        'a call canceled without a result', () async {
      var cached = site.app.use('/cached', MapService()) as HookedService;
      cached
        ..beforeAll(restrictToOwner(field: 'authorId', idOf: (User u) => u.id))
        ..beforeIndexed.listen((e) => e.cancel())
        ..afterIndexed.listen(
          (e) => e.result = [
            {'title': 'Alice\'s', 'authorId': 'alice'},
            {'title': 'Bob\'s', 'authorId': 'bob'},
          ],
        );
      var got = await site.send('GET', '/cached', as: 'bob');
      expect(got.status, 200);
      expect((got.body as List).map((p) => (p as Map)['title']), ['Bob\'s']);
    });

    test('a user without an ID is a 403, and owns no record', () async {
      var anon = site.app.use('/anon', MapService()) as HookedService;
      anon
        ..beforeAll(restrictToOwner(field: 'authorId', idOf: (User u) => null))
        ..beforeCreated.listen(
          associateCurrentUser(field: 'authorId', idOf: (User u) => null),
        );
      // A record without an owner, as of server code.
      var orphan = await anon.create({'title': 'Orphan'}) as Map;
      var path = '/anon/${orphan['id']}';
      expect((await site.send('GET', path, as: 'bob')).status, 403);
      expect((await site.send('DELETE', path, as: 'bob')).status, 403);
      expect((await site.send('GET', '/anon', as: 'bob')).status, 403);
      expect(
        (await site.send('POST', '/anon', as: 'bob', body: {})).status,
        403,
      );
      expect(await anon.index(), hasLength(1));
    });

    test('owners of numbers and strings of the same text match', () async {
      var sevens = site.app.use('/sevens', MapService()) as HookedService;
      sevens.beforeAll(
        restrictToOwner(field: 'authorId', idOf: (User u) => '7'),
      );
      // Owners of numbers, as of a database, and of other text.
      var seven = await sevens.create({'authorId': 7}) as Map;
      var eight = await sevens.create({'authorId': 8}) as Map;
      var got = await site.send('GET', '/sevens', as: 'bob');
      expect((got.body as List).map((p) => (p as Map)['id']), [seven['id']]);
      expect(
        (await site.send('GET', '/sevens/${seven['id']}', as: 'bob')).status,
        200,
      );
      expect(
        (await site.send('GET', '/sevens/${eight['id']}', as: 'bob')).status,
        404,
      );
    });

    test('stacked owner hooks and later checks all run on index', () async {
      var shared = site.app.use('/shared', MapService()) as HookedService;
      shared
        ..beforeAll(restrictToOwner(field: 'team', idOf: (User u) => 'red'))
        ..beforeAll(restrictToOwner(field: 'authorId', idOf: (User u) => u.id))
        ..beforeAll(restrictToRoles(['editor']));
      await shared.create({
        'title': 'Bob red',
        'team': 'red',
        'authorId': 'bob',
      });
      await shared.create({
        'title': 'Alice red',
        'team': 'red',
        'authorId': 'alice',
      });
      await shared.create({
        'title': 'Bob blue',
        'team': 'blue',
        'authorId': 'bob',
      });
      var got = await site.send('GET', '/shared', as: 'bob');
      expect((got.body as List).map((p) => (p as Map)['title']), ['Bob red']);
      // A role check after the owner hooks is not skipped.
      expect((await site.send('GET', '/shared', as: 'carol')).status, 403);
    });

    test('records that are not maps need ownerOf, on index too', () async {
      var typed = site.app.use('/typed', PostService()) as HookedService;
      typed.beforeAll(
        restrictToOwner(field: 'authorId', idOf: (User u) => u.id),
      );
      // A StateError, a 500, not the records of the query unchecked.
      expect((await site.send('GET', '/typed', as: 'bob')).status, 500);
    });

    test(
      'index canceled without a result by an earlier hook is empty',
      () async {
        var quiet = site.app.use('/quiet', MapService()) as HookedService;
        quiet
          ..beforeAll(
            restrictToOwner(field: 'authorId', idOf: (User u) => u.id),
          )
          ..beforeIndexed.listen((e) => e.cancel());
        await quiet.create({'authorId': 'bob'});
        var got = await site.send('GET', '/quiet', as: 'bob');
        expect(got.status, 200);
        expect(got.body, isEmpty);
      },
    );

    test('as an after hook, it lets create pass', () async {
      var late = site.app.use('/late', MapService()) as HookedService;
      late.afterAll(restrictToOwner(field: 'authorId', idOf: (User u) => u.id));
      var got = await site.send(
        'POST',
        '/late',
        as: 'bob',
        body: {'authorId': 'bob'},
      );
      expect(got.status, 201);
      expect((late.inner as MapService).items, hasLength(1));
    });

    test('as an after hook, it filters index and checks read', () async {
      var late = site.app.use('/late', MapService()) as HookedService;
      late.afterAll(restrictToOwner(field: 'authorId', idOf: (User u) => u.id));
      var bobs =
          await late.create({'title': 'Bob\'s', 'authorId': 'bob'}) as Map;
      var alices =
          await late.create({'title': 'Alice\'s', 'authorId': 'alice'}) as Map;
      var got = await site.send('GET', '/late', as: 'bob');
      expect((got.body as List).map((p) => (p as Map)['title']), ['Bob\'s']);
      expect(
        (await site.send('GET', '/late/${bobs['id']}', as: 'bob')).status,
        200,
      );
      expect(
        (await site.send('GET', '/late/${alices['id']}', as: 'bob')).status,
        404,
      );
      // Too late for a change, made already: a StateError.
      expect(
        (await site.send('DELETE', '/late/${bobs['id']}', as: 'bob')).status,
        500,
      );
    });

    test('a 401 of a hook asks for a JWT', () async {
      var got = await site.send('GET', '/posts');
      expect(got.status, 401);
      expect(got.headers.value('www-authenticate'), 'Bearer');
    });

    test('ownerOf filters records that are not maps', () async {
      var ignoring = PostService(readsQuery: false);
      var typed = HookedService<String, Post, PostService>(ignoring);
      typed.beforeAll(
        restrictToOwner(
          field: 'authorId',
          idOf: (User u) => u.id,
          ownerOf: (Post p) => p.authorId,
        ),
      );
      // The service ignores the query: the result is filtered.
      var rq = MockHttpRequest('GET', Uri.parse('/'));
      await rq.close();
      var req = await site.http.createRequestContext(rq, rq.response);
      var res = await site.http.createResponseContext(rq, rq.response, req);
      req.container!.registerSingleton<User>(users['bob']!);
      req.container!.registerSingleton(const Authorities());
      var posts = await typed.index({
        '__requestctx': req,
        '__responsectx': res,
      });
      expect(posts.map((p) => p.id), ['2']);
    });

    test('IDs of objects match their text, and equal objects', () async {
      var uuids = site.app.use('/uuids', MapService()) as HookedService;
      uuids.beforeAll(
        restrictToOwner(field: 'authorId', idOf: (User u) => Uuid(u.id)),
      );
      var text =
          await uuids.create({'title': 'Text', 'authorId': 'bob'}) as Map;
      var object = await uuids.create({
        'title': 'Object',
        'authorId': const Uuid('bob'),
      }) as Map;
      var other = await uuids.create({
        'title': 'Other',
        'authorId': const Uuid('alice'),
      }) as Map;
      Future<int> status(Map record) async =>
          (await site.send('GET', '/uuids/${record['id']}', as: 'bob')).status;
      expect(await status(text), 200);
      expect(await status(object), 200);
      expect(await status(other), 404);
    });

    group('typed data on modify and update', () {
      late PostService store;
      late HookedService<String, Post, PostService> typed;

      Future<Map<String, dynamic>> paramsOf(String user) async {
        var rq = MockHttpRequest('GET', Uri.parse('/'));
        await rq.close();
        var req = await site.http.createRequestContext(rq, rq.response);
        var res = await site.http.createResponseContext(rq, rq.response, req);
        req.container!.registerSingleton<User>(users[user]!);
        return {'__requestctx': req, '__responsectx': res};
      }

      setUp(() {
        store = PostService();
        typed = HookedService(store);
      });

      test('without assign throws, keeping the record', () async {
        typed.beforeAll(
          restrictToOwner(
            field: 'authorId',
            idOf: (User u) => u.id,
            ownerOf: (Post p) => p.authorId,
          ),
        );
        // Bob would give his post to Alice.
        await expectLater(
          typed.update('2', const Post('2', 'alice'), await paramsOf('bob')),
          throwsStateError,
        );
        await expectLater(
          typed.modify('2', const Post('2', 'alice'), await paramsOf('bob')),
          throwsStateError,
        );
        expect(store.posts[1].authorId, 'bob');
      });

      test('with assign keeps the owner', () async {
        typed.beforeAll(
          restrictToOwner(
            field: 'authorId',
            idOf: (User u) => u.id,
            ownerOf: (Post p) => p.authorId,
            assign: (Post p, id) => Post(p.id, '$id'),
          ),
        );
        var saved = await typed.update(
          '2',
          const Post('2', 'alice'),
          await paramsOf('bob'),
        );
        expect(saved.authorId, 'bob');
        expect(store.posts[1].authorId, 'bob');
      });
    });

    test('a record the service answers null of is a 404', () async {
      var nulls = site.app.use('/nulls', NullService()) as HookedService;
      nulls.beforeAll(
        restrictToOwner(field: 'authorId', idOf: (User u) => u.id),
      );
      expect((await site.send('GET', '/nulls/1', as: 'bob')).status, 200);
      expect((await site.send('GET', '/nulls/2', as: 'bob')).status, 404);
      expect((await site.send('GET', '/nulls/1', as: 'alice')).status, 404);
    });

    test('the record is read with the call\'s params', () async {
      var store = NullService();
      var nulls = site.app.use('/scoped', store) as HookedService;
      nulls.beforeAll(
        restrictToOwner(field: 'authorId', idOf: (User u) => u.id),
      );
      await site.send(
        'PATCH',
        '/scoped/1?tenant=red',
        as: 'bob',
        body: {'title': 'x'},
      );
      expect(store.reads.single?['query'], {'tenant': 'red'});
    });

    test('one assign serves both hooks', () {
      // Of the same type: a compile error otherwise.
      restrictToOwner(
        field: 'authorId',
        idOf: (User u) => u.id,
        ownerOf: (Post p) => p.authorId,
        assign: setOwner,
      );
      associateCurrentUser(
        field: 'authorId',
        idOf: (User u) => u.id,
        assign: setOwner,
      );
    });

    test('a nullable user type throws', () {
      expect(
        () => restrictToOwner(field: 'authorId', idOf: (User? u) => u?.id),
        throwsArgumentError,
      );
      expect(
        () => associateCurrentUser(field: 'authorId', idOf: (User? u) => u?.id),
        throwsArgumentError,
      );
    });

    test('an untyped idOf throws', () {
      expect(
        () => restrictToOwner(field: 'authorId', idOf: (u) => u),
        throwsArgumentError,
      );
      expect(
        () => associateCurrentUser(field: 'authorId', idOf: (u) => u),
        throwsArgumentError,
      );
    });

    test('a bypass role is not limited', () async {
      var got = await site.send('GET', '/posts', as: 'alice');
      expect(got.body as List, hasLength(2));
    });

    test('modify keeps the owner', () async {
      var bobs = idOf('Bob\'s');
      var got = await site.send(
        'PATCH',
        '/posts/$bobs',
        as: 'bob',
        body: {'authorId': 'alice'},
      );
      expect(got.status, 200);
      expect((got.body as Map)['authorId'], 'bob');
    });

    test('associateCurrentUser overwrites the owner the client sent', () async {
      var got = await site.send(
        'POST',
        '/posts',
        as: 'bob',
        body: {'title': 'New', 'authorId': 'alice'},
      );
      expect(got.status, 201);
      expect((got.body as Map)['authorId'], 'bob');
    });

    test('allowInternal: false refuses calls without a request', () async {
      var strict = site.app.use('/strict', MapService()) as HookedService;
      strict.beforeAll(restrictToRoles(['admin'], allowInternal: false));
      expect(
        () => strict.index(),
        throwsA(
          isA<AngelHttpException>().having((e) => e.statusCode, 'status', 403),
        ),
      );
    });
  });
}
