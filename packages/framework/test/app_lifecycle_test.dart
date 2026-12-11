import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

/// A service that takes a while to close, as one of a database pool does,
/// or fails to.
class _PoolService extends Service {
  final bool fails;
  bool closed = false;

  _PoolService({this.fails = false});

  @override
  Future close() async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (fails) throw StateError('Could not close the pool.');
    closed = true;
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

    test('runs each hook with its own app', () async {
      var configured = <Angel>[];
      child.startupHooks
        ..clear()
        ..add(configured.add);
      await app.runStartupHooks();
      expect(configured, [same(child)]);
    });
  });
}
