@Timeout(Duration(seconds: 20))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_framework/http2.dart';
import 'package:angel3_shelf/angel3_shelf.dart';
import 'package:http2/transport.dart' as http2;
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';

/// The requests that `embedShelf` makes.
void main() {
  late Angel app;

  shelf.Response echo(shelf.Request rq) =>
      shelf.Response.ok('${rq.requestedUri} ${rq.handlerPath} ${rq.url}');

  setUp(() => app = Angel(logger: Logger.detached('shelf')));

  SecurityContext tls(List<String> protocols) => SecurityContext()
    ..useCertificateChain('../framework/dev.pem')
    ..usePrivateKey('../framework/dev.key', password: 'dartdart')
    ..setAlpnProtocols(protocols, true);

  /// Sends the request line and headers [head], and returns the status and
  /// body.
  Future<(int, String)> send(String head, {SecurityContext? context}) async {
    var driver = context == null
        ? AngelHttp(app)
        : AngelHttp.fromSecurityContext(app, context);
    await driver.startServer('127.0.0.1', 0);
    addTearDown(driver.close);
    var port = driver.server!.port;
    var socket = context == null
        ? await Socket.connect('127.0.0.1', port)
        : await SecureSocket.connect(
            '127.0.0.1',
            port,
            onBadCertificate: (_) => true,
          );
    addTearDown(socket.destroy);
    // Of HTTP/1.0, so that the body is not chunked.
    socket.write('$head\r\n\r\n');
    var text = await utf8.decoder
        .bind(socket)
        .join()
        .timeout(const Duration(seconds: 5));
    var end = text.indexOf('\r\n\r\n');
    return (int.parse(text.split(' ')[1]), text.substring(end + 4));
  }

  test('have the query', () async {
    app.get('/q', embedShelf(echo));
    expect(await send('GET /q?a=1&b=x%20y HTTP/1.0\r\nHost: a.b:81'), (
      200,
      'http://a.b:81/q?a=1&b=x%20y / q?a=1&b=x%20y',
    ));
  });

  test('have the query over AngelShelf', () async {
    app.get('/q', embedShelf(echo));
    var rs = await AngelShelf(app)
        .handler(shelf.Request('GET', Uri.parse('http://a.b/q?a=1')));
    expect(await rs.readAsString(), 'http://a.b/q?a=1 / q?a=1');
  });

  {
    var query = 'a=%ff';
    test('with a query that cannot be decoded are a 400', () async {
      app.get('/q', embedShelf(echo));
      var (status, _) = await send('GET /q?$query HTTP/1.0\r\nHost: a.b');
      expect(status, 400);
    });
  }

  test('are of an absolute URL, or a path of several slashes', () async {
    app.fallback(embedShelf(echo));
    expect(await send('GET http://x.y/z?a=1 HTTP/1.0\r\nHost: a.b'), (
      200,
      'http://a.b/z?a=1 / z?a=1',
    ));
    var (status, _) = await send('GET //z HTTP/1.0\r\nHost: a.b');
    expect(status, 200);
  });

  test('have the url after the handlerPath', () async {
    app.get('/mnt/x/y', embedShelf(echo, handlerPath: '/mnt/'));
    expect(await send('GET /mnt/x/y?a=1 HTTP/1.0\r\nHost: a.b'), (
      200,
      'http://a.b/mnt/x/y?a=1 /mnt/ x/y?a=1',
    ));
  });

  group('have the scheme of the client', () {
    setUp(() => app.get('/', embedShelf(echo)));

    test('over HTTPS', () async {
      var (_, body) = await send(
        'GET / HTTP/1.0\r\nHost: a.b',
        context: tls(['http/1.1']),
      );
      expect(body, startsWith('https://a.b/ '));
    });

    for (var (proto, scheme) in [
      ('https', 'https'),
      ('http', 'http'),
      ('ftp', 'http'),
      ('not a scheme', 'http'),
    ]) {
      test('through a proxy: $proto', () async {
        var (status, body) = await send(
          'GET / HTTP/1.0\r\nHost: a.b\r\nX-Forwarded-Proto: $proto',
        );
        expect(status, 200);
        expect(body, startsWith('$scheme://a.b/ '));
      });
    }

    test('over AngelShelf', () async {
      var rs = await AngelShelf(app)
          .handler(shelf.Request('GET', Uri.parse('https://a.b/')));
      expect(await rs.readAsString(), startsWith('https://a.b/ '));
    });
  });

  group('over HTTP/2', () {
    /// The status and body of a `POST` of `abc` to [path], and whether its
    /// stream was reset.
    Future<(String?, String, bool)> post(String path) async {
      var driver = AngelHttp2(app, tls(['h2']));
      var server = await driver.startServer('127.0.0.1', 0);
      addTearDown(driver.close);
      var client = http2.ClientTransportConnection.viaSocket(
        await SecureSocket.connect(
          '127.0.0.1',
          server.port,
          onBadCertificate: (_) => true,
          supportedProtocols: ['h2'],
        ),
      );
      addTearDown(client.terminate);
      var stream = client.makeRequest([
        http2.Header.ascii(':method', 'POST'),
        http2.Header.ascii(':path', path),
        http2.Header.ascii(':scheme', 'https'),
        http2.Header.ascii(':authority', 'a.b'),
      ])..sendData(utf8.encode('abc'), endStream: true);
      String? status;
      var body = StringBuffer();
      try {
        await for (var message in stream.incomingMessages.timeout(
          const Duration(seconds: 5),
        )) {
          if (message is http2.HeadersStreamMessage) {
            status = [
              for (var header in message.headers)
                if (ascii.decode(header.name) == ':status')
                  ascii.decode(header.value),
            ].first;
          } else if (message is http2.DataStreamMessage) {
            body.write(utf8.decode(message.bytes));
          }
        }
      } on http2.StreamTransportException {
        return (status, '$body', true);
      }
      return (status, '$body', false);
    }

    test('are answered', () async {
      app.post('/q', embedShelf(echo));
      expect(await post('/q?a=1'), ('200', 'https://a.b/q?a=1 / q?a=1', false));
    });

    test('can be hijacked, to read and write the body', () async {
      app.post(
        '/',
        embedShelf(
          (rq) => rq.hijack((channel) async {
            channel.sink.add(utf8.encode('got '));
            await channel.sink.addStream(channel.stream);
            await channel.sink.close();
          }),
        ),
      );
      expect(await post('/'), ('200', 'got abc', false));
    });

    test('fail if the hijack does', () async {
      app.post('/', embedShelf((rq) => rq.hijack((_) => throw 'failed')));
      var (_, _, isReset) = await post('/');
      expect(isReset, isTrue);
    });
  });

  test('can be answered with a Stream<Uint8List>', () async {
    app.get(
      '/',
      embedShelf(
        (rq) => shelf.Response.ok(
          Stream<Uint8List>.fromIterable([utf8.encode('a'), utf8.encode('b')]),
        ),
      ),
    );
    expect(await send('GET / HTTP/1.0\r\nHost: a.b'), (200, 'ab'));
  });
}
