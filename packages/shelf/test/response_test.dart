import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_shelf/angel3_shelf.dart';
import 'package:file/memory.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

/// The cookies and streams of an [AngelShelf], over a real server.
void main() {
  late Angel app;
  AngelShelf? driver;
  late HttpServer server;
  late HttpClient client;
  late List<Object> uncaught;

  /// The driver, made once the app has its routes, as it adds the last one.
  AngelShelf started() => driver ??= AngelShelf(app)..startServer();

  setUp(() async {
    app = Angel(logger: Logger.detached('shelf'));
    driver = null;
    uncaught = [];
    // The errors that shelf reports of a body that fails.
    var starting = Completer<HttpServer>();
    runZonedGuarded(
      () => starting.complete(
        shelf_io.serve((rq) => started().handler(rq), '127.0.0.1', 0),
      ),
      (e, st) => uncaught.add(e),
      zoneSpecification: ZoneSpecification(print: (_, _, _, _) {}),
    );
    server = await starting.future;
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await server.close(force: true);
    await driver?.close();
  });

  Future<HttpClientResponse> open(String path, {String method = 'GET'}) async {
    var rq = await client.open(method, '127.0.0.1', server.port, path);
    rq.headers.set('accept', 'application/json');
    return rq.close().timeout(const Duration(seconds: 5));
  }

  Future<String> read(Stream<List<int>> body) =>
      utf8.decodeStream(body).timeout(const Duration(seconds: 5));

  List<int> bytes(String text) => utf8.encode(text);

  group('cookies', () {
    test('are sent, each on its own', () async {
      app.get('/', (req, res) {
        res.cookies
          ..add(
            Cookie('token', 'a')
              ..httpOnly = true
              ..expires = DateTime.utc(2100),
          )
          ..add(Cookie('theme', 'dark'));
        return 'ok';
      });
      var rs = await open('/');
      expect(await read(rs), '"ok"');
      expect(rs.cookies.map((c) => '${c.name}=${c.value}'), [
        'token=a',
        'theme=dark',
      ]);
      expect(rs.cookies.first.httpOnly, isTrue);
      expect(rs.cookies.first.expires, DateTime.utc(2100));
    });

    test('are sent with an error', () async {
      app.get('/', (req, res) {
        res.cookies.add(Cookie('token', ''));
        throw AngelHttpException.forbidden();
      });
      var rs = await open('/');
      expect(rs.statusCode, 403);
      expect(rs.cookies.single.name, 'token');
    });

    test('of a header are sent too, once', () async {
      app.get('/', (req, res) {
        var cookie = Cookie('a', '1');
        res
          ..headers['Set-Cookie'] = cookie.toString()
          ..cookies.add(cookie)
          ..cookies.add(Cookie('b', '2'));
        return 'ok';
      });
      var rs = await open('/');
      expect(rs.cookies.map((c) => c.name), ['a', 'b']);
    });

    test('of an embedded shelf handler are sent, each on its own', () async {
      var outer = Angel(logger: Logger.detached('outer'));
      outer.fallback(
        embedShelf(
          (rq) => shelf.Response.ok(
            'ok',
            headers: {
              'set-cookie': [
                'a=1; Expires=Fri, 01 Jan 2100 00:00:00 GMT',
                'b=2; HttpOnly',
              ],
            },
          ),
        ),
      );
      var http = AngelHttp(outer);
      await http.startServer('127.0.0.1', 0);
      addTearDown(http.close);
      var rs = await (await client.getUrl(http.uri)).close();
      expect(await read(rs), 'ok');
      expect(rs.cookies.map((c) => '${c.name}=${c.value}'), ['a=1', 'b=2']);
      expect(rs.cookies.first.expires, DateTime.utc(2100));
      expect(rs.cookies.last.httpOnly, isTrue);
    });
  });

  test(
    'a cookie of an embedded handler that cannot be read is no error',
    () async {
      var res = ShelfResponseContext(app);
      unawaited(
        mergeShelfResponse(
          shelf.Response.ok(
            'ok',
            headers: {
              'set-cookie': ['a=1', 'b="x y"; Path=/'],
            },
          ),
          res,
        ),
      );
      expect(res.cookies, isEmpty);
      expect(res.headers['set-cookie'], contains('a=1'));
    },
  );

  group('a stream', () {
    test('that a handler waits for is sent', () async {
      var isClosed = false;
      app.get('/', (req, res) async {
        req.shutdownHooks.add(() => isClosed = true);
        res
          ..statusCode = 201
          ..headers['x-foo'] = 'bar'
          ..cookies.add(Cookie('a', '1'))
          ..write('a');
        await res.addStream(Stream.fromIterable([bytes('b'), bytes('c')]));
        res.write('d');
        await res.addStream(Stream.value(bytes('e')));
        res.write('f');
      });
      var rs = await open('/');
      expect(rs.statusCode, 201);
      expect(rs.headers.value('x-foo'), 'bar');
      expect(rs.cookies.single.name, 'a');
      expect(await read(rs), 'abcdef');
      await pumpEventQueue();
      expect(isClosed, isTrue);
    });

    test('is sent as it comes', () async {
      var source = StreamController<List<int>>();
      app.get('/', (req, res) => res.addStream(source.stream));
      source.add(bytes('one'));
      // Of shelf, as `dart:io` buffers what it sends.
      var rs = await started().handler(
        shelf.Request('GET', Uri.parse('http://localhost/')),
      );
      var body = StreamIterator(rs.read());
      expect(await body.moveNext(), isTrue);
      expect(utf8.decode(body.current), 'one');
      source.add(bytes('two'));
      expect(await body.moveNext(), isTrue);
      expect(utf8.decode(body.current), 'two');
      unawaited(source.close());
      expect(await body.moveNext(), isFalse);
    });

    test('of a file is sent, and none to a HEAD', () async {
      var file = MemoryFileSystem().file('a.txt')..writeAsStringSync('text');
      app.all('/', (req, res) => res.streamFile(file));
      var rs = await open('/');
      expect(await read(rs), 'text');
      expect(rs.contentLength, 4);
      rs = await open('/', method: 'HEAD');
      expect((rs.statusCode, await read(rs)), (200, ''));
    });

    test('of a detached response is sent', () async {
      app.get('/', (req, res) async {
        await res.detach();
        await res.addStream(Stream.value(bytes('text')));
        await res.close();
        await req.close();
      });
      expect(await read(await open('/')), 'text');
    });

    test('is sent by the middleware too', () async {
      app.get('/', (req, res) => res.addStream(Stream.value(bytes('text'))));
      var handler = started().middleware((_) => shelf.Response.ok('inner'));
      Future<String> get(String path) async => (await handler(
        shelf.Request('GET', Uri.parse('http://localhost$path')),
      )).readAsString().timeout(const Duration(seconds: 5));
      expect(await get('/'), 'text');
      expect(await get('/other'), isNot('text'));
    });

    test('ends once the client is gone', () async {
      var isCanceled = Completer<void>();
      var isDone = Completer<void>();
      var source = StreamController<List<int>>(onCancel: isCanceled.complete)
        ..add(bytes('one'));
      app.get('/', (req, res) async {
        await res.addStream(source.stream);
        isDone.complete();
      });
      var rs = await started().handler(
        shelf.Request('GET', Uri.parse('http://localhost/')),
      );
      await rs.read().first;
      await isCanceled.future.timeout(const Duration(seconds: 5));
      await isDone.future.timeout(const Duration(seconds: 5));
    });

    test('with a header that cannot be sent is a 500', () async {
      app.get('/', (req, res) async {
        res.headers['x-name'] = 'caf\u00e9';
        await res.addStream(Stream.value(bytes('text')));
      });
      var rs = await open('/');
      expect(rs.statusCode, 500);
      expect(await read(rs), isNot(contains('text')));
    });

    for (var isAdding in [false, true]) {
      test('fails for the client if its handler does after it was sent'
          '${isAdding ? ', while it is being added' : ''}', () async {
        var source = StreamController<List<int>>()..add(bytes('part'));
        if (!isAdding) unawaited(source.close());
        app.get('/', (req, res) async {
          var added = res.addStream(source.stream);
          if (isAdding) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          } else {
            await added;
          }
          expect(res.headersSent, isTrue);
          res.discardUnsent();
          throw StateError('secret');
        });
        await expectLater(
          () async => await read(await open('/')),
          throwsA(isA<HttpException>()),
        );
        await pumpEventQueue();
        expect('$uncaught', isNot(contains('TypeError')));
      });
    }

    test('that was not sent yet is not, if its handler fails', () async {
      app.get('/', (req, res) {
        unawaited(res.addStream(Stream.value(bytes('secret'))));
        res.discardUnsent();
        throw AngelHttpException.forbidden();
      });
      var rs = await open('/');
      expect(rs.statusCode, 403);
      expect(await read(rs), isNot(contains('secret')));
    });
  });
}
