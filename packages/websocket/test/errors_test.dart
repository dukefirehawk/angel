import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_websocket/base_websocket_client.dart';
import 'package:angel3_websocket/io.dart' as c;
import 'package:angel3_websocket/server.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// A service that fails.
class Failing extends Service<String, dynamic> {
  @override
  Future<List<dynamic>> index([Map<String, dynamic>? params]) async =>
      throw StateError('The disk is full.');
}

/// An HTTP client that tells whether it was closed.
class Closable extends http.BaseClient {
  bool isClosed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      throw UnimplementedError();

  @override
  void close() => isClosed = true;
}

class Client extends BaseWebSocketClient {
  Client(super.client, super.baseUrl);

  @override
  Future<WebSocketChannel> getConnectedWebSocket() =>
      throw UnimplementedError();

  @override
  Stream<String> authenticateViaPopup(String url, {String eventName = ''}) =>
      throw UnimplementedError();
}

void main() {
  late Angel app;
  late AngelHttp server;
  late String url;

  Future<void> start({
    bool sendErrors = false,
    FutureOr<void> Function(AngelWebSocket sockets)? configure,
  }) async {
    app = Angel();
    var sockets = AngelWebSocket(app, sendErrors: sendErrors);
    await configure?.call(sockets);
    await app.configure(sockets.configureServer);
    app.all('/ws', sockets.handleRequest);
    server = AngelHttp(app, useZone: false);
    addTearDown(server.close);
    var http = await server.startServer();
    url = '${http.address.address}:${http.port}/ws';
  }

  /// Sends [message] on a new socket, and gives the event it is answered.
  Future<Map> ask(Object message) async {
    var socket = await WebSocket.connect('ws://$url');
    addTearDown(socket.close);
    socket.add(message is String ? message : json.encode(message));
    var answer = await socket.first.timeout(const Duration(seconds: 3));
    return json.decode(answer as String) as Map;
  }

  for (var sendErrors in [false, true]) {
    test('an error is sent without a stack trace, with sendErrors: '
        '$sendErrors', () async {
      await start(
        sendErrors: sendErrors,
        configure: (_) => app.use('/failing', Failing()),
      );
      var event = await ask({'eventName': 'failing::index', 'params': {}});
      expect(event['eventName'], 'error');
      var data = event['data'] as Map;
      expect(data['status_code'], 500);
      expect(
        data['message'],
        sendErrors ? contains('The disk is full.') : isNot(contains('disk')),
      );
      expect(data['errors'], isEmpty);
      expect('$event', isNot(contains('.dart')));
    });
  }

  test('a message that is not a JSON object is a 400', () async {
    await start();
    for (var message in ['nope', '', '{"eventName":', '[]', '1']) {
      var event = await ask(message);
      expect(event['eventName'], 'error');
      expect(event['data']['status_code'], 400, reason: message);
    }
  });

  test(
    'a JWT of a user that the deserializer has no record of is a 401',
    () async {
      for (var (status, expected) in [(404, 401), (503, 503)]) {
        var auth = AngelAuth<Map<String, dynamic>>(
          jwtKey: 'key',
          serializer: (user) => user['id'] as String,
          deserializer: (id) => throw AngelHttpException(
            statusCode: status,
            message: 'No record.',
          ),
          enforceIp: false,
        );
        await start(configure: (_) => app.configure(auth.configureServer));
        var event = await ask({
          'eventName': 'authenticate',
          'params': {
            'query': {'jwt': AuthToken(userId: 'gone').serialize(auth.hmac)},
          },
        });
        expect(event['eventName'], 'error');
        expect(event['data']['status_code'], expected);
      }
    },
  );

  test('an event that a client cannot deserialize is an error of its stream, '
      'and the ones after it still come', () async {
    var uncaught = <Object>[];
    await runZonedGuarded(() async {
      await start(configure: (_) => app.use('/todos', MapService()));
      var client = c.WebSockets('http://$url', reconnectOnClose: false);
      addTearDown(client.close);
      await client.connect(timeout: const Duration(seconds: 5));
      var service = client.service<String, String?>(
        'todos',
        deserializer: (x) => (x as Map)['title'] as String,
      );
      Future<List<Object?>> events(Stream<Object?> stream, int count) {
        var got = <Object?>[], done = Completer<List<Object?>>();
        void add(Object? event) {
          got.add(event);
          if (got.length == count) done.complete(got);
        }

        stream.listen(add, onError: (Object e) => add(e is TypeError));
        return done.future.timeout(const Duration(seconds: 3));
      }

      var todos = app.findService('todos')!;
      var created = events(service.onCreated, 3);
      await todos.create({'text': 'no title'});
      await todos.create({'title': 'a'});
      await todos.create({'title': 'b'});
      expect(await created, [true, 'a', 'b']);

      var modified = events(service.onModified, 1);
      await todos.modify('0', {'text': 'none'});
      expect(await modified, [true]);
      var updated = events(service.onUpdated, 1);
      await todos.update('0', {'text': 'none'});
      expect(await updated, [true]);
      var read = events(service.onRead, 2);
      await service.read('0');
      await service.read('1');
      expect(await read, [true, 'a']);
      var indexed = events(service.onIndexed, 2);
      await service.index();
      var removed = events(service.onRemoved, 1);
      // As the index may be answered later.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await todos.remove('0');
      expect(await removed, [true]);
      await service.index();
      expect(await indexed, [
        true,
        ['a', 'b'],
      ]);
    }, (e, st) => uncaught.add(e));
    expect(uncaught, isEmpty);
  });

  test('close closes the HTTP client', () async {
    var http = Closable();
    var client = Client(http, 'http://localhost/ws');
    expect(http.isClosed, isFalse);
    await client.close();
    expect(http.isClosed, isTrue);
    await client.close();
  });
}
