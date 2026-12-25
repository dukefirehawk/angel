/// Browser WebSocket client library for the Angel framework.
library;

import 'dart:async';
import 'dart:js_interop';

import 'package:angel3_client/angel3_client.dart';
import 'package:http/browser_client.dart' as http;
import 'package:web/web.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:web_socket_channel/html.dart';

import 'base_websocket_client.dart';
export 'angel3_websocket.dart';

final RegExp _straySlashes = RegExp(r'(^/)|(/+$)');

/// Queries an Angel server via WebSockets.
class WebSockets extends BaseWebSocketClient {
  /// Whether [authToken] goes in the URL of the socket, as `?token=`, as it
  /// did before 10.2.0: for a server that checks it as the socket is
  /// upgraded, as `requireAuthentication` before `handleRequest` does, with
  /// `AngelAuth.allowTokenInQuery`. Servers and proxies may log the URL.
  /// It is then not sent in an `authenticate` action too.
  final bool tokenInUrl;

  WebSockets(
    String baseUrl, {
    super.reconnectOnClose,
    super.reconnectInterval,
    super.reconnectTimeout,
    this.tokenInUrl = false,
  }) : super(http.BrowserClient(), baseUrl);

  @override
  Stream<String> authenticateViaPopup(
    String url, {
    String eventName = 'token',
    String? errorMessage,
  }) {
    var ctrl = StreamController<String>();
    var wnd = window.open(url, 'angel_client_auth_popup');
    if (wnd == null) {
      // Blocked by the browser, as one opened by no click of the user.
      ctrl
        ..addError(
          AngelHttpException.notAuthenticated(
            message: errorMessage ?? 'The browser blocked the popup window.',
          ),
        )
        ..close();
      return ctrl.stream;
    }
    Timer? timer;
    late JSFunction listener;

    void done() {
      timer?.cancel();
      window.removeEventListener(eventName, listener);
      ctrl.close();
    }

    // The token, of the event the popup fires on this window.
    listener = ((Event e) {
      if (ctrl.isClosed) return;
      ctrl.add((e as CustomEvent).detail.toString());
      done();
    }).toJS;
    window.addEventListener(eventName, listener);

    timer = Timer.periodic(Duration(milliseconds: 500), (_) {
      if (ctrl.isClosed) return;
      if (wnd.closed) {
        ctrl.addError(
          AngelHttpException.notAuthenticated(
            message: errorMessage ?? 'Authentication via popup window failed.',
          ),
        );
        done();
      }
    });

    return ctrl.stream;
  }

  /// The JWT of the last sign-in over the socket, unless [authToken] has
  /// changed since, or else [jwtOnUpgrade]: a browser cannot send it in a
  /// header, and in the URL it would be logged, unless [tokenInUrl].
  @override
  String? get jwtOnConnect =>
      tokenInUrl ? super.jwtOnConnect : super.jwtOnConnect ?? jwtOnUpgrade;

  @override
  Future<WebSocketChannel> getConnectedWebSocket() {
    var url = websocketUri;
    var token = jwtOnUpgrade;
    if (tokenInUrl && token != null) {
      url = url.replace(
        queryParameters: {...url.queryParameters, 'token': token},
      );
    }
    var socket = WebSocket(url.toString());
    var completer = Completer<WebSocketChannel>();

    socket
      ..onOpen.listen((_) {
        if (!completer.isCompleted) {
          return completer.complete(HtmlWebSocketChannel(socket));
        }
      })
      ..onError.listen((Event e) {
        if (!completer.isCompleted) {
          return completer.completeError(
            e.isA<ErrorEvent>() ? (e as ErrorEvent).message : e,
          );
        }
      });

    return completer.future;
  }

  @override
  Service<Id, Data> service<Id, Data>(
    String path, {
    Type? type,
    AngelDeserializer<Data>? deserializer,
  }) {
    var uri = path.replaceAll(_straySlashes, '');
    return addService<Id, Data>(
      BrowserWebSocketsService<Id, Data>(
        socket,
        this,
        uri,
        type: type,
        deserializer: deserializer,
      ),
    );
  }
}

class BrowserWebSocketsService<Id, Data> extends WebSocketsService<Id, Data> {
  final Type? type;

  BrowserWebSocketsService(
    super.socket,
    WebSockets super.app,
    super.uri, {
    this.type,
    super.deserializer,
  });
}
