import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:angel3_client/angel3_client.dart';
import 'package:angel3_client/base_angel_client.dart';
import 'package:meta/meta.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:web_socket_channel/status.dart' as status;

import 'angel3_websocket.dart';
import 'constants.dart';

final RegExp _straySlashes = RegExp(r'(^/)|(/+$)');

/// An [Angel] client that operates across WebSockets.
///
/// Its streams are broadcast streams: an event is given to those listening
/// when it comes, and is not kept for those who listen later.
abstract class BaseWebSocketClient extends BaseAngelClient {
  Duration? _reconnectInterval;
  WebSocketChannel? _socket;
  final Queue<WebSocketAction> _queue = Queue<WebSocketAction>();
  final List<WebSocketsService> _services = [];

  /// Whether [close] was called, after which the client does not reconnect.
  bool _closed = false;

  /// Whether the client is trying to reconnect, of [_reconnect].
  bool _reconnecting = false;

  /// How many times [logout] has been called, so that [connect] does not
  /// keep a socket whose upgrade request began before one, with the
  /// earlier [authToken], of which the server may have signed it in.
  int _logouts = 0;

  /// The JWT the socket was signed in with, as the server sent it back: a
  /// socket connected again is signed in with it first, as the server's
  /// sign-in was of the old one. [logout] forgets it.
  String? _jwt;

  /// The [authToken] of when [_jwt] was accepted. Once [authToken] changes,
  /// as when the app signs in over HTTP as another user, [_jwt] is of the
  /// earlier sign-in, and is not sent again.
  String? _authTokenOfJwt;

  /// The last JWT the server accepted while [authToken] was
  /// [_authTokenOfJwt], as [_jwt], but kept if it is refused with a 409 or a
  /// 403, as of a socket that its upgrade request signed in: `null` once it is
  /// no longer valid. See [jwtOnUpgrade].
  String? _acceptedJwt;

  /// The user of the last [_acceptedJwt], also once that is forgotten.
  Object? _acceptedUser;

  /// The `authenticate` actions sent on the socket and not known to be
  /// answered yet: the JWT of each, and the [authToken] of when the app sent
  /// it, as [authToken] may have changed once the server answers.
  final List<(Object? jwt, String? authToken)> _signInsSent = [];

  /// The [authToken] of when each queued `authenticate` action was sent.
  final Expando<(String?,)> _authTokenOfAction = Expando();

  /// The JWT a new socket was signed in with, of [jwtOnConnect], until the
  /// server answers: forgotten, with [_jwt], if it refuses it.
  String? _signingInWith;

  /// The last JWT of [jwtOnConnect] that the server refused with a 401, a
  /// 403 or a 409, which is not sent again until a sign-in is accepted.
  String? _refusedJwt;

  final StreamController _onData = StreamController.broadcast();
  final StreamController<WebSocketEvent> _onAllEvents =
      StreamController<WebSocketEvent>.broadcast();
  final StreamController<AngelAuthResult> _onAuthenticated =
      StreamController<AngelAuthResult>.broadcast();
  final StreamController<AngelHttpException> _onError =
      StreamController<AngelHttpException>.broadcast();
  final StreamController<Map<String, WebSocketEvent>> _onServiceEvent =
      StreamController<Map<String, WebSocketEvent>>.broadcast();
  final StreamController<WebSocketChannelException>
  _onWebSocketChannelException =
      StreamController<WebSocketChannelException>.broadcast();

  /// Use this to handle events that are not standard.
  final WebSocketExtraneousEventHandler on = WebSocketExtraneousEventHandler();

  /// Fired on all events.
  Stream<WebSocketEvent> get onAllEvents => _onAllEvents.stream;

  /// Fired whenever a WebSocket is successfully authenticated.
  @override
  Stream<AngelAuthResult> get onAuthenticated => _onAuthenticated.stream;

  /// A broadcast stream of data coming from the [socket].
  ///
  /// Mostly just for internal use.
  Stream get onData => _onData.stream;

  /// Fired on errors.
  Stream<AngelHttpException> get onError => _onError.stream;

  /// Fired whenever an event is fired by a service.
  Stream<Map<String, WebSocketEvent>> get onServiceEvent =>
      _onServiceEvent.stream;

