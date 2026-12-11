import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

/// What an unexpected error tells that clients should not know.
const _secret = 'postgres://admin:hunter2@db';

void main() {
  for (var useZone in [true, false]) {
    group('${useZone ? 'with' : 'without'} a zone,', () {
      late AngelHttp driver;
      late List<LogRecord> logged;

      Future<void> start(String environment) async {
        var app = Angel(environment: AngelEnvironment(environment));
        logged = [];
        app.logger.onRecord.listen(logged.add);
        app
          ..get('/bug', (req, res) => throw StateError('connect to $_secret'))
          ..get(
            '/refused',
            (req, res) =>
                throw AngelHttpException.forbidden(message: 'Not yours.'),
          );
        driver = AngelHttp(app, useZone: useZone);
        await driver.startServer('127.0.0.1', 0);
      }

      tearDown(() => driver.close());

      Future<http.Response> get(String path, String accept) =>
          http.get(driver.uri.resolve(path), headers: {'accept': accept});

      test('in production, an unexpected error tells nothing, but is '
          'logged', () async {
        await start('production');
        for (var accept in ['application/json', 'text/html']) {
          var response = await get('/bug', accept);
          expect(response.statusCode, 500);
          expect(response.body, isNot(contains('hunter2')));
          expect(response.body, contains('500 Internal Server Error'));
        }
        expect(logged.map((r) => '${r.error}'), contains(contains('hunter2')));
      });

      test('in production, an AngelHttpException keeps its message', () async {
        await start('production');
        var response = await get('/refused', 'application/json');
        expect(response.statusCode, 403);
        expect(response.body, contains('Not yours.'));
      });

      test('in development, an unexpected error tells its message', () async {
        await start('development');
        var response = await get('/bug', 'application/json');
        expect(response.statusCode, 500);
        expect(response.body, contains('hunter2'));
      });
    });
  }
}
