/// Command-line WebSocket client library for the Angel framework.
library;

import 'dart:async';
import 'dart:io';

import 'package:angel3_client/angel3_client.dart';
import 'package:http/io_client.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:web_socket_channel/io.dart';

import 'base_websocket_client.dart';

export 'package:angel3_client/angel3_client.dart';

export 'angel3_websocket.dart';

final RegExp _straySlashes = RegExp(r'(^/)|(/+$)');

/// Queries an Angel server via WebSockets.
class WebSockets extends BaseWebSocketClient {
  WebSockets(
    String baseUrl, {
    super.reconnectOnClose,
    super.reconnectInterval,
    super.reconnectTimeout,
  }) : super(http.IOClient(), baseUrl);

  @override
  Stream<String> authenticateViaPopup(
    String url, {
    String eventName = 'token',
  }) {
    throw UnimplementedError(
      'Opening popup windows is not supported in the `dart:io` client.',
    );
  }

  @override
  Future<WebSocketChannel> getConnectedWebSocket() async {
    var jwt = jwtOnUpgrade;
    var socket = await WebSocket.connect(
      websocketUri.toString(),
      headers: jwt == null ? {} : {'Authorization': 'Bearer $jwt'},
    );
    return IOWebSocketChannel(socket);
  }

  @override
  bool isRefusedJwt(Object error) =>
      error is WebSocketException && error.httpStatusCode == 401;

  @override
  Service<Id, Data> service<Id, Data>(
    String path, {
    Type? type,
    AngelDeserializer<Data>? deserializer,
  }) {
    var uri = path.replaceAll(_straySlashes, '');
    return addService<Id, Data>(
      IoWebSocketsService<Id, Data>(
        socket,
        this,
        uri,
        type,
        deserializer: deserializer,
      ),
    );
  }
}

class IoWebSocketsService<Id, Data> extends WebSocketsService<Id, Data> {
  final Type? type;

  IoWebSocketsService(
    super.socket,
    WebSockets super.app,
    super.uri,
    this.type, {
    super.deserializer,
  });
}
