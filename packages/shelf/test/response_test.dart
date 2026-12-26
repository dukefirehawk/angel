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
    'cookies of an embedded handler are sent as they were written',
    () async {
      const written = [
        'a=1; Secure; Partitioned; Priority=High',
        // Which dart:io cannot read.
        'b="x y"; Path=/',
        'c; path=/',
        'd=4; HttpOnly',
      ];
      Future<List<String>?> sent(
        RequestHandler handler, {
        bool isChanged = false,
      }) async {
        var outer = Angel(logger: Logger.detached('outer'))..fallback(handler);
        if (isChanged) {
          outer.responseFinalizers.add((req, res) {
            for (var cookie in res.cookies) {
              cookie.secure = true;
            }
          });
        }
        var http = AngelHttp(outer);
        await http.startServer('127.0.0.1', 0);
        addTearDown(http.close);
        var rs = await (await client.getUrl(http.uri)).close();
        expect(await read(rs), 'ok');
        return rs.headers['set-cookie'];
      }

      var handler = embedShelf(
        (rq) => shelf.Response.ok('ok', headers: {'set-cookie': written}),
      );
      expect(await sent(handler), written);
      expect(await sent(handler, isChanged: true), [
        ...written.take(3),
        'd=4; Secure; HttpOnly',
      ]);

      // One with an AngelShelf inside another app.
      app.get('/', (req, res) {
        res.cookies
          ..add(Cookie('a', '1'))
          ..add(Cookie('b', '2'));
        res.write('ok');
      });
      expect(await sent(embedShelf(started().handler)), [
        'a=1; HttpOnly',
        'b=2; HttpOnly',
      ]);
    },
  );

  group('the address of the client', () {
    late List<String> warnings;

    setUp(() {
      warnings = [];
      app.logger.onRecord
          .where((record) => record.level == Level.WARNING)
          .listen((record) => warnings.add(record.message));
      app.get('/', (req, res) => req.ip);
    });

    Future<String> ip(Map<String, Object> context) async =>
        (await started().handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost/'),
            context: context,
          ),
        )).readAsString();

    test('is the one that shelf_io gives', () async {
      for (var address in ['192.0.2.7', '2001:db8::7']) {
        expect(
          await ip({'shelf.io.connection_info': _Info(address)}),
          '"$address"',
        );
      }
      expect(await read(await open('/')), '"127.0.0.1"');
      expect(warnings, isEmpty);
    });

    test('is that of the request it is embedded in', () async {
      var outer = ShelfRequestContext(
        app,
        app.container.createChild(),
        shelf.Request(
          'GET',
          Uri.parse('http://localhost/'),
          context: {'shelf.io.connection_info': _Info('192.0.2.7')},
        ),
        '/',
      );
      expect(await ip({'angel3_shelf.request': outer}), '"192.0.2.7"');
      expect(warnings, isEmpty);
    });

    test('is warned about once if it is not known', () async {
      expect(await ip({}), '"127.0.0.1"');
      expect(await ip({}), '"127.0.0.1"');
      expect(warnings, [contains('enforceIp')]);
    });
  });

  group('compressed,', () {
    var text = 'text ' * 200;
    for (var (name, handler) in <(String, RequestHandler)>[
      ('a value', (req, res) => res.serialize(text)),
      (
        'writes',
        (req, res) {
          res.write(text.substring(0, 100));
          res.write(text.substring(100));
        },
      ),
      (
        'a stream with a length',
        (req, res) async {
          res.contentLength = text.length;
          await res.addStream(Stream.value(utf8.encode(text)));
        },
      ),
      (
        'writes and streams',
        (req, res) async {
          res.write(text.substring(0, 100));
          await res.addStream(
            Stream.value(utf8.encode(text.substring(100, 200))),
          );
          res.write(text.substring(200));
        },
      ),
      (
        'a file',
        (req, res) => res.streamFile(
          MemoryFileSystem().file('a.txt')..writeAsStringSync(text),
        ),
      ),
    ]) {
      test('$name can be read', () async {
        app.get('/', (req, res) {
          res.encoders['gzip'] = gzip.encoder;
          return handler(req, res);
        });
        client.autoUncompress = false;
        for (var encoding in ['gzip', 'br', 'gzip;q=0']) {
          var rq = await client.get('127.0.0.1', server.port, '/');
          rq.headers.set('accept-encoding', encoding);
          var rs = await rq.close();
          var isGzip = encoding == 'gzip';
          var body = await rs.expand((data) => data).toList();
          expect(
            rs.headers.value('content-encoding'),
            isGzip ? 'gzip' : isNull,
          );
          expect(rs.headers.value('vary'), 'Accept-Encoding');
          if (isGzip) {
            expect(body.length, lessThan(text.length ~/ 2));
            // Of the compressed body, if it was not streamed.
            expect(rs.contentLength, anyOf(-1, body.length));
            body = gzip.decode(body);
          }
          expect(
            utf8.decode(body),
            name == 'a value' ? json.encode(text) : text,
          );
        }
      });
    }

    test('drops what was written of a failed handler', () async {
      app.get('/', (req, res) {
        res.encoders['gzip'] = gzip.encoder;
        res.write('secret');
        var length = res.unsentLength;
        res.discardUnsent();
        throw AngelHttpException.forbidden(message: '$length');
      });
      var rs = await open('/');
      expect(rs.statusCode, 403);
      expect((json.decode(await read(rs)) as Map)['message'], '6');
    });
  });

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

    for (var isEnded in [false, true]) {
      test('of a detached response fails too'
          '${isEnded ? ', but not once it was closed' : ''}', () async {
        app.get('/', (req, res) async {
          await res.detach();
          await res.addStream(Stream.value(bytes('part')));
          if (isEnded) await res.close();
          throw StateError('secret');
        });
        if (isEnded) {
          expect(await read(await open('/')), 'part');
        } else {
          await expectLater(
            () async => await read(await open('/')),
            throwsA(isA<HttpException>()),
          );
        }
      });
    }

    for (var isWaiting in [true, false]) {
      test('that fails, fails for the client'
          '${isWaiting ? ' and its handler' : ', also if its handler does not '
                    'wait for it'}', () async {
        var errors = <Object>[];
        var isLogged = Completer<void>();
        app.logger.onRecord
            .where((record) => record.message.contains('broken'))
            .listen((_) => isLogged.isCompleted ? null : isLogged.complete());
        app.get('/', (req, res) async {
          Stream<List<int>> source() async* {
            yield bytes('part');
            throw StateError('broken');
          }

          var added = res.addStream(source());
          if (!isWaiting) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            return;
          }
          try {
            await added;
          } catch (e) {
            errors.add(e);
            rethrow;
          }
        });
        await expectLater(
          () async => await read(await open('/')),
          throwsA(isA<HttpException>()),
        );
        if (isWaiting) {
          await isLogged.future.timeout(const Duration(seconds: 5));
          expect(errors.single, isA<StateError>());
        }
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

/// What `shelf_io` gives of a connection from [address].
class _Info implements HttpConnectionInfo {
  final String address;

  _Info(this.address);

  @override
  InternetAddress get remoteAddress => InternetAddress(address);

  @override
  int get remotePort => 50000;

  @override
  int get localPort => 80;
}
