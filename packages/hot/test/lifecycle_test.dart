import 'dart:async';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_hot/angel3_hot.dart';
import 'package:glob/glob.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A resource of an app, closed by its shutdown hook.
class Db {
  bool open = true;
}

/// A generator of apps, each with a [Db], whose `/slow` route answers after
/// [delay], and that waits for [gate] before making one, if set.
class Apps {
  final List<Angel> made = [];
  final List<Db> dbs = [];
  final List<List<String>> logs = [];
  Duration delay = const Duration(milliseconds: 300);
  Completer<void>? gate;

  /// How long each app's shutdown hook takes.
  Duration hookDelay = Duration.zero;

  /// The logger of every app, if set, in place of one of its own.
  Logger? shared;

  /// Completed once a server starts answering `/slow`: a request in flight.
  final slowStarted = Completer<void>();

  Future<Angel> generate() async {
    await gate?.future;
    var n = made.length + 1;
    var db = Db();
    var log = <String>[];
    var app = Angel()
      ..logger =
          shared ??
          (Logger.detached('app$n')
            ..onRecord.listen((r) => log.add(r.message)));
    app.shutdownHooks.add((_) async {
      await Future.delayed(hookDelay);
      db.open = false;
    });
    app.get('/', (req, res) => 'v$n');
    app.get('/slow', (req, res) async {
      if (!slowStarted.isCompleted) slowStarted.complete();
      await Future.delayed(delay);
      return db.open ? 'v$n open' : 'v$n CLOSED';
    });
    made.add(app);
    dbs.add(db);
    logs.add(log);
    return app;
  }
}