  /// Fired on [WebSocketChannelException]s.
  Stream<WebSocketChannelException> get onWebSocketChannelException =>
      _onWebSocketChannelException.stream;

  /// The [WebSocketChannel] underneath this instance.
  WebSocketChannel? get socket => _socket;

  /// If `true` (default), then the client will automatically try to reconnect to the server
  /// if the socket closes, unless it was closed with [close].
  final bool reconnectOnClose;

  /// The amount of time to wait between reconnect attempts. Default: 10 seconds.
  Duration? get reconnectInterval => _reconnectInterval;

  /// The least time that an attempt to reconnect waits for its socket,
  /// which is closed if it connects later: it waits for [reconnectInterval]
  /// if that is longer. Default: 5 seconds. So that a short interval does not
  /// give up on each socket of a server that takes longer to accept it, as
  /// one that looks up the user of its upgrade request.
  final Duration reconnectTimeout;

  /// The time an attempt to reconnect waits for its socket.
  Duration get _attemptTimeout {
    var interval = reconnectInterval;
    return interval != null && interval > reconnectTimeout
        ? interval
        : reconnectTimeout;
  }

  Uri? _wsUri;

  /// The [Uri] to which a websocket should point.
  Uri get websocketUri => _wsUri ??= _toWsUri(baseUrl);

  static Uri _toWsUri(Uri u) {
    if (u.hasScheme) {
      if (u.scheme == 'http') {
        return u.replace(scheme: 'ws');
      } else if (u.scheme == 'https') {
        return u.replace(scheme: 'wss');
      } else {
        return u;
      }
    } else {
      // Of the page, in a browser.
      return _toWsUri(Uri.base.resolveUri(u));
    }
  }

  BaseWebSocketClient(
    super.client,
    super.baseUrl, {
    this.reconnectOnClose = true,
    Duration? reconnectInterval,
    this.reconnectTimeout = const Duration(seconds: 5),
  }) {
    _reconnectInterval = reconnectInterval ?? Duration(seconds: 10);
  }

  /// Closes the socket, the services and the HTTP client, and does not
  /// reconnect after it.
  @override
  Future close() async {
    if (_closed) return;
    _closed = true;
    client.close();
    on._close();
    for (var service in _services) {
      await service.close();
    }
    await _socket?.sink.close(status.normalClosure);
    _socket = null;
    await _onData.close();
    await _onAllEvents.close();
    await _onAuthenticated.close();
    await _onError.close();
    await _onServiceEvent.close();
    await _onWebSocketChannelException.close();
  }

  /// Connects the WebSocket. [timeout] is optional.
  ///
  /// The actions sent before it is connected are sent once it is. Throws the
  /// error of the connection, or a [TimeoutException] after [timeout]. A
  /// call while another is connecting waits for that connection, up to its
  /// own [timeout]. Once a call times out, that connection is given up on,
  /// and closed if it opens; the calls still waiting make a new one.
  Future<WebSocketChannel?> connect({Duration? timeout}) async {
    var stopwatch = Stopwatch()..start();
    while (true) {
      if (_closed) throw StateError('The client has been closed.');
      // Not a second socket, whose events would come twice.
      var current = _socket;
      if (current != null) return current;
      var attempt = _attempt ??= _startAttempt();
      // Its socket, or [_gaveUp] once a call has timed out waiting for it.
      var outcome = Future.any<Object?>([
        attempt.future,
        attempt.givenUp.then((_) => _gaveUp),
      ]);
      Object? result;
      if (timeout == null) {
        result = await outcome;
      } else {
        var left = timeout - stopwatch.elapsed;
        result = await outcome.timeout(
          left.isNegative ? Duration.zero : left,
          onTimeout: () {
            attempt.giveUp();
            if (identical(_attempt, attempt)) _attempt = null;
            throw TimeoutException(
              'WebSocket connection exceeded timeout of '
              '${timeout.inMilliseconds} ms',
              timeout,
            );
          },
        );
      }
      if (!identical(result, _gaveUp)) return result as WebSocketChannel?;
    }
  }

  /// The connection that [connect] is making, if any.
  _Attempt? _attempt;

