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

  group('middleware gives the next handler the body', () {
    Future<String> post(String type, String body) => read(
      AngelShelf(app).middleware(
        (rq) async => shelf.Response.ok('next ${await rq.readAsString()}'),
      )(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost/'),
          headers: {'content-type': type},
          body: body,
        ),
      ),
    );

    test('that a handler parsed', () async {
      app.fallback((req, res) async {
        await req.parseBody();
        req.bodyAsMap['b'] = '2';
        return true;
      });
      expect(await post('application/json', '{"a":1}'), 'next {"a":1,"b":"2"}');
      expect(
        await post('application/x-www-form-urlencoded', 'a=1'),
        'next a=1&b=2',
      );
      expect(await post('text/plain', 'text'), 'next text');
    });

    test('that no handler read', () async {
      expect(await post('application/json', '{"a": 1}'), 'next {"a": 1}');
    });
  });

  group('an invalid status code is a 500', () {
    for (var (name, handler) in <(String, RequestHandler)>[
      ('of writes', (req, res) => res.write('x')),
      ('of a stream', (req, res) => res.addStream(Stream.value([1]))),
    ]) {
      test(name, () async {
        app.get('/', (req, res) {
          res.statusCode = 0;
          return handler(req, res);
        });
        var rs = await Future.value(AngelShelf(app).handler(get('/')))
            .timeout(const Duration(seconds: 5));
        expect(rs.statusCode, 500);
        expect(await read(rs), '500 Internal Server Error');
      });
    }
  });

  test('the path of req.uri starts with a slash', () async {
    app.fallback((req, res) => res.write('${req.uri}'));
    var driver = AngelShelf(app);
    for (var (path, uri) in [
      ('/a/b?q=1', '/a/b?q=1'),
      ('/a%20b/', '/a%20b/'),
      ('/', '/'),
      ('//a', '/a'),
    ]) {
      expect(await read(driver.handler(get(path))), uri);
    }
  });

  group('session', () {
    late AngelShelf driver;

    setUp(() {
      app.get('/set', (req, res) {
        req.session!['a'] = 1;
        return 'new: ${req.session!.isNew}';
      });
      app.get('/get', (req, res) => {'a': req.session!['a']});
      app.get('/destroy', (req, res) => req.session!.destroy());
      app.get('/none', (req, res) => 'none');
      driver = AngelShelf(app);
    });

    Future<(String body, String? cookie)> visit(
      String path, [
      String? cookie,
      String scheme = 'http',
    ]) async {
      var rs = await driver.handler(
        shelf.Request(
          'GET',
          Uri.parse('$scheme://localhost$path'),
          headers: {'cookie': ?cookie},
        ),
      );
      return (await read(rs), rs.headers['set-cookie']);
    }

    test('is that of the cookie', () async {
      var (body, cookie) = await visit('/set');
      expect(body, '"new: true"');
      expect(cookie, matches(r'^DARTSESSID=[0-9a-f]{32}; Path=/; HttpOnly$'));
      var id = cookie!.split(';').first;
      expect((await visit('/get', id)).$1, '{"a":1}');
      expect((await visit('/set', id)).$1, '"new: false"');
      expect((await visit('/get')).$1, '{"a":null}');
    });

    test('has a secure cookie over HTTPS', () async {
      expect((await visit('/set', null, 'https')).$2, contains('Secure'));
    });

    test('is not made for a request that does not read it', () async {
      expect(await visit('/none'), ('"none"', null));
    });

    test('never has the id of an unknown cookie', () async {
      var (_, cookie) = await visit('/set', 'DARTSESSID=chosen');
      expect(cookie, isNot(contains('chosen')));
    });

    test('ends once it is destroyed', () async {
      var id = (await visit('/set')).$2!.split(';').first;
      expect((await visit('/destroy', id)).$2, isNull);
      expect((await visit('/get', id)).$1, '{"a":null}');
    });

    test('ends after the timeout', () async {
      driver = AngelShelf(
        app,
        sessionTimeout: const Duration(milliseconds: 100),
      );
      var id = (await visit('/set')).$2!.split(';').first;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect((await visit('/get', id)).$1, '{"a":null}');
    });

    test('that is created after the response was sent is warned of', () async {
      var warnings = <String>[];
      app.logger.onRecord.listen((r) => warnings.add(r.message));
      app.get('/late', (req, res) async {
        await res.addStream(Stream.value(utf8.encode('x')));
        req.session!['a'] = 1;
      });
      expect(await visit('/late'), ('x', null));
      await pumpEventQueue();
      expect(warnings, contains(contains('DARTSESSID')));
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

    test('a stream is sent as it comes, if the context asks for it', () async {
      var parts = StreamController<List<int>>();
      app.get('/', (req, res) {
        res.properties['shelf_context'] = {'shelf.io.buffer_output': false};
        return res.addStream(parts.stream);
      });
      await serve();
      parts.add(utf8.encode('one'));
      var client = HttpClient();
      addTearDown(() => client.close(force: true));
      var rs = await (await client.get('127.0.0.1', server.port, '/')).close();
      var body = StreamIterator(utf8.decoder.bind(rs));
      await body.moveNext().timeout(const Duration(seconds: 5));
      expect(body.current, 'one');
      parts.add(utf8.encode('two'));
      await body.moveNext().timeout(const Duration(seconds: 5));
      expect(body.current, 'two');
      await parts.close();
      expect(await body.moveNext(), isFalse);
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
