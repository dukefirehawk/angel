import 'dart:async';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_proxy/angel3_proxy.dart';
import 'package:test/test.dart';

void main() {
  late HttpServer remote;
  late AngelHttp http;
  late Completer<void> closed;

  // Starts an app that proxies /ws to [baseUrl], and completes [closed] once
  // the request's shutdown hooks run.
  Future<void> startProxy(Uri baseUrl, {bool recoverFromDead = true}) async {
    closed = Completer<void>();
    var app = Angel();
    var proxy = Proxy(baseUrl, recoverFromDead: recoverFromDead);
    app.fallback((req, res) {
      req.shutdownHooks.add(() {
        if (!closed.isCompleted) closed.complete();
      });
      return true;
    });
    app.get('/ws', proxy.handleRequest);
    app.fallback((req, res) => res.write('fallback'));
    http = AngelHttp(app);
    await http.startServer('127.0.0.1', 0);
  }

  Uri wsUri() => http.uri.replace(scheme: 'ws', path: '/ws');

  setUp(() async {
    // An echo server, which closes the socket on `bye`.
    remote = await HttpServer.bind('127.0.0.1', 0);
    remote.listen((rq) async {
      var socket = await WebSocketTransformer.upgrade(rq);
      socket.listen(
        (message) => message == 'bye' ? socket.close() : socket.add(message),
        onDone: socket.close,
      );
    });
  });

  tearDown(() async {
    await http.close();
    await remote.close(force: true);
  });

  test('closes the request once the proxied socket closes', () async {
    await startProxy(Uri.parse('http://127.0.0.1:${remote.port}'));
    var socket = await WebSocket.connect(wsUri().toString());
    var messages = StreamIterator(socket);

    socket.add('hello');
    expect(await messages.moveNext(), isTrue);
    expect(messages.current, 'hello');
    expect(closed.isCompleted, isFalse);

    await socket.close();
    await closed.future.timeout(const Duration(seconds: 5));
  });

  test('closes the request once the remote closes the socket', () async {
    await startProxy(Uri.parse('http://127.0.0.1:${remote.port}'));
    var socket = await WebSocket.connect(wsUri().toString());
    socket.add('bye');
    await socket.drain<void>().timeout(const Duration(seconds: 5));
    await closed.future.timeout(const Duration(seconds: 5));
  });

  group('a dead remote', () {
    late Uri dead;

    setUp(() async {
      var server = await ServerSocket.bind('127.0.0.1', 0);
      dead = Uri.parse('http://127.0.0.1:${server.port}');
      await server.close();
    });

    test('is a 502 without recoverFromDead', () async {
      await startProxy(dead, recoverFromDead: false);
      var client = HttpClient();
      addTearDown(() => client.close(force: true));
      var rq = await client.getUrl(http.uri.replace(path: '/ws'));
      rq.headers
        ..set('connection', 'Upgrade')
        ..set('upgrade', 'websocket')
        ..set('sec-websocket-version', '13')
        ..set('sec-websocket-key', 'dGhlIHNhbXBsZSBub25jZQ==');
      var rs = await rq.close();
      expect(rs.statusCode, 502);
      await rs.drain<void>();
      await closed.future.timeout(const Duration(seconds: 5));
    });

    test('runs the next handlers with recoverFromDead', () async {
      await startProxy(dead);
      var client = HttpClient();
      addTearDown(() => client.close(force: true));
      var rq = await client.getUrl(http.uri.replace(path: '/ws'));
      rq.headers
        ..set('connection', 'Upgrade')
        ..set('upgrade', 'websocket')
        ..set('sec-websocket-version', '13')
        ..set('sec-websocket-key', 'dGhlIHNhbXBsZSBub25jZQ==');
      var rs = await rq.close();
      expect(
        await rs.transform(const SystemEncoding().decoder).join(),
        'fallback',
      );
      await closed.future.timeout(const Duration(seconds: 5));
    });
  });
}