  _Attempt _startAttempt() {
    var attempt = _Attempt();
    attempt.future = _connect(attempt).whenComplete(() {
      if (identical(_attempt, attempt)) _attempt = null;
    });
    // Of one given up on, which no call may wait for any more.
    attempt.future.ignore();
    return attempt;
  }

  Future<WebSocketChannel?> _connect(_Attempt attempt) async {
    var logouts = _logouts;
    var jwtSent = jwtOnUpgrade;
    WebSocketChannel socket;
    try {
      socket = await getConnectedWebSocket();
    } catch (e) {
      // Not of a server that cannot be reached, which may accept it later.
      if (jwtSent != null && (isRefusedJwt(e) || _hasExpired(jwtSent))) {
        _forgetAccepted(jwtSent);
      }
      rethrow;
    }

    if (attempt.isGivenUp) {
      // Of a call that timed out: the next makes a new one.
      await socket.sink.close(status.normalClosure);
      throw TimeoutException('The WebSocket connection was given up on.');
    }
    if (_closed) {
      await socket.sink.close(status.normalClosure);
      throw StateError('The client has been closed.');
    }
    if (logouts != _logouts) {
      // Again, signed out, unless another connection has been made since.
      await socket.sink.close(status.normalClosure);
      return _connect(attempt);
    }

    _socket = socket;
    _signingInWith = null;
    _signInsSent.clear();
    listen();
    // Signed in before the actions queued meanwhile, unless one of them
    // signs in itself. Its answer is the first error or `authenticated` of
    // the socket, as the server holds the actions after it.
    var jwt = jwtOnConnect;
    if (jwt != null &&
        jwt.isNotEmpty &&
        jwt != _refusedJwt &&
        !_queue.any((a) => a.eventName == authenticateAction)) {
      _signingInWith = jwt;
      _send(socket, _authenticateAction(jwt));
    }
    while (_queue.isNotEmpty) {
      _send(socket, _queue.removeFirst());
    }
    return socket;
  }

  /// The JWT that a new socket is signed in with, before the actions queued
  /// meanwhile: by default, that of the last sign-in the server accepted, if
  /// any, unless [authToken] has changed since.
  @protected
  String? get jwtOnConnect {
    if (authToken != _authTokenOfJwt) return null;
    var jwt = _jwt;
    // Not one that has expired, if [authToken] signs the same user in.
    if (jwt != null && _hasExpired(jwt) && _authTokenOfSameUser != null) {
      return null;
    }
    return jwt;
  }

  /// [authToken], if it is of the user of the last sign-in the server accepted,
  /// which was since it was set, and has not expired.
  String? get _authTokenOfSameUser {
    var token = authToken;
    if (token == null || token.isEmpty || token != _authTokenOfJwt) return null;
    var user = _claimsOf(token)['sub'];
    return user != null && user == _acceptedUser && !_hasExpired(token)
        ? token
        : null;
  }

  /// The JWT that the upgrade request of a new socket is sent with, if the
  /// client can: [authToken], or, once the server has accepted a sign-in
  /// since that was set, the JWT of that, which may be of another user.
  ///
  /// Once that JWT has expired, or the server refuses it, it is
  /// [authToken] again if that is of the same user, or else `null`, until
  /// [authToken] changes: the client connects signed out, and never as an
  /// earlier user.
  @protected
  String? get jwtOnUpgrade {
    var token = authToken;
    if (token == null || token.isEmpty) return null;
    if (token != _authTokenOfJwt) return token;
    if (_acceptedJwt case var jwt? when !_hasExpired(jwt)) return jwt;
    return _authTokenOfSameUser;
  }

  /// Whether [error], of [getConnectedWebSocket], says that the server refused
  /// the JWT of the upgrade request, with a `401`: `false` by default, as of a
  /// browser, which does not tell. An expired JWT is forgotten in any case.
  @protected
  bool isRefusedJwt(Object error) => false;

  void _forgetAccepted(String jwt) {
    if (_acceptedJwt == jwt) _acceptedJwt = null;
    if (_jwt == jwt) _jwt = null;
  }

  /// The claims of [jwt], not verified, or none if it cannot be read.
  static Map _claimsOf(String jwt) {
    try {
      var payload = base64Url.normalize(jwt.split('.')[1]);
      var claims = json.decode(utf8.decode(base64Url.decode(payload)));
      return claims is Map ? claims : const {};
    } on FormatException {
      return const {};
    } on RangeError {
      return const {};
    }
  }

