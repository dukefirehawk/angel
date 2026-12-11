import 'dart:convert';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_mock_request/angel3_mock_request.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

void main() {
  late Angel app;
  late AngelHttp http;

  // In production, where the routes of a request are cached.
  setUp(() {
    app =
        Angel(
            environment: const AngelEnvironment('production'),
            logger: Logger.detached('test'),
          )
          ..get('/users', (req, res) => 'the users')
          ..fallback((req, res) {
            res
              ..statusCode = 404
              ..write('not found');
            return false;
          });
    http = AngelHttp(app, useZone: false);
  });

  /// The status and body of a `GET` of [path], of the method [override] if
  /// given, as `X-HTTP-Method-Override` asks for.
  Future<(int, String)> get(String path, {String? override}) async {
    app.optimizeForProduction(force: true);
    var rq = MockHttpRequest('GET', Uri(path: path));
    if (override != null) rq.headers.set('x-http-method-override', override);
    await rq.close();
    await http.handleRequest(rq);
    var body = await rq.response.transform(utf8.decoder).join();
    return (rq.response.statusCode, body);
  }

  // `GE` and `Tusers` make the letters of `GET` and `users`.
  test('a request of another method and path does not cache its routes for '
      'a route', () async {
    expect(await get('/Tusers', override: 'GE'), (404, 'not found'));
    expect(await get('/users'), (200, '"the users"'));
  });

  test('a request of another method and path is not answered by the routes '
      'cached of a route', () async {
    expect(await get('/users'), (200, '"the users"'));
    expect(await get('/Tusers', override: 'GE'), (404, 'not found'));
  });
}
