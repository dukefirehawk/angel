part of 'server.dart';

/// Represents a WebSocket session, with the original
/// [RequestContext] and [ResponseContext] attached.
///
/// Its streams are broadcast streams: an event is given to those listening
/// when it comes, and is not kept for those who listen later.
class WebSocketContext {
  /// Use this to listen for events.
  WebSocketEventTable on = WebSocketEventTable();

  /// The underlying [StreamChannel].
  final StreamChannel channel;

  /// The original [RequestContext].
  ///
  /// With `angel3_framework` 10.5.0 or later it stays open until the socket
  /// closes, when it is closed and its `shutdownHooks` run, after
  /// `WebSocketController.onDisconnect` has finished, or
  /// [AngelWebSocket.closeTimeout] has passed, and after the listeners
  /// of [AngelWebSocket.onDisconnection] as far as their first `await`.
  /// Earlier versions close it once the socket is upgraded, after which it
  /// has no headers, cookies or IP address; see [ip].
  final RequestContext request;

  /// The original [ResponseContext].
  final ResponseContext response;

  /// Serializes the events [send] sends, as `json.encode` by default.
  final WebSocketResponseSerializer? serializer;

  final StreamController<WebSocketAction> _onAction =
      StreamController<WebSocketAction>.broadcast();

  final StreamController<void> _onAuthenticated =
      StreamController<void>.broadcast();

  final StreamController<void> _onClose = StreamController<void>.broadcast();

  final StreamController _onData = StreamController.broadcast();

  /// Whether the socket has closed.
  bool _closed = false;

  /// The `authenticate` action being handled, which the actions after it
  /// wait for, so that they run as its user.
  Future<void>? _authenticating;

  /// The work of the listeners of [AngelWebSocket.onDisconnection] that the
  /// request waits for before it is closed, as that of
  /// `WebSocketController.onDisconnect`.
  final List<Future<void>> _disconnecting = [];

  /// Completes once the request is closed, after the socket has: of
  /// [AngelWebSocket.closeClients], which waits for it.
  Future<void>? _requestClosed;

  /// The [AngelWebSocket.handleConnect] of the socket while it runs, before
  /// the socket is handled: nothing listens to it yet, so
  /// [AngelWebSocket.closeClients] closes it and its request itself.
  Future<void>? _connecting;

  /// The user that a handler signed the upgrade request in as, if any, before
  /// [AngelWebSocket.handleRequest]: the socket cannot sign in in its place,
  /// until it was logged out. `null` once the socket has signed in.
  Object? _userBefore;

  /// Closes the socket once the JWT it is signed in with expires.
  Timer? _expiry;

  /// The IP address of the upgrade request, of [AngelWebSocket.handleRequest].
  final String? _ip;

  /// The IP address of the client, as of the upgrade request, which
  /// `angel3_framework` before 10.5.0 closes once it is upgraded, after which
  /// it gives `127.0.0.1`. Of a socket constructed without one, that of
  /// [request].
  String get ip => _ip ?? request.ip;

  /// Fired on any [WebSocketAction];
  Stream<WebSocketAction> get onAction => _onAction.stream;

  /// Fired when the user authenticates.
  Stream<void> get onAuthenticated => _onAuthenticated.stream;

  /// Fired once the underlying [WebSocket] closes.
  Stream<void> get onClose => _onClose.stream;

  /// Fired when any data is sent through [channel].
  Stream get onData => _onData.stream;

  /// [ip] is the IP address of the client, which should be read from
  /// [request] before it is upgraded, as [AngelWebSocket.handleRequest]
  /// does: once it is, [request] has none.
  WebSocketContext(
    this.channel,
    this.request,
    this.response, {
    this.serializer,
    this._ip,
  });

  /// Closes the underlying [StreamChannel], with [closeCode] and
  /// [closeReason] if it is a WebSocket: a code of `1000`, or of `3000` to
  /// `4999`, as others are refused.
  Future close([int? closeCode, String? closeReason]) async {
    var sink = channel.sink;
    // Closing the sink ends the channel's stream at once, without waiting
    // for the client to answer: once the socket is handled, of
    // AngelWebSocket.handleClient, its listener marks it closed then, before
    // the `await` returns, so that nothing is sent to it meanwhile, whose
    // sink would throw. [_markClosed] below is of a socket not handled.
    if (sink is WebSocketSink) {
      await sink.close(closeCode, closeReason);
    } else {
      await sink.close();
    }
    _markClosed();
  }

  /// Fires [onClose], once, and closes the streams of this socket.
  void _markClosed() {
    if (_closed) return;
    _closed = true;
    _expiry?.cancel();
    _onClose.add(null);
    _onAction.close();
    _onAuthenticated.close();
    _onData.close();
    _onClose.close();
    on._close();
  }

  /// Sends an arbitrary [WebSocketEvent];
  void send(String eventName, data) {
    if (_closed) return;
    channel.sink.add(
      (serializer ?? json.encode)(
        WebSocketEvent(eventName: eventName, data: data).toJson(),
      ),
    );
  }

  /// Sends [event], encoded already, unless the socket has closed.
  void _sendEncoded(String event) {
    if (_closed) return;
    channel.sink.add(event);
  }

  /// Sends an error event.
  void sendError(AngelHttpException error) => send(errorEvent, error.toJson());
}

/// The data of the actions of a socket, by event name.
///
/// Only the events of a name listened to are given, and only of data that is
/// a map, or `null`.
class WebSocketEventTable {
  final Map<String, StreamController<Map?>> _handlers = {};

  StreamController<Map?>? _getStreamForEvent(String eventName) =>
      _handlers[eventName] ??= StreamController<Map?>.broadcast();

  /// Whether the stream of [eventName] has a listener.
  bool _hasListener(String eventName) =>
      _handlers[eventName]?.hasListener ?? false;

  /// Gives [data] to the stream of [eventName], if one listens to it.
  void _add(String eventName, Object? data) {
    var controller = _handlers[eventName];
    if (controller != null && !controller.isClosed && data is Map?) {
      controller.add(data);
    }
  }

  void _close() {
    for (var controller in _handlers.values) {
      controller.close();
    }
  }

  /// The data of the actions named [key] that are JSON objects (or `null`);
  /// others are only given to [WebSocketContext.onAction].
  Stream<Map?> operator [](String key) => _getStreamForEvent(key)!.stream;
}