  static bool _hasExpired(String jwt) {
    var exp = _claimsOf(jwt)['exp'];
    return exp is num && exp * 1000 <= DateTime.now().millisecondsSinceEpoch;
  }

  /// Sends [action] on [socket], and keeps the [authToken] of an
  /// `authenticate`, for its answer.
  void _send(WebSocketChannel socket, WebSocketAction action) {
    if (action.eventName == authenticateAction) {
      var query = action.params['query'];
      _signInsSent.add((
        query is Map ? query['jwt'] : null,
        (_authTokenOfAction[action] ?? (authToken,)).$1,
      ));
    }
    socket.sink.add(serialize(action));
  }

  /// The [authToken] of when the sign-in was sent that the server accepted
  /// with [token], and forgets it, and those before it, which were answered
  /// earlier: the last of the same JWT, as one before it may have been refused,
  /// or else of the same user, as the server may send another back.
  String? _authTokenOfAccepted(String token) {
    var user = _claimsOf(token)['sub'];
    // Answered already, by an earlier answer of the same JWT.
    if (_signInsSent.isEmpty) {
      return user != null && user == _acceptedUser
          ? _authTokenOfJwt
          : authToken;
    }
    var i = _signInsSent.lastIndexWhere((sent) => sent.$1 == token);
    if (i < 0) {
      i = _signInsSent.lastIndexWhere((sent) {
        var jwt = sent.$1;
        return user != null && jwt is String && _claimsOf(jwt)['sub'] == user;
      });
    }
    // Of a server that names the user otherwise: the first.
    if (i < 0) i = 0;
    var sentWith = _signInsSent[i].$2;
    _signInsSent.removeRange(0, i + 1);
    return sentWith;
  }

  /// Forgets the JWT of the socket, and closes it, as the server cannot sign
  /// it out: the client then connects again, signed out, without waiting for
  /// it, also if [reconnectOnClose] is `false`, as it closed the socket
  /// itself. If that fails, it tries again every [reconnectInterval] if
  /// [reconnectOnClose], or else at the next [connect]. A connection
  /// under way, as of a reconnection, whose upgrade request had the earlier
  /// [authToken], is closed once it opens, and made again.
  @override
  Future<void> logout() async {
    _logouts++;
    await super.logout();
    _jwt = null;
    _acceptedJwt = null;
    _authTokenOfJwt = null;
    _signingInWith = null;
    _queue.removeWhere((a) => a.eventName == authenticateAction);
    var socket = _socket;
    if (socket == null) return;
    // Not reconnected by [listen], after the interval: at once. Neither the
    // close nor the new connection is waited for, as the server may be slow
    // or unreachable.
    _socket = null;
    unawaited(socket.sink.close(status.normalClosure).catchError((_) {}));
    if (!_closed) {
      unawaited(
        connect(timeout: _attemptTimeout).then<void>(
          (_) {},
          onError: (_) {
            if (reconnectOnClose) _reconnect();
          },
        ),
      );
    }
  }

  /// Tries to connect again, one attempt at a time, every
  /// [reconnectInterval], each waiting for its socket as [reconnectTimeout]
  /// says, until it connects or the client is closed.
  Future<void> _reconnect() async {
    if (_reconnecting) return;
    _reconnecting = true;
    try {
      while (!_closed && _socket == null) {
        await Future.delayed(reconnectInterval!);
        if (_closed) return;
        try {
          await connect(timeout: _attemptTimeout);
        } catch (_) {
          // Again, after the interval.
        }
      }
    } finally {
      _reconnecting = false;
    }
  }

  /// Returns a new [WebSocketChannel], ready to be listened on.
  ///
  /// This should be overriden by child classes, **NOT** [connect].
  Future<WebSocketChannel> getConnectedWebSocket();

