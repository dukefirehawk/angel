import 'dart:async';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_hot/angel3_hot.dart';
import 'package:glob/glob.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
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

  /// Completed once a server starts answering `/slow`: a request in flight.
  final slowStarted = Completer<void>();

  Future<Angel> generate() async {
    await gate?.future;
    var n = made.length + 1;
    var db = Db();
    var log = <String>[];
    var app = Angel()
      ..logger = (Logger.detached('app$n')
        ..onRecord.listen((r) => log.add(r.message)));
    app.shutdownHooks.add((_) => db.open = false);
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

    var (hot, _) = await start(paths: [Glob('${views.path}/**.html')]);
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

  test('a long request does not hold the next reload back', () async {
    apps.delay = const Duration(seconds: 2);
    var (hot, server) = await start();
    addTearDown(hot.close);
    var response = http.get(url(server, '/slow'));
    await apps.slowStarted.future;
    var clock = Stopwatch()..start();
    await hot.reload();
    await hot.reload();
    expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
    expect((await response).body, '"v1 open"');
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
      expect(
        () => hot.startServer('127.0.0.1', 0),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('been closed'),
          ),
        ),
      );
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
