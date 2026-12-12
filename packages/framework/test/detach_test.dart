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
}