  /// Keeps [service], which [close] closes, as a [Service] of [Id] and
  /// [Data].
  ///
  /// Throws an [ArgumentError] if [Data] is not nullable: the methods of a
  /// [WebSocketsService] return `null`, as their results come as events.
  @protected
  Service<Id, Data> addService<Id, Data>(WebSocketsService service) {
    if (service is! Service<Id, Data>) {
      throw ArgumentError(
        'The data of a WebSocket service is given as events, and its methods '
        'return null, so its type must be nullable: use '
        'service<$Id, $Data?>(...), not service<$Id, $Data>(...).',
      );
    }
    _services.add(service);
    return service as Service<Id, Data>;
  }

  @override
  Service<Id, Data> service<Id, Data>(
    String path, {
    Type? type,
    AngelDeserializer<Data>? deserializer,
  }) {
    var uri = path.toString().replaceAll(_straySlashes, '');
    return addService<Id, Data>(
      WebSocketsService<Id, Data>(
        socket,
        this,
        uri,
        deserializer: deserializer,
      ),
    );
  }

  /// Starts listening for data.
  void listen() {
    var socket = _socket;
    if (socket == null) return;

    // Forgets the socket, once it has closed, and connects again, unless
    // the client has left it, as on logout.
    void gone() {
      if (!identical(_socket, socket)) return;
      _socket = null;
      if (reconnectOnClose == true && !_closed) _reconnect();
    }

    socket.stream.listen(
      (data) {
        if (_closed) return;
        _onData.add(data);

        if (data is String) {
          Object? jsons;
          try {
            jsons = json.decode(data);
          } on FormatException {
            // Not an event.
            return;
          }

          if (jsons is Map) {
            var event = WebSocketEvent.fromJson(jsons);
            var name = event.eventName;

            if (name != null && name.isNotEmpty) {
              _onAllEvents.add(event);
              on._add(name, event);
            }

            // Of the socket of the client, not of one it has left, as on
            // logout, whose answers are not of its sign-in.
            var current = identical(_socket, socket);
            if (name == errorEvent) {
              var data = event.data;
              var error = AngelHttpException.fromMap(
                data is Map ? data : const {},
              );
              // The first error after the sign-in of a new socket is taken
              // as its answer, even one sent before it, as by the app's
              // onConnect, as nothing tells them apart. A 401 is of a JWT
              // that is no longer valid, as one that has expired, a 403 of a
              // server that does not sign sockets in, and a 409 of a socket
              // that the server signed in otherwise, as of its upgrade
              // request: not sent again. Of another, as a 500 of a user that
              // could not be found, it is kept.
              var jwt = _signingInWith;
              if (current && jwt != null) {
                _signingInWith = null;
                if (error.statusCode case 401 || 403 || 409) {
                  _refusedJwt = jwt;
                  if (_jwt == jwt) _jwt = null;
                  if (error.statusCode == 401) {
                    _forgetAccepted(jwt);
                    // As of a clock that differs from that of the server.
                    var token = _authTokenOfSameUser;
                    if (token != null && token != jwt) {
                      _signingInWith = token;
                      _send(socket, _authenticateAction(token));
                    }
                  }
                }
              }
              _onError.add(error);
            } else if (name == authenticatedEvent) {
              var authResult = AngelAuthResult.fromMap(event.data as Map?);
              if (current) {
                _signingInWith = null;
                _refusedJwt = null;
                // Of the sign-in accepted, for a reconnection.
                if (authResult.token case var token?) {
                  _jwt = token;
                  _acceptedJwt = token;
                  _authTokenOfJwt = _authTokenOfAccepted(token);
                  _acceptedUser = _claimsOf(token)['sub'];
                }
              }
              _onAuthenticated.add(authResult);
            } else if (name != null && name.isNotEmpty) {
              var split = name
                  .split('::')
                  .where((str) => str.isNotEmpty)
                  .toList();

              if (split.length >= 2) {
                var serviceName = split[0], eventName = split[1];
                // A new event, as [event] has gone to the other streams.
                _onServiceEvent.add({
                  serviceName: WebSocketEvent(
                    eventName: eventName,
                    data: event.data,
                  ),
                });
              }
            }
          }
        }
      },
      // An error ends the socket, as it cancels the subscription, without
      // [onDone]: fired on [onWebSocketChannelException], and the socket
      // is closed and left, as on its close.
      onError: (Object e, StackTrace st) {
        if (!_closed) {
          _onWebSocketChannelException.add(
            e is WebSocketChannelException
                ? e
                : WebSocketChannelException.from(e),
          );
        }
        socket.sink.close().catchError((_) {});
        gone();
      },
      cancelOnError: true,
      onDone: gone,
    );
  }

