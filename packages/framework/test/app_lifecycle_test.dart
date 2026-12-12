import 'dart:async';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

/// A service that takes a while to close, as one of a database pool does,
/// or fails to.
class _PoolService extends Service {
  final bool fails;
  bool closed = false;
  int closes = 0;

  _PoolService({this.fails = false});

  @override
  Future close() async {
    closes++;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (fails) throw StateError('Could not close the pool.');
    closed = true;
  }
}

/// A service that fails to close with [error], as one of a shared pool
/// that rethrows the error it closed with.
class _FailingWith extends Service {
  final Object error;

  _FailingWith(this.error);

  @override
  Future close() async => throw error;
}

/// A service whose close completes as [closing] does.
class _HangingService extends Service {
  final closing = Completer<void>();

  @override
  Future close() => closing.future;
}

/// A HookedService of its own close, as one that flushes a log first.
class _FlushingService extends HookedService {
  final List<String> flushed;

  _FlushingService(super.inner, this.flushed);

  @override
  Future close() async {
    flushed.add('flushed');
    return super.close();
  }
}

void main() {
  late Angel app;
  late List<LogRecord> logged;

  setUp(() {
    logged = [];
    app = Angel(logger: Logger.detached('test'));
    app.logger.onRecord.listen(logged.add);
  });

  group('closing', () {
    test('leaves a service closing after the time limit, with a warning, and '
        'closes the others', () async {
      var hanging = _HangingService(), pool = _PoolService();
      app
        ..serviceCloseTimeout = const Duration(milliseconds: 200)
        ..use('/hanging', hanging)
        ..use('/pool', pool);
      var driver = AngelHttp(app);
      await driver.startServer();
      await driver.close().timeout(const Duration(seconds: 5));
      expect(pool.closed, isTrue);
      expect(
        logged.where((r) => r.level == Level.WARNING).map((r) => r.message),
        [contains('did not close within')],
      );
    });

    group('warns once of a service that two apps use', () {
      late _HangingService hanging;
      late Angel api;

      setUp(() {
        hanging = _HangingService();
        api = Angel(logger: app.logger);
        // Each wraps it in a HookedService of its own, as use does; this one
        // twice.
        app.use('/pool', _FlushingService(hanging, []));
        api.use('/pool', hanging);
        app.mount('/api', api);
      });

      Iterable<LogRecord> warnings() =>
          logged.where((r) => r.level == Level.WARNING);

      test('as the app that wraps it waits less', () async {
        app.serviceCloseTimeout = const Duration(milliseconds: 20);
        api.serviceCloseTimeout = const Duration(milliseconds: 100);
        await app.close();
        expect(warnings().map((r) => r.message), [
          contains('_FlushingService'),
        ]);
      });

      test('as the app that uses it as it is waits less', () async {
        app.serviceCloseTimeout = const Duration(milliseconds: 100);
        api.serviceCloseTimeout = const Duration(milliseconds: 20);
        await app.close();
        expect(warnings().map((r) => r.message), [
          allOf(contains('_HangingService'), isNot(contains('Flushing'))),
        ]);
      });
    });

    test('warns of each of two services that do not close', () async {
      app
        ..serviceCloseTimeout = const Duration(milliseconds: 20)
        ..use('/a', _HangingService())
        ..use('/b', _HangingService());
      await app.close();
      expect(logged.where((r) => r.level == Level.WARNING), hasLength(2));
    });

    test('logs a service that fails after the time limit', () async {
      var hanging = _HangingService();
      app
        ..serviceCloseTimeout = const Duration(milliseconds: 50)
        ..use('/hanging', hanging);
      await app.close();
      hanging.closing.completeError(StateError('Closed too late.'));
      await Future<void>.delayed(Duration.zero);
      expect(
        logged.map((r) => '${r.message}: ${r.error}'),
        contains(contains('Closed too late.')),
      );
    });

    test('waits for a service as long as it takes, without a time '
        'limit', () async {
      var hanging = _HangingService();
      app
        ..serviceCloseTimeout = null
        ..use('/hanging', hanging);
      var closed = false;
      var closing = app.close().then((_) => closed = true);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(closed, isFalse);
      hanging.closing.complete();
      await closing;
      expect(logged.where((r) => r.level == Level.WARNING), isEmpty);
    });

    test('waits for its services to close', () async {
      var pool = _PoolService();
      // Wrapped in a HookedService, as app.use does.
      app.use('/pool', pool);
      var driver = AngelHttp(app);
      await driver.startServer();
      await driver.close();
      expect(pool.closed, isTrue);
    });

    test('fails as a service that fails to close, once the others are closed, '
        'and logs it', () async {
      var failing = _PoolService(fails: true), other = _PoolService();
      app
        ..use('/failing', failing)
        ..use('/other', other);
      await expectLater(app.close(), throwsStateError);
      expect(other.closed, isTrue);
      expect(app.services, isEmpty);
      expect(
        logged.map((r) => '${r.message}: ${r.error}'),
        contains(contains('Could not close the pool.')),
      );
    });

    test('closes a service used at several paths once', () async {
      var pool = _PoolService();
      app
        ..use('/a', pool)
        ..use('/b', pool);
      await app.close();
      expect(pool.closes, 1);
    });

    test('closes its services once, though closed again', () async {
      var pool = _PoolService();
      app.use('/pool', pool);
      await app.close();
      await app.close();
      expect(pool.closes, 1);
    });

    test('runs the close of a HookedService of its own, and closes the '
        'service it wraps once', () async {
      var pool = _PoolService(), flushed = <String>[];
      app
        ..use('/a', _FlushingService(pool, flushed))
        ..use('/b', pool);
      await app.close();
      expect(flushed, ['flushed']);
      expect(pool.closes, 1);
    });

    test('logs services that fail with the same error, each', () async {
      var error = StateError('Could not close the shared pool.');
      app
        ..use('/a', _FailingWith(error))
        ..use('/b', _FailingWith(error));
      await expectLater(app.close(), throwsStateError);
      expect(
        logged.where((r) => r.message == 'Failed to close a service'),
        hasLength(2),
      );
    });

    test('closes a service another app has closed', () async {
      var pool = _PoolService();
      app.use('/pool', pool);
      await app.close();
      var other = Angel(logger: app.logger)..use('/pool', pool);
      await other.close();
      expect(pool.closes, 2);
    });

    test('logs a service that fails to close once, though shared', () async {
      var failing = _PoolService(fails: true);
      var child = Angel(logger: app.logger)..use('/pool', failing);
      app
        ..use('/a', failing)
        ..use('/b', failing)
        ..mount('/child', child);
      await expectLater(app.close(), throwsStateError);
      expect(failing.closes, 1);
      expect(
        logged.where((r) => r.message == 'Failed to close a service'),
        hasLength(1),
      );
    });

    test('closes apps mounted on each other', () async {
      var pool = _PoolService(), childPool = _PoolService();
      var child = Angel(logger: app.logger)..use('/pool', childPool);
      app
        ..use('/pool', pool)
        ..mount('/child', child);
      child.mount('/parent', app);
      await app.close().timeout(const Duration(seconds: 5));
      expect(pool.closes, 1);
      expect(childPool.closes, 1);
    });

    group('with a time limit on the shutdown hooks', () {
      var limit = const Duration(milliseconds: 20);
      late List<String> timedOut;
      setUp(() => timedOut = []);
      Future<void> stop() => app.stop(
        hooksTimeout: limit,
        onHooksTimeout: () => timedOut.add('timed out'),
      );
      Iterable<String> failures() => logged
          .where((r) => r.message.contains('after the time limit'))
          .map((r) => '${r.error}');

      test('logs a hook that fails after it, once stopped', () async {
        var failed = Completer<void>();
        app.shutdownHooks.add((_) => failed.future);
        await stop();
        expect(timedOut, ['timed out']);
        failed.completeError(ArgumentError('hook failed late'));
        await Future<void>.delayed(Duration.zero);
        expect(failures(), [contains('hook failed late')]);
      });

      test('logs, and does not rethrow, a hook that fails after it, while the '
          'app closes', () async {
        var pool = _PoolService();
        app
          ..use('/pool', pool)
          ..shutdownHooks.add((_) async {
            await Future<void>.delayed(limit * 2);
            throw ArgumentError('hook failed late');
          });
        await stop();
        expect(pool.closed, isTrue);
        expect(failures(), [contains('hook failed late')]);
      });

      test('rethrows a hook that fails within it', () async {
        app.shutdownHooks.add((_) => throw ArgumentError('hook failed'));
        await expectLater(stop(), throwsArgumentError);
        expect(failures(), isEmpty);
      });
    });

    test('fails as a shutdown hook that fails, and logs a failure to close '
        'the app then', () async {
      app
        ..use('/failing', _PoolService(fails: true))
        ..shutdownHooks.add((_) => throw ArgumentError('hook failed'));
      var driver = AngelHttp(app);
      await driver.startServer();
      await expectLater(driver.close(), throwsArgumentError);
      expect(
        logged.map((r) => '${r.message}: ${r.error}'),
        contains(
          allOf(
            contains('after a shutdown hook failed'),
            contains('Could not close the pool.'),
          ),
        ),
      );
    });
  });

  test('warns of a chain added once the routes are optimized', () {
    app.optimizeForProduction(force: true);
    app.chain([(req, res) => true]).get('/late', (req, res) => 'late');
    expect(
      logged.map((r) => r.message),
      contains(
        contains(
          'chain of middleware to the router, after it had been '
          'optimized',
        ),
      ),
    );
  });

  group('a mounted app', () {
    late Angel child, grandchild;
    late _PoolService childPool, grandchildPool;
    late List<String> hooks;

    setUp(() {
      hooks = [];
      child = Angel(logger: app.logger);
      grandchild = Angel(logger: app.logger);
      childPool = _PoolService();
      grandchildPool = _PoolService();
      child.use('/pool', childPool);
      grandchild.use('/pool', grandchildPool);
      for (var (name, a) in [
        ('app', app),
        ('child', child),
        ('grand', grandchild),
      ]) {
        a.startupHooks.add((started) => hooks.add('$name started'));
        a.shutdownHooks.add((stopped) => hooks.add('$name stopped'));
      }
      child.mount('/grandchild', grandchild);
      app.mount('/child', child);
    });

    test('runs its hooks with those of the app it is mounted on, and is '
        'closed with it', () async {
      var driver = AngelHttp(app);
      await driver.startServer();
      expect(
        hooks,
        unorderedEquals(['app started', 'child started', 'grand started']),
      );
      await driver.close();
      expect(
        hooks.skip(3),
        unorderedEquals(['app stopped', 'child stopped', 'grand stopped']),
      );
      expect(childPool.closed, isTrue);
      expect(grandchildPool.closed, isTrue);
    });

    test('runs its hooks and is closed once, though mounted at several '
        'paths and on several apps', () async {
      app.mount('/again', child);
      app.mount('/grandchild', grandchild);
      var driver = AngelHttp(app);
      await driver.startServer();
      await driver.close();
      expect(hooks.where((h) => h.startsWith('child')), [
        'child started',
        'child stopped',
      ]);
      expect(hooks.where((h) => h.startsWith('grand')), [
        'grand started',
        'grand stopped',
      ]);
      expect(childPool.closes, 1);
      expect(grandchildPool.closes, 1);
    });

    test('through chain or group runs its hooks, and is closed', () async {
      var chained = Angel(logger: app.logger),
          grouped = Angel(logger: app.logger);
      var chainedPool = _PoolService(), groupedPool = _PoolService();
      chained
        ..use('/pool', chainedPool)
        ..startupHooks.add((_) => hooks.add('chained started'))
        ..shutdownHooks.add((_) => hooks.add('chained stopped'));
      grouped
        ..use('/pool', groupedPool)
        ..startupHooks.add((_) => hooks.add('grouped started'))
        ..shutdownHooks.add((_) => hooks.add('grouped stopped'));
      app.chain([(req, res) => true]).mount('/chained', chained);
      app.group('/v1', (router) => router.mount('/grouped', grouped));

      var driver = AngelHttp(app);
      await driver.startServer();
      await driver.close();
      expect(
        hooks,
        containsAll([
          'chained started',
          'chained stopped',
          'grouped started',
          'grouped stopped',
        ]),
      );
      expect(chainedPool.closes, 1);
      expect(groupedPool.closes, 1);
    });

    test('is listed in children however mounted, once, without the apps '
        'mounted on it', () {
      var chained = Angel(), grouped = Angel();
      app.chain([(req, res) => true]).mount('/chained', chained);
      app.group('/v1', (router) => router.mount('/grouped', grouped));
      app.mount('/again', child);
      expect(app.children, [same(child), same(chained), same(grouped)]);
      expect(child.children, [same(grandchild)]);
    });

    test('has as its parent the app it is mounted on, however mounted', () {
      var chained = Angel(), chainedTwice = Angel(), grouped = Angel();
      var nested = Angel(), chainedInGroup = Angel();
      app.chain([(req, res) => true]).mount('/chained', chained);
      app
          .chain([(req, res) => true])
          .chain([(req, res) => true])
          .mount('/twice', chainedTwice);
      app.group('/v1', (router) {
        router.mount('/grouped', grouped);
        router.group('/v2', (inner) => inner.mount('/nested', nested));
        router.chain([(req, res) => true]).mount('/chained', chainedInGroup);
      });
      for (var mounted in [
        child,
        chained,
        chainedTwice,
        grouped,
        nested,
        chainedInGroup,
      ]) {
        expect(mounted.parent, same(app));
      }
      expect(grandchild.parent, same(child));
    });

    test('through a router of its own has as its parent the app the router '
        'is mounted on', () async {
      var before = Angel(), after = Angel(), nested = Angel();
      var router = Routable(), inner = Routable();
      router.mount('/before', before);
      inner.mount('/nested', nested);
      router.mount('/inner', inner);
      app.mount('/v1', router);
      expect(before.parent, same(app));
      expect(nested.parent, same(app));

      // Mounted on the router once it is mounted: given by the walk.
      router.mount('/after', after);
      expect(after.parent, isNull);
      await app.runStartupHooks();
      expect(after.parent, same(app));
    });

    test('keeps the parent its mount gave it, though another app finds it', () {
      var router = Routable();
      router.mount('/child', child);
      var other = Angel()..mount('/v1', router);
      app.mount('/again', child);
      expect(child.parent, same(app));
      expect(other.children, [same(child)]);
      expect(child.parent, same(app));
    });

    test('of a parent finds its properties, however mounted', () {
      var chained = Angel(), grouped = Angel();
      app.configuration['db_url'] = 'postgres://db';
      app.chain([(req, res) => true]).mount('/chained', chained);
      app.group('/v1', (router) => router.mount('/grouped', grouped));
      expect(chained.findProperty('db_url'), 'postgres://db');
      expect(grouped.findProperty('db_url'), 'postgres://db');
    });

    test('mounted by a startup hook, after it awaits, is started, as is one '
        'that it mounts', () async {
      var admin = Angel(), reports = Angel();
      admin.startupHooks.add((a) async {
        hooks.add('admin started');
        await Future<void>.delayed(const Duration(milliseconds: 10));
        a.mount('/reports', reports);
      });
      reports.startupHooks.add((_) => hooks.add('reports started'));
      app.startupHooks.add((a) async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        a.mount('/admin', admin);
      });
      await app.runStartupHooks();
      expect(hooks, containsAllInOrder(['admin started', 'reports started']));
      expect(hooks.where((h) => h == 'admin started'), hasLength(1));
      expect(hooks.where((h) => h == 'reports started'), hasLength(1));
    });

    test('runs each hook with its own app', () async {
      var configured = <Angel>[];
      child.startupHooks
        ..clear()
        ..add(configured.add);
      await app.runStartupHooks();
      expect(configured, [same(child)]);
    });
  });

  group('a shared app', () {
    late Angel api, other;
    late _PoolService pool;
    late List<String> hooks;

    setUp(() {
      hooks = [];
      pool = _PoolService();
      api = Angel(logger: app.logger)..use('/pool', pool);
      api.startupHooks.add((_) => hooks.add('started'));
      api.shutdownHooks.add((_) => hooks.add('stopped'));
      other = Angel(logger: app.logger);
    });

    test('mounted on two served apps starts once, and is closed with the '
        'last', () async {
      app.mount('/api', api);
      other.mount('/api', api);
      var first = AngelHttp(app), second = AngelHttp(other);
      await first.startServer();
      await second.startServer();
      expect(hooks, ['started']);

      await first.close();
      expect(hooks, ['started']);
      expect(pool.closes, 0);
      expect(api.services, isNotEmpty);

      await second.close();
      expect(hooks, ['started', 'stopped']);
      expect(pool.closes, 1);
    });

    test('mounted, and served by its own driver, starts once, and is closed '
        'with the last', () async {
      app.mount('/api', api);
      var parent = AngelHttp(app), own = AngelHttp(api);
      await own.startServer();
      await parent.startServer();
      expect(hooks, ['started']);

      await own.close();
      expect(pool.closes, 0);
      await parent.close();
      expect(hooks, ['started', 'stopped']);
      expect(pool.closes, 1);
    });

    test('has the apps mounted on it closed with its last start', () async {
      var dbPool = _PoolService();
      var db = Angel(logger: app.logger)..use('/pool', dbPool);
      api.mount('/db', db);
      app.mount('/api', api);
      other.mount('/api', api);
      var first = AngelHttp(app), second = AngelHttp(other);
      await first.startServer();
      await second.startServer();
      await first.close();
      expect(dbPool.closes, 0);
      await second.close();
      expect(dbPool.closes, 1);
    });

    test('of two drivers closed at once runs its shutdown hooks once, and '
        'is closed', () async {
      app.mount('/api', api);
      other.mount('/api', api);
      var first = AngelHttp(app), second = AngelHttp(other);
      await first.startServer();
      await second.startServer();
      await Future.wait([first.close(), second.close()]);
      expect(hooks, ['started', 'stopped']);
      expect(pool.closes, 1);
    });

    test('of one app served by two drivers closed at once runs its shutdown '
        'hooks once, and is closed', () async {
      var first = AngelHttp(api), second = AngelHttp(api);
      await first.startServer();
      await second.startServer();
      await Future.wait([first.close(), second.close()]);
      expect(hooks, ['started', 'stopped']);
      expect(pool.closes, 1);
    });

    test('stopped twice at once, of two starts, runs its shutdown hooks '
        'once, and is closed', () async {
      await api.runStartupHooks();
      await api.runStartupHooks();
      await Future.wait([api.stop(), api.stop()]);
      expect(hooks, ['started', 'stopped']);
      expect(pool.closes, 1);
    });

    test('whose startup hook fails starts again, running its hooks, and is '
        'stopped once', () async {
      var ready = false;
      api.startupHooks.add((_) {
        if (!ready) throw StateError('The database is not ready.');
      });
      app.mount('/api', api);
      var driver = AngelHttp(app);
      await expectLater(driver.startServer(), throwsStateError);
      await expectLater(driver.startServer(), throwsStateError);
      expect(hooks, ['started', 'started']);

      ready = true;
      await driver.startServer();
      expect(hooks, ['started', 'started', 'started']);
      await driver.close();
      expect(hooks.last, 'stopped');
      expect(pool.closes, 1);
    });

    test('started while it is stopping fails, without running its hooks, '
        'and is closed once', () async {
      var stopped = Completer<void>();
      api.shutdownHooks.add((_) => stopped.future);
      await api.runStartupHooks();
      var stopping = api.stop();
      await Future<void>.delayed(Duration.zero);
      await expectLater(api.runStartupHooks(), throwsStateError);

      stopped.complete();
      await stopping;
      expect(hooks, ['started', 'stopped']);
      expect(pool.closes, 1);
    });

    test('closed fails to start, and so does an app it is mounted '
        'on', () async {
      await api.close();
      await expectLater(api.runStartupHooks(), throwsStateError);
      app.mount('/api', api);
      await expectLater(app.runStartupHooks(), throwsStateError);
      expect(hooks, isEmpty);
    });

    test('started twice at once runs its hooks once, and both wait for '
        'them', () async {
      var done = false;
      api.startupHooks
        ..clear()
        ..add((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          done = true;
          hooks.add('started');
        });
      app.mount('/api', api);
      other.mount('/api', api);
      var both = [app.runStartupHooks(), other.runStartupHooks()];
      await both[1];
      expect(done, isTrue);
      await both[0];
      expect(hooks, ['started']);
    });
  });
}
