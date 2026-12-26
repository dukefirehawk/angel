@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_shelf/angel3_shelf.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

/// The routes, the shutdown and the connections of an [AngelShelf].
void main() {
  late Angel app;

  setUp(() => app = Angel(logger: Logger.detached('shelf')));

  shelf.Request get(String path) =>
      shelf.Request('GET', Uri.parse('http://localhost$path'));

  Future<String> read(FutureOr<shelf.Response> response) async =>
      (await response).readAsString().timeout(const Duration(seconds: 5));

  group('routes added after the driver', () {
    late AngelShelf driver;
    late shelf.Handler middleware;

    setUp(() {
      app.get('/before', (req, res) => 'before');
      driver = AngelShelf(app);
      middleware = driver.middleware((_) => shelf.Response.ok('inner'));
      app.get('/after', (req, res) => 'after');
    });

    test('are answered', () async {
      expect(await read(middleware(get('/before'))), '"before"');
      expect(await read(middleware(get('/after'))), '"after"');
      expect(await read(middleware(get('/other'))), 'inner');
      expect((await driver.handler(get('/other'))).statusCode, 404);
    });

    test('are answered, if added after a request', () async {
      expect(await read(middleware(get('/later'))), 'inner');
      app.get('/later', (req, res) => 'later');
      expect(await read(middleware(get('/later'))), '"later"');
      expect(await read(middleware(get('/other'))), 'inner');
    });

    test('can pass a request on', () async {
      app.get('/passed', (req, res) => true);
      expect(await read(middleware(get('/passed'))), 'inner');
    });

    test('are answered by two drivers of the app', () async {
      var other = AngelShelf(app);
      app.get('/later', (req, res) => 'later');
      await read(middleware(get('/later')));
      var routes = app.routes.length;
      for (var i = 0; i < 3; i++) {
        expect(await read(other.handler(get('/later'))), '"later"');
        expect(await read(middleware(get('/later'))), '"later"');
      }
      expect(app.routes, hasLength(routes));
    });

    test('are answered in production', () async {
      app = Angel(
        logger: Logger.detached('shelf'),
        environment: AngelEnvironment('production'),
      );
      driver = AngelShelf(app);
      app.get('/after', (req, res) => 'after');
      app.startupHooks.add((app) => app.get('/hook', (req, res) => 'hook'));
      await driver.startServer();
      addTearDown(driver.close);
      expect(app.optimizedRouter, isNot(same(app)));
      middleware = driver.middleware((_) => shelf.Response.ok('inner'));
      expect(await read(middleware(get('/after'))), '"after"');
      expect(await read(middleware(get('/hook'))), '"hook"');
      expect(await read(middleware(get('/other'))), 'inner');
    });
  });

  group('close', () {
    late List<String> events;
    late Completer<void> arrived;
    late Completer<void> release;
    late AngelShelf driver;

    setUp(() {
      events = [];
      arrived = Completer();
      release = Completer();
      app.shutdownHooks.add((_) => events.add('hook'));
      app.get('/slow', (req, res) async {
        arrived.complete();
        await release.future;
        events.add('responded');
        return 'done';
      });
      driver = AngelShelf(app);
    });

    test('lets requests in progress finish, before the hooks', () async {
      var response = read(driver.handler(get('/slow')));
      await arrived.future;
      var closed = driver.close();
      await pumpEventQueue();
      expect(events, isEmpty);
      release.complete();
      await closed;
      expect(await response, '"done"');
      expect(events, ['responded', 'hook']);
    });

    test('does not wait past closeTimeout', () async {
      driver.closeTimeout = const Duration(milliseconds: 50);
      var response = read(driver.handler(get('/slow')));
      await arrived.future;
      await driver.close().timeout(const Duration(seconds: 5));
      expect(events, ['hook']);
      release.complete();
      await response;
    });
  });

  group('served by shelf_io', () {
    late HttpServer server;

    Future<void> serve() async {
      server = await shelf_io.serve(AngelShelf(app).handler, '127.0.0.1', 0);
      addTearDown(() => server.close(force: true));
    }

    /// The headers and body of the response to [head].
    Future<(String, String)> send(String head) async {
      var socket = await Socket.connect('127.0.0.1', server.port);
      addTearDown(socket.destroy);
      socket.write('$head\r\nConnection: close\r\n\r\n');
      var bytes = await socket
          .expand((data) => data)
          .toList()
          .timeout(const Duration(seconds: 5));
      var text = latin1.decode(bytes);
      var end = text.indexOf('\r\n\r\n');
      return (text.substring(0, end).toLowerCase(), text.substring(end + 4));
    }

    test('an HTTP/1.0 client gets a response', () async {
      app.get('/', (req, res) => 'hé');
      app.get('/none', (req, res) => throw AngelHttpException.conflict());
      app.get('/set', (req, res) {
        res.headers['Content-Length'] = '2';
        res.write('ab');
      });
      await serve();
      var (headers, body) = await send('GET / HTTP/1.0\r\nHost: a');
      expect(headers, contains('content-length: 5'));
      expect(utf8.decode(latin1.encode(body)), '"hé"');
      (headers, body) = await send('GET /none HTTP/1.0\r\nHost: a');
      expect(headers, contains(' 409 '));
      expect(body, isNotEmpty);
      (headers, body) = await send('GET /set HTTP/1.0\r\nHost: a');
      expect('content-length'.allMatches(headers), hasLength(1));
      expect(body, 'ab');
    });

    test('an HTTP/1.0 client gets a compressed response', () async {
      var text = 'text ' * 100;
      app.get('/', (req, res) {
        res.encoders['gzip'] = gzip.encoder;
        res.write(text);
      });
      await serve();
      var (headers, body) = await send(
        'GET / HTTP/1.0\r\nHost: a\r\nAccept-Encoding: gzip',
      );
      expect(headers, contains('content-encoding: gzip'));
      expect(headers, contains('content-length: ${body.length}'));
      expect(utf8.decode(gzip.decode(latin1.encode(body))), text);
    });

    test('a 204, a 304 and a HEAD have no length of an empty body', () async {
      app.get('/204', (req, res) {
        res.statusCode = 204;
      });
      app.get('/304', (req, res) {
        res.statusCode = 304;
      });
      app.addRoute('HEAD', '/head', (req, res) => res.close());
      await serve();
      for (var line in ['GET /204', 'GET /304', 'HEAD /head']) {
        var (headers, body) = await send('$line HTTP/1.1\r\nHost: a');
        expect(headers, isNot(contains('content-length')), reason: line);
        if (line != 'HEAD /head') expect(body, isEmpty);
      }
    });

    test('a request without a Host header has a hostname', () async {
      app.get('/', (req, res) => req.hostname);
      await serve();
      var (headers, body) = await send('GET / HTTP/1.0');
      expect(headers, contains(' 200 '));
      expect(json.decode(body), startsWith('127.0.0.1'));
    });
  });
}