  /// Serializes data to JSON.
  dynamic serialize(dynamic x) => json.encode(x);

  /// Sends the given [action] on the [socket], or once it is connected.
  void sendAction(WebSocketAction action) {
    var socket = _socket;
    if (socket == null) {
      if (action.eventName == authenticateAction) {
        _authTokenOfAction[action] = (authToken,);
      }
      _queue.addLast(action);
    } else {
      _send(socket, action);
    }
  }

  /// Attempts to authenticate a WebSocket, using a valid JWT.
  ///
  /// Once the server accepts it, the socket is signed in again with the JWT
  /// it sends back whenever the client reconnects, until [logout]. One it
  /// refuses is not kept.
  void authenticateViaJwt(String? jwt) {
    sendAction(_authenticateAction(jwt));
  }

  WebSocketAction _authenticateAction(String? jwt) => WebSocketAction(
    eventName: authenticateAction,
    params: {
      'query': {'jwt': jwt},
    },
  );
}

/// A [Service] that asynchronously interacts with the server.
///
/// Its streams are broadcast streams, as those of [BaseWebSocketClient].
class WebSocketsService<Id, Data> extends Service<Id, Data?> {
  /// The [BaseWebSocketClient] that spawned this service.
  @override
  final BaseWebSocketClient app;

  /// Used to deserialize JSON into typed data.
  final AngelDeserializer<Data>? deserializer;

  /// The [WebSocketChannel] to listen to, and send data across.
  final WebSocketChannel? socket;

  /// The service path to listen to.
  final String path;

  final StreamController<WebSocketEvent> _onAllEvents =
      StreamController<WebSocketEvent>.broadcast();
  final StreamController<List<Data?>> _onIndexed = StreamController.broadcast();
  final StreamController<Data?> _onRead = StreamController<Data?>.broadcast();
  final StreamController<Data?> _onCreated =
      StreamController<Data?>.broadcast();
  final StreamController<Data?> _onModified =
      StreamController<Data?>.broadcast();
  final StreamController<Data?> _onUpdated =
      StreamController<Data?>.broadcast();
  final StreamController<Data?> _onRemoved =
      StreamController<Data?>.broadcast();

  StreamSubscription<Map<String, WebSocketEvent>>? _subscription;

  /// Fired on all events.
  Stream<WebSocketEvent> get onAllEvents => _onAllEvents.stream;

  /// Fired on `index` events.
  @override
  Stream<List<Data?>> get onIndexed => _onIndexed.stream;

  /// Fired on `read` events.
  @override
  Stream<Data?> get onRead => _onRead.stream;

  /// Fired on `created` events.
  @override
  Stream<Data?> get onCreated => _onCreated.stream;

  /// Fired on `modified` events.
  @override
  Stream<Data?> get onModified => _onModified.stream;

  /// Fired on `updated` events.
  @override
  Stream<Data?> get onUpdated => _onUpdated.stream;

  /// Fired on `removed` events.
  @override
  Stream<Data?> get onRemoved => _onRemoved.stream;

  WebSocketsService(this.socket, this.app, this.path, {this.deserializer}) {
    listen();
  }

  /// Stops listening for the events of the service, and closes its streams.
  @override
  Future close() async {
    await _subscription?.cancel();
    _subscription = null;
    await _onAllEvents.close();
    await _onCreated.close();
    await _onIndexed.close();
    await _onModified.close();
    await _onRead.close();
    await _onRemoved.close();
    await _onUpdated.close();
  }

  /// Serializes an [action] to be sent over a WebSocket.
  dynamic serialize(WebSocketAction action) => json.encode(action);

  /// Deserializes data from a [WebSocketEvent].
  Data? deserialize(dynamic x) {
    return deserializer != null ? deserializer!(x) : x;
  }

  /// Deserializes the contents of an [event].
  WebSocketEvent<Data> transformEvent(WebSocketEvent event) {
    return WebSocketEvent(
      eventName: event.eventName,
      data: deserialize(event.data),
    );
  }

