import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_shelf/angel3_shelf.dart';
import 'package:shelf/shelf.dart' as shelf;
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
}