void main() {
  late Apps apps;

  Future<(HotReloader, HttpServer)> start({
    Duration grace = const Duration(seconds: 10),
    List paths = const [],
  }) async {
    var hot = HotReloader(
      apps.generate,
      paths,
      hotReload: false,
      enableHotkeys: false,
      shutdownGracePeriod: grace,
      debounce: const Duration(milliseconds: 100),
    );
    return (hot, await hot.startServer('127.0.0.1', 0));
  }

  setUp(() => apps = Apps());

  Uri url(HttpServer server, String path) =>
      Uri.parse('http://127.0.0.1:${server.port}$path');

  test('a request in flight is answered before its server closes', () async {
    var (hot, server) = await start();
    addTearDown(hot.close);
    var response = http.get(url(server, '/slow'));
    // Not a fixed delay: the first request may take longer to arrive.
    await apps.slowStarted.future;
    await hot.reload();
    expect((await response).body, '"v1 open"');
    // And then it closes.
    await Future.delayed(const Duration(milliseconds: 50));
    expect(apps.dbs.first.open, isFalse);
  });

  test('a server is closed after its grace period anyway', () async {
    apps.delay = const Duration(seconds: 1);
    var (hot, server) = await start(grace: const Duration(milliseconds: 100));
    addTearDown(hot.close);
    var response = http.get(url(server, '/slow'));
    await apps.slowStarted.future;
    // It returns once the new server serves, not once the old one closes.
    await hot.reload();
    expect((await response).body, '"v1 CLOSED"');
    expect(apps.dbs.first.open, isFalse);
  });

  test('close answers the requests that wait for a reload with 503', () async {
    var (hot, server) = await start();
    apps.gate = Completer<void>();
    unawaited(hot.reload());
    var response = http.get(url(server, '/'));
    await Future.delayed(const Duration(milliseconds: 100));
    var closing = hot.close();
    expect((await response).statusCode, 503);
    apps.gate!.complete();
    await closing;
  });

  test('a reload asked for during one returns once it has run', () async {
    var (hot, server) = await start();
    addTearDown(hot.close);
    apps.gate = Completer<void>();
    var first = hot.reload();
    var second = hot.reload();
    apps.gate!.complete();
    await second;
    // Of the reload asked for second, which ran after the first.
    expect((await http.get(url(server, '/'))).body, '"v3"');
    await first;
  });

  test('a reload logs to the logger of the server it replaces', () async {
    var (hot, _) = await start();
    addTearDown(hot.close);
    await hot.reload(reason: 'test.dart');
    expect(apps.logs.first, contains(contains('test.dart changed')));
  });

  test('a Glob watches the directory it names', () async {
    var cwd = Directory.current;
    var tmp = Directory.systemTemp.createTempSync('angel3_hot_glob');
    Directory('${tmp.path}/views').createSync();
    Directory('${tmp.path}/other').createSync();
    Directory.current = tmp;
    addTearDown(() {
      Directory.current = cwd;
      tmp.deleteSync(recursive: true);
    });

    var (hot, _) = await start(paths: [Glob('views/**.html')]);
    addTearDown(hot.close);
    File('${tmp.path}/other/a.html').writeAsStringSync('no');
    await Future.delayed(const Duration(milliseconds: 500));
    expect(apps.made, hasLength(1));

    // A file created after the start.
    File('${tmp.path}/views/b.html').writeAsStringSync('yes');
    for (var i = 0; i < 50 && apps.made.length < 2; i++) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    expect(apps.made, hasLength(2));
  });

  test('paths of another type are refused when it is made', () {
    expect(
      () => HotReloader(apps.generate, [42], enableHotkeys: false),
      throwsArgumentError,
    );
  });

  test('an absolute Glob watches the directory it names', () async {
    var tmp = Directory.systemTemp.createTempSync('angel3_hot_abs');
    addTearDown(() => tmp.deleteSync(recursive: true));
    var views = Directory('${tmp.absolute.path}/views')..createSync();
    // Of forward slashes, as a Glob reads a backslash as an escape.
    var pattern = '${views.path.replaceAll(r'\', '/')}/**.html';

    var (hot, _) = await start(paths: [Glob(pattern)]);
    addTearDown(hot.close);
    File('${views.path}/a.html').writeAsStringSync('yes');
    for (var i = 0; i < 50 && apps.made.length < 2; i++) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    expect(apps.made, hasLength(2));
  });

  test('a Uri of neither a file nor a package is refused when it is made', () {
    expect(
      () => HotReloader(apps.generate, [
        Uri.parse('https://example.com/a.dart'),
      ], enableHotkeys: false),
      throwsArgumentError,
    );
  });

  test('a package that cannot be found is warned of, not a failure', () async {
    var (hot, server) = await start(
      paths: [Uri.parse('package:no_such_package_xyz/a.dart')],
    );
    addTearDown(hot.close);
    expect((await http.get(url(server, '/'))).body, '"v1"');
    expect(apps.logs.first, contains(contains('could not be found')));
  });

  test('a long request does not hold the next reload back, which closes '
      'its server', () async {
    apps.delay = const Duration(seconds: 2);
    var (hot, server) = await start();
    addTearDown(hot.close);
    var response = http.get(url(server, '/slow'));
    await apps.slowStarted.future;
    var clock = Stopwatch()..start();
    await hot.reload();
    // v1 still answers it.
    expect(apps.dbs.first.open, isTrue);
    await hot.reload();
    expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
    // The second reload ended its grace period.
    expect(apps.dbs.first.open, isFalse);
    expect((await response).body, '"v1 CLOSED"');
  });

  test(
    'no more than two apps are open, of reloads during a long request',
    () async {
      apps.delay = const Duration(seconds: 2);
      var (hot, server) = await start();
      addTearDown(hot.close);
      var response = http.get(url(server, '/slow'));
      await apps.slowStarted.future;
      for (var i = 0; i < 5; i++) {
        await hot.reload();
        expect(
          apps.dbs.where((db) => db.open).length,
          lessThanOrEqualTo(2),
          reason: 'after reload ${i + 1}',
        );
      }
      await response;
    },
  );

  test('an absolute Glob of no directory is warned of', () async {
    // Of the root, which is not watched: its only directory that exists.
    var root = p.rootPrefix(Directory.systemTemp.absolute.path);
    var missing = '${root.replaceAll(r'\', '/')}angel3_hot_none_xyz';
    var (hot, _) = await start(paths: [Glob('$missing/views/**.html')]);
    addTearDown(hot.close);
    expect(apps.logs.first, contains(contains('Unable to watch')));
  });

  test(
    'a reload clears the listeners of the old app\'s detached logger',
    () async {
      var (hot, _) = await start();
      addTearDown(hot.close);
      await hot.reload();
      await Future.delayed(const Duration(milliseconds: 50));
      var old = apps.made.first.logger;
      var before = apps.logs.first.length;
      old.info('after the reload');
      expect(apps.logs.first, hasLength(before));
    },
  );

  test('a reload during startServer runs once it has started', () async {
    apps.gate = Completer<void>();
    var hot = HotReloader(
      apps.generate,
      const [],
      hotReload: false,
      enableHotkeys: false,
    );
    addTearDown(hot.close);
    var starting = hot.startServer('127.0.0.1', 0);
    await Future.delayed(const Duration(milliseconds: 50));
    var reloading = hot.reload();
    expect(apps.made, isEmpty);
    apps.gate!.complete();
    var server = await starting;
    await reloading;
    expect(apps.made, hasLength(2));
    expect((await http.get(url(server, '/'))).body, '"v2"');
  });

  test('a reload before startServer does nothing', () async {
    var hot = HotReloader(
      apps.generate,
      const [],
      hotReload: false,
      enableHotkeys: false,
    );
    addTearDown(hot.close);
    await hot.reload();
    await hot.startServer('127.0.0.1', 0);
    await Future.delayed(const Duration(milliseconds: 50));
    expect(apps.made, hasLength(1));
  });

  test('the current server answers while the old ones close', () async {
    apps.hookDelay = const Duration(seconds: 1);
    var (hot, server) = await start();
    addTearDown(hot.close);
    // v1's shutdown hook runs, which the next reload waits for.
    await hot.reload();
    var reloading = hot.reload();
    // Not v3, which a request waiting for the new server would get.
    expect((await http.get(url(server, '/'))).body, '"v2"');
    await reloading;
    expect((await http.get(url(server, '/'))).body, '"v3"');
  });

  test('a shutdown hook that is never done holds reloads and close back '
      'for at most the grace period', () async {
    apps.hookDelay = const Duration(minutes: 10);
    var (hot, server) = await start(grace: const Duration(milliseconds: 200));
    var clock = Stopwatch()..start();
    await hot.reload();
    // Waits for v1's hooks, for at most the grace period.
    await hot.reload();
    expect((await http.get(url(server, '/'))).body, '"v3"');
    await hot.close();
    expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
    expect(
      apps.logs.expand((log) => log),
      contains(contains('were not done after')),
    );
  });

  group('shutdown hooks', () {
    late List<Angel> made;
    late List<String> ran, log;

    /// Apps whose hooks are [hooks], each logging to [log].
    Future<(HotReloader, HttpServer)> startWith(
      List<AngelConfigurer> hooks, {
      Duration grace = const Duration(seconds: 10),
    }) async {
      made = [];
      ran = [];
      log = [];
      var logger = Logger.detached('angel3_hot_hooks')
        ..onRecord.listen((r) => log.add(r.message));
      var hot = HotReloader(
        () {
          var app = Angel()..logger = logger;
          app.shutdownHooks.addAll(hooks);
          made.add(app);
          return app;
        },
        const [],
        hotReload: false,
        enableHotkeys: false,
        shutdownGracePeriod: grace,
      );
      addTearDown(hot.close);
      return (hot, await hot.startServer('127.0.0.1', 0));
    }

    test('all run, though one is not done within the grace period', () async {
      var (hot, _) = await startWith([
        (_) => Future.delayed(const Duration(milliseconds: 400)),
        (_) => ran.add('second'),
      ], grace: const Duration(milliseconds: 100));
      await hot.reload();
      await Future.delayed(const Duration(milliseconds: 600));
      expect(ran, ['second']);
      expect(log, contains(contains('were not done after')));
    });

    test('one that fails is logged, and the others and the app\'s close '
        'run', () async {
      var (hot, _) = await startWith([
        (_) => throw StateError('hook failed'),
        (_) => ran.add('second'),
      ]);
      await hot.reload();
      await Future.delayed(const Duration(milliseconds: 100));
      expect(ran, ['second']);
      expect(log, contains('A shutdown hook of the old server failed.'));
      // Closed: its close clears its hooks.
      expect(made.first.shutdownHooks, isEmpty);
    });
  });

  test('the hooks of a mounted app run, each with its own app', () async {
    var dbs = <Db>[];
    var configured = <Angel>[];
    var hot = HotReloader(
      () {
        var db = Db()..open = false;
        var child = Angel();
        child.startupHooks.add((app) {
          configured.add(app);
          db.open = true;
        });
        child.shutdownHooks.add((_) => db.open = false);
        child.get('/', (req, res) => db.open ? 'open' : 'CLOSED');
        dbs.add(db);
        return Angel()..mount('/child', child);
      },
      const [],
      hotReload: false,
      enableHotkeys: false,
    );
    addTearDown(hot.close);
    var server = await hot.startServer('127.0.0.1', 0);
    expect((await http.get(url(server, '/child'))).body, '"open"');

    await hot.reload();
    await Future.delayed(const Duration(milliseconds: 100));
    expect(dbs.map((db) => db.open), [false, true]);
    expect((await http.get(url(server, '/child'))).body, '"open"');
    expect(configured, hasLength(2));
    expect(configured.every((app) => app.parent != null), isTrue);
  });

  group('an app whose startup hook fails', () {
    late List<Db> dbs;

    /// Apps that open a [Db] in a startup hook, and close it in a shutdown
    /// hook, after [hookDelay]; that of the app [failing] makes fails after.
    HotReloader reloader(int failing, {Duration hookDelay = Duration.zero}) {
      dbs = [];
      return HotReloader(
        () {
          var n = dbs.length + 1;
          var db = Db();
          var app = Angel();
          app.startupHooks
            ..add((_) => dbs.add(db))
            ..add((_) {
              if (n == failing) throw StateError('startup failed');
            });
          app.shutdownHooks.add((_) async {
            await Future.delayed(hookDelay);
            db.open = false;
          });
          app.get('/', (req, res) => 'v$n');
          return app;
        },
        const [],
        hotReload: false,
        enableHotkeys: false,
      );
    }

    test('in a reload is closed, and the last one goes on', () async {
      var hot = reloader(2);
      addTearDown(hot.close);
      var server = await hot.startServer('127.0.0.1', 0);
      await hot.reload();
      // Closed in the background.
      await Future.delayed(const Duration(milliseconds: 50));
      expect(dbs.map((db) => db.open), [true, false]);
      expect((await http.get(url(server, '/'))).body, '"v1"');
    });

    test('in a reload is closed while the last one serves', () async {
      var hot = reloader(2, hookDelay: const Duration(milliseconds: 800));
      addTearDown(hot.close);
      var server = await hot.startServer('127.0.0.1', 0);
      await hot.reload();
      // Its shutdown hook still runs: the reload did not wait for it.
      expect(dbs.map((db) => db.open), [true, true]);
      expect((await http.get(url(server, '/'))).body, '"v1"');
      // And then it is closed.
      await Future.delayed(const Duration(seconds: 1));
      expect(dbs.map((db) => db.open), [true, false]);
    });

    test('in startServer is closed, and it throws', () async {
      var hot = reloader(1);
      addTearDown(hot.close);
      await expectLater(hot.startServer('127.0.0.1', 0), throwsStateError);
      expect(dbs.single.open, isFalse);
    });
  });

  test('the next reload keeps the listeners of a shared detached logger, '
      'of a server closed meanwhile', () async {
    var records = <String>[];
    apps
      ..delay = const Duration(seconds: 2)
      ..shared = (Logger.detached('angel3_hot_shared_detached')
        ..onRecord.listen((r) => records.add(r.message)));
    var (hot, server) = await start();
    addTearDown(hot.close);
    var response = http.get(url(server, '/slow'));
    await apps.slowStarted.future;
    await hot.reload();
    // Ends v1's grace period, and closes it.
    await hot.reload();
    await response;
    await Future.delayed(const Duration(milliseconds: 50));
    apps.shared!.info('after the reloads');
    expect(records, contains('after the reloads'));
  });

  test('a reload keeps the listeners of a shared logger', () async {
    var records = <String>[];
    var sub = Logger.root.onRecord.listen((r) => records.add(r.message));
    addTearDown(sub.cancel);
    var shared = Logger('angel3_hot_shared');
    var hot = HotReloader(
      () => Angel()..logger = shared,
      const [],
      hotReload: false,
      enableHotkeys: false,
    );
    addTearDown(hot.close);
    await hot.startServer('127.0.0.1', 0);
    await hot.reload();
    // Once the old server is closed.
    await Future.delayed(const Duration(milliseconds: 50));
    shared.info('after the reload');
    expect(records, contains('after the reload'));
  });

  group('close', () {
    test('during startServer closes what it made, and it throws', () async {
      apps.gate = Completer<void>();
      var hot = HotReloader(
        apps.generate,
        const [],
        hotReload: false,
        enableHotkeys: false,
      );
      var starting = hot.startServer('127.0.0.1', 0);
      // While the generator runs.
      await Future.delayed(const Duration(milliseconds: 50));
      var closing = hot.close();
      apps.gate!.complete();
      await expectLater(starting, throwsStateError);
      await closing;
      expect(apps.dbs.single.open, isFalse);
    });

    test('before startServer makes it refuse to start', () async {
      var hot = HotReloader(apps.generate, const [], enableHotkeys: false);
      await hot.close();
      // A future that fails, not an error thrown at once.
      await expectLater(
        hot.startServer('127.0.0.1', 0),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('been closed'),
          ),
        ),
      );
    });

    test('answers the requests in flight first', () async {
      var (hot, server) = await start();
      var response = http.get(url(server, '/slow'));
      await apps.slowStarted.future;
      await hot.close();
      expect((await response).body, '"v1 open"');
      expect(apps.dbs.single.open, isFalse);
    });

    test('makes requests handed to it later a 503', () async {
      var (hot, _) = await start();
      await hot.close();
      var own = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(own.close);
      own.listen(hot.handleRequest);
      var clock = Stopwatch()..start();
      var response = await http.get(Uri.parse('http://127.0.0.1:${own.port}/'));
      expect(response.statusCode, 503);
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
    });
  });
}