  /// Starts listening for events.
  void listen() {
    _subscription ??= app.onServiceEvent.listen((map) {
      if (map.containsKey(path)) {
        var event = map[path]!;

        _onAllEvents.add(event);

        if (event.eventName == indexedEvent) {
          _emit(_onIndexed, () {
            var d = event.data;
            return d is Iterable ? d.map(deserialize).toList() : null;
          }, orNull: false);
          return;
        }

        var stream = switch (event.eventName) {
          readEvent => _onRead,
          createdEvent => _onCreated,
          modifiedEvent => _onModified,
          updatedEvent => _onUpdated,
          removedEvent => _onRemoved,
          _ => null,
        };
        if (stream != null) _emit(stream, () => transformEvent(event).data);
      }
    });
  }

  /// Adds what [read] gives to [stream], or, as the services of the REST
  /// clients do, the error it throws, as of a [deserializer] that cannot read
  /// what the server sent: the app could not catch it otherwise.
  static void _emit<T>(
    StreamController<T> stream,
    T? Function() read, {
    bool orNull = true,
  }) {
    T? value;
    try {
      value = read();
    } catch (e, st) {
      stream.addError(e, st);
      return;
    }
    if (value != null || orNull) stream.add(value as T);
  }

  /// Sends the given [action] on the [socket].
  void send(WebSocketAction action) {
    app.sendAction(action);
  }

  @override
  Future<List<Data>?> index([Map<String, dynamic>? params]) async {
    app.sendAction(
      WebSocketAction(eventName: '$path::$indexAction', params: params ?? {}),
    );
    return null;
  }

  @override
  Future<Data?> read(id, [Map<String, dynamic>? params]) async {
    app.sendAction(
      WebSocketAction(
        eventName: '$path::$readAction',
        id: id.toString(),
        params: params ?? {},
      ),
    );
    return null;
  }

  @override
  Future<Data?> create(data, [Map<String, dynamic>? params]) async {
    app.sendAction(
      WebSocketAction(
        eventName: '$path::$createAction',
        data: data,
        params: params ?? {},
      ),
    );
    return null;
  }

  @override
  Future<Data?> modify(id, data, [Map<String, dynamic>? params]) async {
    app.sendAction(
      WebSocketAction(
        eventName: '$path::$modifyAction',
        id: id.toString(),
        data: data,
        params: params ?? {},
      ),
    );
    return null;
  }

  @override
  Future<Data?> update(id, data, [Map<String, dynamic>? params]) async {
    app.sendAction(
      WebSocketAction(
        eventName: '$path::$updateAction',
        id: id.toString(),
        data: data,
        params: params ?? {},
      ),
    );
    return null;
  }

  @override
  Future<Data?> remove(id, [Map<String, dynamic>? params]) async {
    app.sendAction(
      WebSocketAction(
        eventName: '$path::$removeAction',
        id: id.toString(),
        params: params ?? {},
      ),
    );
    return null;
  }
}

/// Contains a dynamic Map of [WebSocketEvent] streams.
///
/// Only the events of a name listened to are given.
class WebSocketExtraneousEventHandler {
  final Map<String?, StreamController<WebSocketEvent>> _events = {};

  /// Gives [event] to the stream of [name], if one listens to it.
  void _add(String name, WebSocketEvent event) {
    var controller = _events[name];
    if (controller != null && !controller.isClosed) controller.add(event);
  }

  Stream<WebSocketEvent> operator [](String index) =>
      (_events[index] ??= StreamController<WebSocketEvent>.broadcast()).stream;

  void _close() {
    for (var s in _events.values) {
      s.close();
    }
  }
}

/// What [BaseWebSocketClient.connect] gives a call waiting for a
/// connection that another call has given up on.
final Object _gaveUp = Object();

/// A connection that [BaseWebSocketClient.connect] is making.
class _Attempt {
  final Completer<void> _givenUp = Completer<void>();

  late final Future<WebSocketChannel?> future;

  /// Completes once a call waiting for it times out, after which its socket
  /// is closed once it opens.
  Future<void> get givenUp => _givenUp.future;

  /// Whether a call has given up on it.
  bool get isGivenUp => _givenUp.isCompleted;

  /// Gives up on this connection.
  void giveUp() {
    if (!_givenUp.isCompleted) _givenUp.complete();
  }
}
