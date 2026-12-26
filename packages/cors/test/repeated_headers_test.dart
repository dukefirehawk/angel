import 'dart:convert';
import 'dart:io';

import 'package:angel3_cors/angel3_cors.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:test/test.dart';

const origin = 'Origin: https://a.example';
const method = 'Access-Control-Request-Method: GET';

/// Requests that have a header of CORS more than once, as no browser sends.
void main() {
  late HttpServer server;

  Future<void> start([CorsOptions? options]) async {
    var app = Angel()
      ..fallback(cors(options))
      ..all('/', (req, res) => 'ok');
    server = await AngelHttp(app, useZone: false).startServer();
    addTearDown(() => server.close(force: true));
  }

  /// The status and the headers of the answer to a request of [lines]: an
  /// `HttpClient` sends some headers only once.
  Future<(int, Map<String, String>)> send(
    String method,
    List<String> lines,
  ) async {
    var socket = await Socket.connect(server.address, server.port);
    socket.write(
      [
        '$method / HTTP/1.1',
        'Host: localhost',
        'Connection: close',
        ...lines,
        '\r\n',
      ].join('\r\n'),
    );
    var answer = await utf8.decodeStream(socket);
    socket.destroy();
    var head = answer.split('\r\n\r\n').first.split('\r\n');
    return (
      int.parse(head.first.split(' ')[1]),
      {
        for (var line in head.skip(1))
          line.split(': ').first.toLowerCase(): line.split(': ').last,
      },
    );
  }

  const allowOrigin = 'access-control-allow-origin';

  group('several origins', () {
    test('are not allowed, where the origin is reflected', () async {
      await start(CorsOptions(origin: ['https://a.example']));
      expect(
        (await send('GET', [origin])).$2[allowOrigin],
        'https://a.example',
      );
      for (var other in [origin, 'Origin: https://b.example']) {
        var (status, headers) = await send('GET', [origin, other]);
        expect(status, 200);
        expect(headers, isNot(contains(allowOrigin)));
        (status, headers) = await send('OPTIONS', [origin, other, method]);
        expect(status, 204);
        expect(headers, isNot(contains(allowOrigin)));
      }
    });

    test('are not given to a function', () async {
      await start(CorsOptions(origin: (String origin) => true));
      var (status, headers) = await send('GET', [origin, origin]);
      expect(status, 200);
      expect(headers, isNot(contains(allowOrigin)));
    });

    test('are allowed, where any is', () async {
      await start();
      var (status, headers) = await send('GET', [origin, origin]);
      expect((status, headers[allowOrigin]), (200, '*'));
    });
  });

  test('several request methods are no preflight', () async {
    await start();
    expect((await send('OPTIONS', [origin, method])).$1, 204);
    var (status, headers) = await send('OPTIONS', [origin, method, method]);
    expect(status, 200);
    expect(headers, isNot(contains('access-control-allow-methods')));
  });

  test('several lists of request headers are one', () async {
    await start();
    var (status, headers) = await send('OPTIONS', [
      origin,
      method,
      'Access-Control-Request-Headers: x-a, x-b',
      'Access-Control-Request-Headers: x-c',
    ]);
    expect(status, 204);
    expect(headers['access-control-allow-headers'], 'x-a, x-b, x-c');
  });
}
