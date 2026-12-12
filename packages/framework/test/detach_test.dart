import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_mock_request/angel3_mock_request.dart';
import 'package:test/test.dart';

void main() {
  late AngelHttp http;

  setUp(() async {
    var app = Angel();
    http = AngelHttp(app);

    app.get('/detach', (req, res) async {
      if (res is HttpResponseContext) {
        var io = res.detach();
        io.write('Hey!');
        await io.close();
      } else {
        throw StateError('This endpoint only supports HTTP/1.1.');
      }
    });
  });

  tearDown(() => http.close());

  test('detach response', () async {
    var rq = MockHttpRequest('GET', Uri.parse('/detach'));
    await rq.close();
    var rs = rq.response;
    await http.handleRequest(rq);
    var body = await rs.transform(utf8.decoder).join();
    expect(body, 'Hey!');
  });

  test('the request of a detached response stays open, until its handler '
      'closes it', () async {
    var app = Angel();
    var hooks = <String>[];
    var closed = Completer<void>();
    app.get('/rooms/:room', (req, res) {
      req.shutdownHooks.add(() => hooks.add('ran'));
      var io = (res as HttpResponseContext).detach();
      // After the handlers have run, as a WebSocket or an event stream.
      Timer(const Duration(milliseconds: 100), () async {
        io.write(
          'auth=${req.headers?.value('authorization')} '
          'room=${req.params['room']} hooks=$hooks',
        );
        await io.close();
        await req.close();
        closed.complete();
      });
      return false;
    });
    var driver = AngelHttp(app, useZone: false);
    var server = await driver.startServer();
    var client = HttpClient();
    try {
      var rq = await client.get('127.0.0.1', server.port, '/rooms/lobby');
      rq.headers.set('authorization', 'Bearer x');
      var rs = await rq.close();
      expect(
        await rs.transform(utf8.decoder).join(),
        'auth=Bearer x room=lobby hooks=[]',
      );
      await closed.future.timeout(const Duration(seconds: 3));
      expect(hooks, ['ran']);
    } finally {
      client.close();
      await driver.close();
    }
  });

  test('the request of a detached response is closed if its handler then '
      'fails', () async {
    var app = Angel();
    var closed = Completer<void>();
    app.get('/fails', (req, res) {
      req.shutdownHooks.add(() {
        if (!closed.isCompleted) closed.complete();
      });
      var io = (res as HttpResponseContext).detach();
      io.close();
      throw StateError('Failed after detaching.');
    });
    var driver = AngelHttp(app, useZone: false);
    var server = await driver.startServer();
    var client = HttpClient();
    try {
      var rq = await client.get('127.0.0.1', server.port, '/fails');
      await (await rq.close()).drain<void>();
      await closed.future.timeout(const Duration(seconds: 3));
    } finally {
      client.close();
      await driver.close();
    }
  });

  group('a buffered response that is detached', () {
    late Angel app;
    late AngelHttp driver;
    late List<String> finalized;
    late Completer<void> closed;

    setUp(() {
      app = Angel();
      finalized = [];
      closed = Completer<void>();
      app.responseFinalizers.add((req, res) {
        finalized.add('${req.uri}');
        res.headers['x-finalized'] = 'yes';
      });
      app.fallback((req, res) {
        res.useBuffer();
        res.write('buffered, not sent');
        return true;
      });
      driver = AngelHttp(app, useZone: false);
    });

    tearDown(() => driver.close());

    /// Detaches the response, and writes it after the handlers have run, as
    /// a WebSocket does; with [error], writes it, then fails with it.
    void detaching(String path, [Object? error]) {
      app.get(path, (req, res) async {
        req.shutdownHooks.add(closed.complete);
        var io = (res as HttpResponseContext).detach();
        if (error != null) {
          io.write('Hey!');
          await io.close();
          throw error;
        }
        Timer(const Duration(milliseconds: 50), () async {
          io.write('Hey!');
          await io.close();
          await req.close();
        });
        return false;
      });
    }

    Future<HttpClientResponse> get(String path) async {
      var server = await driver.startServer();
      var client = HttpClient();
      addTearDown(client.close);
      return (await client.get('127.0.0.1', server.port, path)).close();
    }

    test('is not finalized or written to, once its handler returns', () async {
      detaching('/returns');
      var rs = await get('/returns');
      expect(await rs.transform(utf8.decoder).join(), 'Hey!');
      expect(rs.headers.value('x-finalized'), isNull);
      expect(finalized, isEmpty);
      await closed.future.timeout(const Duration(seconds: 3));
    });

    test('is not finalized or written to, once its handler fails, and its '
        'request is closed', () async {
      detaching('/fails', StateError('Failed after detaching.'));
      var rs = await get('/fails');
      expect(await rs.transform(utf8.decoder).join(), 'Hey!');
      expect(rs.headers.value('x-finalized'), isNull);
      expect(finalized, isEmpty);
      await closed.future.timeout(const Duration(seconds: 3));
    });
  });

  group('a response detached by a handler that then fails', () {
    late Angel app;
    late AngelHttp driver;
    late HttpClient client;

    setUp(() {
      app = Angel();
      driver = AngelHttp(app, useZone: false);
      client = HttpClient();
    });

    tearDown(() async {
      client.close(force: true);
      await driver.close();
    });

    Future<HttpClientResponse> get(String path) async {
      var server = await driver.startServer();
      return (await client.get('127.0.0.1', server.port, path)).close();
    }

    test('is answered with a 500, of nothing sent', () async {
      app.get('/nothing', (req, res) {
        (res as HttpResponseContext).detach();
        throw StateError('Failed before writing.');
      });
      var rs = await get('/nothing').timeout(const Duration(seconds: 3));
      expect(rs.statusCode, 500);
      expect(
        await rs.transform(utf8.decoder).join(),
        '500 Internal Server Error',
      );
    });

    test('is aborted, partly sent', () async {
      app.get('/partial', (req, res) async {
        var io = (res as HttpResponseContext).detach();
        // Chunked, so that a close would end it as if complete.
        io.write('part');
        await io.flush();
        throw StateError('Failed while writing.');
      });
      var rs = await get('/partial').timeout(const Duration(seconds: 3));
      expect(rs.statusCode, 200);
      await expectLater(
        rs.transform(utf8.decoder).join().timeout(const Duration(seconds: 3)),
        throwsA(isA<HttpException>()),
      );
    });

    test('is left as it is, once closed', () async {
      app.get('/closed', (req, res) async {
        var io = (res as HttpResponseContext).detach();
        io.write('done');
        await io.close();
        throw StateError('Failed after closing.');
      });
      var rs = await get('/closed').timeout(const Duration(seconds: 3));
      expect(rs.statusCode, 200);
      expect(await rs.transform(utf8.decoder).join(), 'done');
    });
  });
}
