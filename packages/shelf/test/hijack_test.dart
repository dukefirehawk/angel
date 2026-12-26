import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_shelf/angel3_shelf.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

void main() {
  late AngelHttp http;
  late Completer<void> closed;
  late Completer<void> release;

  setUp(() async {
    closed = Completer<void>();
    release = Completer<void>();

    // Answers once [release] completes, then closes the connection.
    shelf.Response handler(shelf.Request request) {
      request.hijack((StreamChannel<List<int>> channel) async {
        await release.future;
        channel.sink.add(utf8.encode('HTTP/1.1 200 OK\r\n\r\nhijacked'));
        await channel.sink.close();
      });
    }

    var app = Angel();
    app.fallback((req, res) {
      req.shutdownHooks.add(() {
        if (!closed.isCompleted) closed.complete();
      });
      return true;
    });
    app.fallback(embedShelf(handler));
    http = AngelHttp(app);
    await http.startServer('127.0.0.1', 0);
  });

  tearDown(() => http.close());

  test('closes the request once the hijacked socket is closed', () async {
    var client = HttpClient();
    addTearDown(() => client.close(force: true));
    var rq = await client.getUrl(http.uri.replace(path: '/hijack'));
    var response = rq.close();

    // The handler has the connection, and has not closed it.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(closed.isCompleted, isFalse);

    release.complete();
    var rs = await response;
    expect(await rs.transform(utf8.decoder).join(), 'hijacked');
    await closed.future.timeout(const Duration(seconds: 5));
  });

  /// The whole of what a server sends for a `POST` of `abc`.
  Future<String> post(int port) async {
    var socket = await Socket.connect('127.0.0.1', port);
    addTearDown(socket.destroy);
    socket.write(
      'POST / HTTP/1.1\r\nHost: a.b\r\nContent-Length: 3\r\n\r\nabc',
    );
    return utf8.decoder.bind(socket).join().timeout(const Duration(seconds: 5));
  }

  /// Serves [callback], given each hijacked connection, over [AngelShelf].
  Future<(AngelShelf, int)> serveShelf(
    FutureOr<void> Function(StreamChannel<List<int>> channel) callback, {
    List<String>? events,
  }) async {
    var app = Angel(logger: Logger.detached('hijack'));
    app.fallback((req, res) {
      req.shutdownHooks.add(() => events?.add('closed'));
      return true;
    });
    app.fallback(embedShelf((rq) => rq.hijack(callback)));
    var driver = AngelShelf(app);
    var server = await shelf_io.serve(driver.handler, '127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    return (driver, server.port);
  }

  test('over AngelShelf gives the connection', () async {
    var events = <String>[];
    var (_, port) = await serveShelf((channel) async {
      events.add('hijacked');
      channel.sink.add(utf8.encode('HTTP/1.1 200 OK\r\n\r\ngot '));
      channel.sink.add(await channel.stream.first);
      await channel.sink.close();
    }, events: events);
    expect(await post(port), 'HTTP/1.1 200 OK\r\n\r\ngot abc');
    await pumpEventQueue();
    expect(events, ['hijacked', 'closed']);
  });

  test(
    'over AngelShelf, without a connection to give, writes the body',
    () async {
      var app = Angel(logger: Logger.detached('hijack'));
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
      var rs = await AngelShelf(app)
          .handler(shelf.Request('POST', Uri.parse('http://a/'), body: 'abc'))
          .timeout(const Duration(seconds: 5));
      expect(
        await rs.readAsString().timeout(const Duration(seconds: 5)),
        'got abc',
      );
    },
  );

  for (var isAsync in [false, true]) {
    group('that fails${isAsync ? ' later' : ''}', () {
      FutureOr<void> fail(StreamChannel<List<int>> channel) => isAsync
          ? Future.delayed(
              const Duration(milliseconds: 10),
              () => throw StateError('failed'),
            )
          : throw StateError('failed');

      test('closes the connection', () async {
        var app = Angel(logger: Logger.detached('hijack'));
        var logged = <Object?>[];
        app.logger.onRecord.listen((r) => logged.add(r.error));
        var isClosed = Completer<void>();
        app.fallback((req, res) {
          req.shutdownHooks.add(isClosed.complete);
          return true;
        });
        app.fallback(embedShelf((rq) => rq.hijack(fail)));
        var driver = AngelHttp(app);
        await driver.startServer('127.0.0.1', 0);
        addTearDown(driver.close);
        expect(await post(driver.server!.port), isEmpty);
        await isClosed.future.timeout(const Duration(seconds: 5));
        expect(logged, contains(isStateError));
      });

      test('closes the connection over AngelShelf', () async {
        var events = <String>[];
        var (_, port) = await serveShelf(fail, events: events);
        expect(await post(port), isEmpty);
        await pumpEventQueue();
        expect(events, ['closed']);
      });
    });
  }
}
