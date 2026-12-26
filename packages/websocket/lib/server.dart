/// Server-side support for WebSockets.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_container/angel3_container.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_framework/http2.dart';
import 'package:belatuk_merge_map/belatuk_merge_map.dart';
import 'package:logging/logging.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/status.dart' as status;
import 'package:web_socket_channel/web_socket_channel.dart' show WebSocketSink;

import 'angel3_websocket.dart';
import 'constants.dart';
export 'angel3_websocket.dart';

part 'websocket_context.dart';

part 'websocket_controller.dart';

typedef WebSocketResponseSerializer = String Function(dynamic data);

/// Broadcasts events from [HookedService]s, and handles incoming [WebSocketAction]s.
class AngelWebSocket {
  final List<WebSocketContext> _clients = <WebSocketContext>[];
  final List<String> _servicesAlreadyWired = [];

  // Broadcast, so that what no one listens to is not kept.
  final StreamController<WebSocketAction> _onAction =
      StreamController<WebSocketAction>.broadcast();
  final StreamController _onData = StreamController.broadcast();
  final StreamController<WebSocketContext> _onConnection =
      StreamController<WebSocketContext>.broadcast();
  final StreamController<WebSocketContext> _onDisconnect =
      StreamController<WebSocketContext>.broadcast();

  final Angel app;

  /// If this is not `true`, then all client-side service parameters will be
  /// discarded, other than `params['query']`.
  final bool allowClientParams;

  /// An optional whitelist of allowed client origins, or [:null:].
  ///
  /// A connection from another origin is refused before it is upgraded, with
  /// a `403 Forbidden`.
  final List<String> allowedOrigins;

  /// An optional whitelist of allowed client protocols, or [:null:].
  ///
  /// A connection that asks only for other protocols is refused before it is
  /// upgraded, with a `400 Bad Request`; of those it asks for, the first that
  /// is allowed is used.
  final List<String> allowedProtocols;

  /// How long the app's shutdown waits for each client to answer the close
  /// of its socket. Default: 5 seconds.
  final Duration closeTimeout;

  /// If `true`, then clients can authenticate their WebSockets by sending a valid JWT.
  final bool allowAuth;

  /// If `true`, clients are sent the message of an error that is not an
  /// [AngelHttpException], and otherwise only that there was one. Its stack
  /// trace is logged, and never sent.
  final bool sendErrors;

  /// A list of clients currently connected to this server via WebSockets.
  List<WebSocketContext> get clients => List.unmodifiable(_clients);

  /// Services that have already been hooked to fire socket events.
  List<String> get servicesAlreadyWired =>
      List.unmodifiable(_servicesAlreadyWired);

  Logger get _log => app.logger;

  /// Used to notify other nodes of an event's firing. Good for scaled applications.
  ///
  /// An event with a filter is not given to it: the filter, a function of
  /// the service event, cannot go with it, and the other nodes would send
  /// the event to all of their sockets. Their clients miss it.
  final StreamChannel<WebSocketEvent>? synchronizationChannel;

  /// Whether the app's shutdown has closed [synchronizationChannel], after
  /// which events are not given to it, as its sink throws.
  bool _synchronizationClosed = false;

  /// Fired on any [WebSocketAction], to those listening when it comes.
  Stream<WebSocketAction> get onAction => _onAction.stream;

  /// Fired whenever a WebSocket sends data, to those listening when it comes.
  Stream get onData => _onData.stream;

  /// Fired on incoming connections.
  Stream<WebSocketContext> get onConnection => _onConnection.stream;

  /// Fired when a user disconnects.
  Stream<WebSocketContext> get onDisconnection => _onDisconnect.stream;

  /// Serializes data to WebSockets.
  WebSocketResponseSerializer? serializer;

  /// Deserializes data from WebSockets.
  Function? deserializer;

  AngelWebSocket(
    this.app, {
    this.sendErrors = false,
    this.allowClientParams = false,
    this.allowAuth = true,
    this.synchronizationChannel,
    this.serializer,
    this.deserializer,
    this.allowedOrigins = const [],
    this.allowedProtocols = const [],
    this.closeTimeout = const Duration(seconds: 5),
  }) {
    serializer ??= json.encode;
    deserializer ??= (params) => params;
  }

  /// The hook of [hookupService], that broadcasts the events of the
  /// service at [path].
  ///
  /// Its filters are the `ws:filter` of the `configuration` of [service], the
  /// [HookedService] it is wired to, as `app.use` returns it; that of the
  /// inner service, which the events name; and that of the `params` of the
  /// call. A socket is sent the event only if each allows it.
  FutureOr<dynamic> Function(HookedServiceEvent<dynamic, dynamic, Service> e)
  serviceHook(String path, [HookedService? service]) {
    return (HookedServiceEvent e) async {
      if (e.params['broadcast'] == false) return;

      var event = await transformEvent(e);
      event.eventName = '$path::${event.eventName}';

      // Those of both services, as either may hold an owner check, and
      // that of the call: a socket is sent the event only if each allows
      // it. None if there is none, so that the event is given to the other
      // nodes, which [batchEvent] does not do of a filtered one.
      var outer = service?.configuration['ws:filter'];
      var inner = e.service.configuration['ws:filter'];
      var filters = [
        ?outer,
        if (!identical(inner, outer)) ?inner,
        ?e.params['ws:filter'],
      ];

      // That of the call of a socket's action, if it is: then sent to every
      // socket, as to that one, whatever [batchEvent] does, as of a
      // subclass that batches events, if it has no filter.
      var call = _Call.current;
      if (call != null && call.isOf(e)) {
        call.event = event;
        if (filters.isEmpty) call.sent = true;
      }
      await batchEvent(
        event,
        filter: filters.isEmpty
            ? null
            : (WebSocketContext socket) async {
                for (var filter in filters) {
                  if (await filter(e, socket) != true) return false;
                }
                return true;
              },
      );
    };
  }

  /// Slates an event to be dispatched.
  ///
  /// An event that [serializer] cannot encode, as one of a `DateTime`, which
  /// `json.encode` does not, is logged and not sent, nor given to
  /// [synchronizationChannel]: the call whose event it is has succeeded.
  ///
  /// An event with a [filter] is sent only to the sockets of this node, and
  /// not given to [synchronizationChannel], as the filter cannot go with it.
  Future<void> batchEvent(
    WebSocketEvent event, {
    Function(WebSocketContext socket)? filter,
    bool notify = true,
  }) async {
    // Once, rather than for each socket, and whether or not any is
    // connected, so that an event that cannot be encoded fails alike.
    String encoded;
    try {
      encoded = (serializer ?? json.encode)(event.toJson());
    } catch (e, st) {
      _log.warning(
        'The event "${event.eventName}" could not be serialized, so it is not '
        'sent to any socket',
        e,
        st,
      );
      return;
    }

    // Default implementation will just immediately fire events. Of a copy of
    // the clients, as one may disconnect while a filter runs.
    for (var client in List.of(_clients)) {
      dynamic result = true;
      if (filter != null) {
        // Not sent to the socket of a filter that fails, as one that reads
        // the user of a socket that has none: the call whose event it is
        // has succeeded, and the other sockets are still sent it.
        try {
          result = await filter(client);
        } catch (e, st) {
          _log.warning(
            'The filter of "${event.eventName}" failed, so it is not sent to '
            'a socket',
            e,
            st,
          );
          continue;
        }
      }
      if (result == true && !client._closed) {
        client.channel.sink.add(encoded);
        _Call.current?.sentTo(client, event);
      }
    }

    if (synchronizationChannel != null &&
        notify != false &&
        !_synchronizationClosed) {
      if (filter == null) {
        synchronizationChannel!.sink.add(event);
      } else {
        _log.fine(
          'The event "${event.eventName}" is filtered, so it is not given to '
          'the other nodes',
        );
      }
    }
  }

  /// Returns a list of events yet to be sent.
  Future<List<WebSocketEvent>> getBatchedEvents() async => [];

  /// Responds to an incoming action on a WebSocket.
  ///
  /// Returns the event of a `create`, `modify`, `update` or `remove`, which
  /// [handleData] sends to the socket, unless the service broadcasts it, as
  /// a [HookedService] wired by [hookupService] does.
  Future handleAction(WebSocketAction action, WebSocketContext socket) async {
    var split = action.eventName!.split('::');

    if (split.length < 2) {
      socket.sendError(AngelHttpException.badRequest());
      return null;
    }

    var service = app.findService(split[0]);

    if (service == null) {
      socket.sendError(
        AngelHttpException.notFound(
          message: 'No service "${split[0]}" exists.',
        ),
      );
      return null;
    }

    var actionName = split[1];

    if (allowClientParams != true) {
      if (action.params['query'] is Map) {
        action.params = {'query': action.params['query']};
      } else {
        action.params = {};
      }
    }

    var params = mergeMap<String, dynamic>([
      (((deserializer ?? (params) => params)(action.params))
          as Map<String, dynamic>),
      {
        'provider': Providers.websocket,
        '__requestctx': socket.request,
        '__responsectx': socket.response,
      },
    ]);

    try {
      var method = switch (actionName) {
        indexAction => 'index',
        readAction => 'read',
        createAction => 'create',
        modifyAction => 'modify',
        updateAction => 'update',
        removeAction => 'remove',
        _ => null,
      };
      if (method != null) {
        await _guard(_guardsOf(service, method), socket, action);
      }
      // The event of this call, of which [serviceHook] tells [handleData]
      // whether it was sent to the socket: not that of another call made by
      // a hook.
      _Call.current?.expect(service, switch (actionName) {
        createAction => HookedServiceEvent.created,
        modifyAction => HookedServiceEvent.modified,
        updateAction => HookedServiceEvent.updated,
        removeAction => HookedServiceEvent.removed,
        _ => null,
      });

      if (actionName == indexAction) {
        socket.send('${split[0]}::$indexedEvent', await service.index(params));
        return null;
      } else if (actionName == readAction) {
        socket.send(
          '${split[0]}::$readEvent',
          await service.read(action.id, params),
        );
        return null;
      } else if (actionName == createAction) {
        return WebSocketEvent(
          eventName: '${split[0]}::$createdEvent',
          data: await service.create(action.data, params),
        );
      } else if (actionName == modifyAction) {
        return WebSocketEvent(
          eventName: '${split[0]}::$modifiedEvent',
          data: await service.modify(action.id, action.data, params),
        );
      } else if (actionName == updateAction) {
        return WebSocketEvent(
          eventName: '${split[0]}::$updatedEvent',
          data: await service.update(action.id, action.data, params),
        );
      } else if (actionName == removeAction) {
        return WebSocketEvent(
          eventName: '${split[0]}::$removedEvent',
          data: await service.remove(action.id, params),
        );
      } else {
        socket.sendError(
          AngelHttpException.methodNotAllowed(
            message: 'Method Not Allowed: $actionName',
          ),
        );
        return null;
      }
    } catch (e, st) {
      _log.severe('Failed to handle the action "${action.eventName}"');
      catchError(e, st, socket);
    }
  }

  /// The handlers of the annotations of each service, by its methods.
  final Expando<Map<String, List<RequestHandler>>> _serviceGuards = Expando(
    'serviceGuards',
  );

  /// The handlers of the annotations that guard [method] of [service], as they
  /// do its routes, read once.
  List<RequestHandler> _guardsOf(Service service, String method) {
    var reflector = app.container.reflector;
    return (_serviceGuards[service] ??= {})[method] ??= [
      ...Service.annotationHandlers(service, reflector),
      ...Service.annotationHandlers(service, reflector, method: method),
    ];
  }

  /// Runs [guards], in turn, for [action] of [socket], and throws if one
  /// refuses it: what it throws, or a `403` if it does not return `true`, as
  /// the request of a route would stop there.
  ///
  /// They run in a scope of the socket's container (see
  /// `Container.runScoped`), which has [action] as its [WebSocketAction]:
  /// what they register in it is of this action only, so that they can do
  /// so for each, and the handler of the action, which runs outside it, does
  /// not see it. What the handler registers stays, for the socket's later
  /// actions.
  Future<void> _guard(
    List<RequestHandler> guards,
    WebSocketContext socket,
    WebSocketAction action,
  ) async {
    if (guards.isEmpty) return;
    var container = socket.request.container;
    Future<void> run() async {
      container?.registerSingleton<WebSocketAction>(action);
      for (var guard in guards) {
        // The socket's response is detached already, so a result is not
        // sent.
        var result = await app.getHandlerResult(
          guard,
          socket.request,
          socket.response,
        );
        if (result != true) throw AngelHttpException.forbidden();
      }
    }

    await (container == null ? run() : container.runScoped(run));
  }

  /// Authenticates a [WebSocketContext].
  ///
  /// The JWT is refused, as by `AngelAuth` over HTTP, if its signature is
  /// wrong, if it has expired, if `AngelAuth.enforceIp` and it was issued to
  /// another IP address, or if it names no user: with a `401`, so that the
  /// client signs in again.
  Future handleAuth(WebSocketAction action, WebSocketContext socket) async {
    if (allowAuth == false) {
      socket.sendError(
        AngelHttpException.forbidden(
          message: 'Authentication over WebSockets is disabled.',
        ),
      );
      return;
    }
    if (socket.request.container?.has<AngelAuth>() != true) {
      // Not a 500: it fails the same way each time, which a client does not
      // try again.
      socket.sendError(
        AngelHttpException.forbidden(
          message:
              'Authentication over WebSockets is not set up: the app has no '
              'AngelAuth.',
        ),
      );
      return;
    }
    if (action.eventName == authenticateAction &&
        action.params['query'] is Map &&
        action.params['query']['jwt'] is String) {
      try {
        var auth = socket.request.container!.make<AngelAuth>();
        var jwt = action.params['query']['jwt'] as String;
        // Of the IP address of the upgrade request, as the socket's request
        // has none once it is upgraded.
        var (token, user) = await _verify(auth, jwt, socket.ip);
        // Closed meanwhile: its streams are closed, and no one is told.
        if (socket._closed) return;

        // A socket that has a user already, as of an earlier authenticate,
        // or of the JWT of its upgrade request, can sign in again as the same
        // user, as with a refreshed JWT, which replaces its token and user,
        // as that of roles that have changed; not as another. One that a
        // handler signed in before it was upgraded, as by a session, keeps
        // that user: it must reconnect.
        var current = await _userIdOf(socket, auth);
        if (socket._closed) return;
        // Before the user is registered, so that one that cannot be encoded
        // does not fail a sign-in that has been made.
        var authenticated = _authenticatedEvent(auth, token, user);
        if (current != null) {
          if (current != token.userId) {
            throw AngelHttpException(
              statusCode: 409,
              message:
                  'This WebSocket is signed in as another user. Reconnect to '
                  'sign in as this one.',
            );
          }
          var before = socket._userBefore;
          if (before != null &&
              identical(before, auth.currentUser(socket.request))) {
            throw AngelHttpException(
              statusCode: 409,
              message:
                  'This WebSocket was signed in before it was upgraded, so it '
                  'cannot sign in again. Reconnect to sign in with this JWT.',
            );
          }
        }

        _register(socket.request, auth, token, user);
        // The user is of this sign-in now, even if it is the same object, as
        // of a cache, so that the socket can renew its JWT.
        socket._userBefore = null;
        _closeOnExpiry(socket);
        socket._onAuthenticated.add(null);
        socket._sendEncoded(authenticated);
      } catch (e, st) {
        _log.severe('Authentication failed');
        catchError(e, st, socket);
      }
    } else {
      socket.sendError(
        AngelHttpException.badRequest(
          message: 'No JWT provided for authentication.',
        ),
      );
    }
  }

  /// The `authenticated` event of a sign-in as [user] with [token],
  /// encoded with [serializer]: with an empty map for the user if it
  /// cannot encode it, as one with a `DateTime` with `json.encode`, which is
  /// logged, as the client needs only the token.
  String _authenticatedEvent(AngelAuth auth, AuthToken token, Object user) {
    var jwt = token.serialize(auth.hmac);
    String encode(Object? data) => (serializer ?? json.encode)(
      WebSocketEvent(
        eventName: authenticatedEvent,
        data: {'token': jwt, 'data': data},
      ).toJson(),
    );
    try {
      return encode(user);
    } catch (e, st) {
      _log.warning(
        'The user of a WebSocket that signed in could not be serialized, so '
        'it is not sent with "$authenticatedEvent": set the serializer of '
        'AngelWebSocket to one that encodes it',
        e,
        st,
      );
      // A map, which clients require.
      return encode(const <String, dynamic>{});
    }
  }

  /// Checks [jwt], of a client at [ip], as `AngelAuth` checks one over
  /// HTTP, and finds its user. Throws a `401` if its signature is wrong, if
  /// it has expired, if `AngelAuth.enforceIp` and it was issued to another
  /// IP address, or if its user does not exist.
  Future<(AuthToken, Object)> _verify(
    AngelAuth auth,
    String jwt,
    String ip,
  ) async {
    var token = AuthToken.validate(jwt, auth.hmac);

    if (auth.enforceIp && ip != token.ipAddress) {
      throw AngelHttpException.notAuthenticated(
        message: 'JWT cannot be accessed from this IP address.',
      );
    }

    if (token.isExpired()) {
      throw AngelHttpException.notAuthenticated(message: 'Expired JWT.');
    }

    Object? user;
    try {
      user = await auth.deserializer(token.userId);
    } on AngelHttpException catch (e) {
      // As AngelAuth does: of the `read` of a service, which has no record.
      if (e.statusCode != 404) rethrow;
    }
    if (user == null) {
      throw AngelHttpException.notAuthenticated(
        message: 'The user of the JWT does not exist.',
      );
    }
    return (token, user);
  }

  /// Makes [user] and [token] those of [req], in place of those of an earlier
  /// sign-in: [user] as AngelAuth's user type, of which AngelAuth, its checks
  /// and its hooks read it, and as its own type, which may differ, as that of
  /// a Map, for handlers that inject it so.
  static void _register(
    RequestContext req,
    AngelAuth auth,
    AuthToken token,
    Object user,
  ) {
    auth.signIn(req, token, user);
    var container = req.container!, type = user.runtimeType;
    if (container.has(type)) return;
    // Of a factory, which gives the user of a later sign-in, and none once a
    // handler logged the socket out.
    container.registerFactory<Object>((_) {
      Object? user = auth.currentUser(req);
      if (user == null || user.runtimeType != type) {
        throw StateError(
          user == null
              ? 'The WebSocket is signed out.'
              : 'The WebSocket is signed in as a ${user.runtimeType}, not a '
                    '$type.',
        );
      }
      return user;
    }, as: type);
  }

  /// Signs the socket of [req] in with the JWT of the upgrade request, if
  /// any, and returns its token: once it is upgraded, the request has no
  /// headers or cookies to read it from. A JWT that is refused, as one that
  /// has expired, leaves it signed out, as over HTTP.
  ///
  /// Of the `Authorization` header, or of the query if
  /// `AngelAuth.allowTokenInQuery`; of the `token` cookie only if
  /// [allowedOrigins] is set, as a browser sends cookies to a socket that
  /// another site opens too. A cookie that does not count is ignored by
  /// `AngelAuth` too, with `AngelAuth.ignoreRequestJwt`, which would read it
  /// later of the request, which stays open. Not signed in if [allowAuth]
  /// is `false`, though such a cookie is still ignored, or if a handler
  /// before this one has signed the request in already, or logged it out.
  ///
  /// A user that a middleware registered, as a `User` or a `Future<User>`,
  /// goes before that of a JWT, which counts only if it is of the same user.
  Future<AuthToken?> _signInOfRequest(RequestContext req) async {
    var container = req.container;
    if (container == null || !container.has<AngelAuth>()) return null;
    var auth = container.make<AngelAuth>();
    // As AngelAuth does, but before the upgrade also if the JWT is not read.
    var authorizations = req.headers?['authorization'] ?? const [];
    if (authorizations.length > 1) {
      throw AngelHttpException.badRequest(
        message: 'The request has more than one Authorization header.',
      );
    }
    if (auth.isLoggedOut(req)) return null;
    // Sent to another site's socket too.
    var untrusted =
        allowedOrigins.isEmpty &&
        auth.allowCookie &&
        authorizations.isEmpty &&
        req.cookies.any((c) => c.name == 'token');
    // Read of the request otherwise, by a `Future<User>` below, or by the
    // checks and hooks of the socket's actions, as the request stays open.
    // The JWT that AngelAuth would read, as it reads the cookie before the
    // query.
    if (untrusted) auth.ignoreRequestJwt(req);
    var isKnown = auth.currentUser(req) != null;
    // Of a JWT that a handler read, it may be another still.
    if (await auth.findUser(req)) {
      // Not of a user that a handler gave a token, as with signIn.
      if (isKnown && auth.currentToken(req) != null) return null;
      return untrusted
          ? await _queryTokenOfUser(req, auth)
          : await _tokenOfUser(req, auth);
    }
    if (!allowAuth) return null;
    // Of the query, which getJwt reads after the cookie, if allowed: a
    // query that cannot be decoded is a 400, of req.queryParameters.
    var jwt = !untrusted
        ? auth.getJwt(req)
        : auth.allowTokenInQuery
        ? req.queryParameters['token'] as String?
        : null;
    if (jwt == null || jwt.isEmpty) return null;

    try {
      var (token, user) = await _verify(auth, jwt, req.ip);
      _register(req, auth, token, user);
      return token;
    } on AngelHttpException catch (e) {
      _log.fine('The JWT of a WebSocket upgrade request was refused', e);
    } catch (e, st) {
      _log.warning('Failed to sign a WebSocket in with its JWT', e, st);
    }
    return null;
  }

  /// Signs the user that a middleware found for [req] in with the JWT it came
  /// with, for the roles and expiry of that, and returns its token: `null` if
  /// it has none, or one of another user.
  Future<AuthToken?> _tokenOfUser(RequestContext req, AngelAuth auth) async {
    if (!allowAuth || auth.getJwt(req) == null) return null;
    try {
      return await req.container!.makeAsync<AuthToken>();
    } on AngelHttpException catch (e) {
      _log.fine('The JWT of a WebSocket upgrade request was refused', e);
    } catch (e, st) {
      _log.warning('Failed to sign a WebSocket in with its JWT', e, st);
    }
    return null;
  }

  /// As [_tokenOfUser], of a request whose cookie does not count: with the JWT
  /// of its query, if allowed.
  Future<AuthToken?> _queryTokenOfUser(
    RequestContext req,
    AngelAuth auth,
  ) async {
    if (!allowAuth || !auth.allowTokenInQuery) return null;
    var jwt = req.queryParameters['token'] as String?;
    if (jwt == null || jwt.isEmpty || auth.currentToken(req) != null) {
      return null;
    }
    try {
      var (token, _) = await _verify(auth, jwt, req.ip);
      var user = auth.currentUser(req);
      if (user == null || await auth.serializeUser(user) != token.userId) {
        return null;
      }
      req.container!.registerSingleton<AuthToken>(token);
      return token;
    } on AngelHttpException catch (e) {
      _log.fine('The JWT of a WebSocket upgrade request was refused', e);
    } catch (e, st) {
      _log.warning('Failed to sign a WebSocket in with its JWT', e, st);
    }
    return null;
  }

  /// The ID of the user that [socket] is signed in as already, if any: of
  /// its [AuthToken], or else of its user, as [AngelAuth.serializeUser]
  /// gives it, also of a `Future<User>` that a handler registered for it.
  Future<String?> _userIdOf(WebSocketContext socket, AngelAuth auth) async {
    // Not one from before a logout, as of a factory of a handler.
    var token = auth.currentToken(socket.request);
    if (token != null) return token.userId;
    // Not a user in the container of the app, which is of no socket.
    var user = auth.currentUser(socket.request);
    if (user == null && await auth.findUser(socket.request)) {
      user = auth.currentUser(socket.request);
    }
    return user == null ? null : await auth.serializeUser(user);
  }

  /// The JWT that [socket] is signed in with, if any, as of its upgrade
  /// request, an `authenticate` action, or a handler that signed it in.
  static AuthToken? _tokenOf(WebSocketContext socket) {
    var container = socket.request.container;
    if (container == null) return null;
    if (container.has<AngelAuth>()) {
      return container.make<AngelAuth>().currentToken(socket.request);
    }
    return container.has<AuthToken>() ? container.make<AuthToken>() : null;
  }

  /// The socket of each request, of which [_watch] sets the expiry.
  final Expando<WebSocketContext> _sockets = Expando('sockets');

  /// What listens to the sign-ins of each [AngelAuth], until the app shuts
  /// down.
  final Map<AngelAuth, StreamSubscription<RequestContext>> _watched =
      Map.identity();

  /// Has [socket] closed on the expiry of the token it has then, also once a
  /// handler signs it in, or logs it out, at any time.
  void _watch(WebSocketContext socket) {
    _sockets[socket.request] = socket;
    var container = socket.request.container;
    if (container == null || !container.has<AngelAuth>()) return;
    var auth = container.make<AngelAuth>();
    if (_watched.containsKey(auth)) return;
    // In no scope of a container, as that of a guard, whose sign-in is of its
    // action only: the token read is that of the socket itself.
    _watched[auth] = Zone.root.run(
      () => auth.onSessionChange.listen((req) {
        var socket = _sockets[req];
        if (socket != null) _closeOnExpiry(socket);
      }),
    );
  }

  /// Whether the JWT that [socket] is signed in with has expired.
  static bool _signInExpired(WebSocketContext socket) =>
      _tokenOf(socket)?.isExpired() ?? false;

  /// Closes [socket] once the JWT it is signed in with expires, as of
  /// [_closeExpired], unless it signs in again with another before then.
  void _closeOnExpiry(WebSocketContext socket) {
    socket._expiry?.cancel();
    socket._expiry = null;
    if (socket._closed) return;
    var expiresAt = _tokenOf(socket)?.expiresAt;
    if (expiresAt == null) return;
    socket._expiry = Timer(expiresAt.difference(DateTime.now()), () {
      // Of a renewal under way, as one sent just before it expires: once
      // it is handled, which sets the timer again if it succeeds.
      var authenticating = socket._authenticating;
      if (authenticating != null) {
        authenticating.then((_) => _closeOnExpiry(socket));
        return;
      }
      if (_signInExpired(socket)) {
        _closeExpired(socket);
      } else {
        _closeOnExpiry(socket);
      }
    });
  }

  /// Whether [data] is an `authenticate` action.
  static bool _isAuthenticate(Object? data) {
    try {
      var fromJson = json.decode(data.toString());
      return fromJson is Map && fromJson['eventName'] == authenticateAction;
    } on FormatException {
      return false;
    }
  }

  /// Closes [socket], whose JWT has expired, with [jwtExpiredCloseCode]:
  /// it does not stay open signed out, as the client is not told. The client
  /// connects again, signed out, or signed in with a new JWT.
  void _closeExpired(WebSocketContext socket) {
    if (socket._closed) return;
    socket._expiry?.cancel();
    socket.close(jwtExpiredCloseCode, 'The JWT has expired.').catchError((
      Object e,
      StackTrace st,
    ) {
      _log.warning('Failed to close a WebSocket whose JWT expired', e, st);
    });
  }

  /// Hooks a service up to have its events broadcasted.
  dynamic hookupService(Pattern path, HookedService service) {
    var localPath = path.toString();

    service.after([
      HookedServiceEvent.created,
      HookedServiceEvent.modified,
      HookedServiceEvent.updated,
      HookedServiceEvent.removed,
    ], serviceHook(localPath, service));
    _servicesAlreadyWired.add(localPath);
  }

  /// Runs before firing [onConnection]. If the app shuts down meanwhile,
  /// the socket is closed, and [onConnection] is not fired; the request is
  /// closed once this finishes, or after [closeTimeout].
  Future handleConnect(WebSocketContext socket) async {}

  /// Handles incoming data from a WebSocket.
  dynamic handleData(WebSocketContext socket, data) async {
    // Of a socket that has closed, whose streams are closed.
    if (socket._closed) return;
    // After the authenticate actions before it, if any is being handled,
    // so that an action sent right after one runs as its user: of each, as
    // another may start while it waits. Those waiting resume in the order
    // they came.
    for (
      var authenticating = socket._authenticating;
      authenticating != null;
      authenticating = socket._authenticating
    ) {
      await authenticating;
      if (socket._closed) return;
    }
    try {
      // As over HTTP, where each request checks the JWT: closed before the
      // action reaches anyone, as the handlers of a [WebSocketController],
      // if it comes before the timer of [_closeOnExpiry] fires. Not of an
      // `authenticate`, which may renew it.
      if (_signInExpired(socket) && !_isAuthenticate(data)) {
        _closeExpired(socket);
        return;
      }
      socket._onData.add(data);
      Object? fromJson;
      try {
        fromJson = json.decode(data.toString());
      } on FormatException {
        // Refused below, as any other that is not an object.
      }
      if (fromJson is! Map) {
        throw AngelHttpException.badRequest(
          message: 'An action must be a JSON object.',
        );
      }
      var action = WebSocketAction.fromJson(fromJson);
      var eventName = action.eventName;

      if (eventName == null || eventName.isEmpty) {
        throw AngelHttpException.badRequest();
      }

      _onAction.add(action);
      socket._onAction.add(action);
      var actionData = fromJson['data'];
      if (actionData is! Map? && socket.on._hasListener(eventName)) {
        _log.warning(
          'The data of "$eventName" is not a JSON object, so '
          'socket.on["$eventName"] does not get it; listen to '
          'socket.onAction instead.',
        );
      }
      socket.on._add(eventName, actionData);

      if (eventName == authenticateAction) {
        // handleAuth sends its errors to the socket, and does not throw.
        var running = socket._authenticating = Future<void>.sync(
          () => handleAuth(action, socket),
        ).catchError((_) {});
        try {
          await running;
        } finally {
          if (identical(socket._authenticating, running)) {
            socket._authenticating = null;
          }
        }
        // Of a renewal of an expired JWT that was refused.
        if (_signInExpired(socket)) {
          _closeExpired(socket);
          return;
        }
      }

      var split = eventName.split('::');
      if (split.length >= 2 && actions.contains(split[1])) {
        var call = _Call(socket);
        var event = await runZoned(
          () => handleAction(action, socket),
          zoneValues: {_Call: call},
        );
        // Of a change, to the socket that made it, unless its broadcast
        // did, as over HTTP: also of a service that does not broadcast, as
        // with `doNotBroadcast`, or whose filter leaves the socket out.
        if (event is WebSocketEvent && !call.sent) {
          // One that cannot be encoded is logged, as by [batchEvent]: the
          // call has succeeded.
          try {
            socket.send(event.eventName!, event.data);
          } catch (e, st) {
            _log.warning(
              'The result of "${event.eventName}" could not be serialized, '
              'so it is not sent to the socket that made the call',
              e,
              st,
            );
          }
        }
      }
    } catch (e, st) {
      _log.severe('Invalid data');
      catchError(e, st, socket);
    }
  }

  void catchError(Object e, StackTrace st, WebSocketContext socket) {
    // Send an error
    if (e is AngelHttpException) {
      socket.sendError(e);
      app.logger.severe(e.message, e.error ?? e, e.stackTrace);
    } else if (sendErrors) {
      var err = AngelHttpException(message: e.toString(), stackTrace: st);
      socket.sendError(err);
      app.logger.severe(err.message, e, st);
    } else {
      var err = AngelHttpException();
      socket.sendError(err);
      app.logger.severe(e.toString(), e, st);
    }
  }

  /// Transforms a [HookedServiceEvent], so that it can be broadcasted.
  Future<WebSocketEvent> transformEvent(HookedServiceEvent event) async {
    return WebSocketEvent(eventName: event.eventName, data: event.result);
  }

  /// Hooks any [HookedService]s that are not being broadcasted yet.
  void wireAllServices(Angel app) {
    for (var key in app.services.keys.where((x) {
      return !_servicesAlreadyWired.contains(x) &&
          app.services[x] is HookedService;
    })) {
      hookupService(key, app.services[key] as HookedService);
    }
  }

  /// Configures an [Angel] instance to listen for WebSocket connections.
  Future configureServer(Angel app) async {
    // As its own type, and, of a subclass, as AngelWebSocket too.
    app.container.registerSingleton(this, as: runtimeType);

    if (runtimeType != AngelWebSocket) {
      app.container.registerSingleton<AngelWebSocket>(this);
    }

    // Set up services
    wireAllServices(app);

    app.onService.listen((_) {
      wireAllServices(app);
    });

    if (synchronizationChannel != null) {
      synchronizationChannel?.stream.listen(
        (e) => batchEvent(e, notify: false),
        // E.g. a refused publish: logged, rather than uncaught.
        onError: (Object e, StackTrace st) =>
            app.logger.warning('WebSocket synchronization failed', e, st),
      );
    }

    // The sockets are not closed with the HTTP server, from which they are
    // detached: otherwise clients are not told, and keep the process
    // running. The channel after them, as the listeners of [onDisconnection]
    // may broadcast; in one hook, as the hooks run all at once.
    app.shutdownHooks.add((_) async {
      await closeClients();
      // Of an AngelAuth that another app may use after this one.
      for (var watching in _watched.values) {
        unawaited(watching.cancel());
      }
      _watched.clear();
      _synchronizationClosed = true;
      await synchronizationChannel?.sink.close();
    });
  }

  /// Closes the sockets of all clients, all at once, and waits for each to
  /// answer for at most [closeTimeout], then for its request to close, after
  /// `WebSocketController.onDisconnect`, for at most [closeTimeout] more:
  /// of a socket still in [handleConnect], after it. Runs as the app shuts
  /// down.
  ///
  /// With `1000`, and a reason that says so: an app may not send `1001 Going
  /// Away`, which `package:web_socket` refuses.
  Future<void> closeClients() async {
    await Future.wait(
      List.of(_clients).map((client) async {
        var connecting = client._connecting;
        if (connecting != null) return _closeConnecting(client, connecting);
        try {
          await client
              .close(status.normalClosure, 'The server is shutting down.')
              .timeout(closeTimeout);
        } on TimeoutException {
          _log.warning(
            'A WebSocket did not answer its close in $closeTimeout; it is '
            'left to close.',
          );
          // No longer handled, as of an app that has shut down.
          _disconnected(client);
        } catch (e, st) {
          _log.warning('Failed to close a WebSocket', e, st);
        }
        // And its request, after its onDisconnect: before the app's
        // shutdown finishes, and before [synchronizationChannel] closes, so
        // that onDisconnect can still broadcast.
        await client._requestClosed;
      }),
    );
  }

  /// Closes [socket], whose [handleConnect] is still running, as the app
  /// shuts down: forgets it, so that [handleClient] stops once
  /// [handleConnect] returns, without [onConnection] or [onDisconnection],
  /// then closes its request, once [handleConnect] has finished, or after
  /// [closeTimeout].
  Future<void> _closeConnecting(
    WebSocketContext socket,
    Future<void> connecting,
  ) async {
    _clients.remove(socket);
    try {
      await socket
          .close(status.normalClosure, 'The server is shutting down.')
          .timeout(closeTimeout);
    } catch (e, st) {
      // Also of a timeout: nothing reads the socket's stream.
      socket._markClosed();
      _log.warning('Failed to close a WebSocket', e, st);
    }
    try {
      await connecting.timeout(closeTimeout);
    } catch (_) {
      // Logged by [handleClient], or left to finish.
    }
    await _closeRequest(socket.request);
  }

  /// Handles an incoming [WebSocketContext], whose origin and protocol
  /// [handleRequest] has checked.
  ///
  /// If [handleConnect] throws, the error is logged, and the socket is
  /// closed and forgotten, without [onConnection] or [onDisconnection], as
  /// is a socket that [closeClients] closes meanwhile.
  Future<void> handleClient(WebSocketContext socket) async {
    _clients.add(socket);
    var connecting = Future.sync(() => handleConnect(socket));
    socket._connecting = connecting;
    try {
      await connecting;
    } catch (e, st) {
      _log.severe('Failed to handle the connection of a WebSocket', e, st);
      // Unless closed by [closeClients], which closes its request.
      if (!_clients.remove(socket)) return;
      socket._markClosed();
      _closeRequest(socket.request);
      await socket.channel.sink.close().catchError((_) {});
      return;
    }
    socket._connecting = null;
    // Closed by [closeClients] meanwhile, which closes its request.
    if (!_clients.contains(socket)) return;

    _watch(socket);
    _onConnection.add(socket);

    socket.request.container?.registerSingleton<WebSocketContext>(socket);
    _closeOnExpiry(socket);

    socket.channel.stream.listen(
      (data) {
        _onData.add(data);
        handleData(socket, data);
      },
      onDone: () => _disconnected(socket),
      onError: (e) => _disconnected(socket),
      cancelOnError: true,
    );
  }

  /// Forgets [socket], which has closed, or is left to close, closes its
  /// streams, and fires [onDisconnection], once.
  void _disconnected(WebSocketContext socket) {
    if (!_clients.remove(socket)) return;
    socket._markClosed();
    _onDisconnect.add(socket);
    // After the listeners of [onDisconnection], which are given it later,
    // so that they find the request open: as far as their first `await`,
    // and those of `WebSocketController.onDisconnect` until they finish, or
    // for [closeTimeout] at most, as one may never finish.
    var closed = Completer<void>();
    socket._requestClosed = closed.future;
    Timer.run(() async {
      try {
        await Future.wait(socket._disconnecting).timeout(closeTimeout);
      } on TimeoutException {
        _log.warning(
          'The onDisconnect of a WebSocket did not finish in $closeTimeout; '
          'its request is closed anyway.',
        );
      }
      await _closeRequest(socket.request);
      closed.complete();
    });
  }

  /// Closes [req], the request of a socket, so that its shutdown hooks run:
  /// from `angel3_framework` 10.5.0 the framework does not, as its response
  /// is detached.
  Future<void> _closeRequest(RequestContext req) =>
      Future.sync(req.close).catchError((Object e, StackTrace st) {
        _log.warning('Failed to close the request of a WebSocket', e, st);
      });

  /// Throws a `403 Forbidden` if [allowedOrigins] does not allow the origin
  /// of [req], or if it has several.
  void _checkOrigin(RequestContext req) {
    if (allowedOrigins.isEmpty) return;
    var origins = req.headers?['origin'] ?? const [];
    var origin = origins.isEmpty ? null : origins.join(', ');
    if (origins.length > 1 || !allowedOrigins.contains(origin)) {
      throw AngelHttpException.forbidden(
        message:
            'WebSocket connections are not allowed from the origin "$origin".',
      );
    }
  }

  /// The first of the protocols [req] asks for that [allowedProtocols]
  /// allows, or `null` if it asks for none; throws a `400 Bad Request` if it
  /// asks only for others.
  String? _protocolOf(RequestContext req) {
    var requested = [
      for (var value in req.headers?['sec-websocket-protocol'] ?? <String>[])
        for (var protocol in value.split(','))
          if (protocol.trim().isNotEmpty) protocol.trim(),
    ];
    if (requested.isEmpty) return null;
    if (allowedProtocols.isEmpty) return requested.first;
    for (var protocol in requested) {
      if (allowedProtocols.contains(protocol)) return protocol;
    }
    throw AngelHttpException.badRequest(
      message:
          'Disallowed `sec-websocket-protocol` header "${requested.join(', ')}".',
    );
  }

  /// Handles an incoming HTTP request.
  ///
  /// Refuses, before it is upgraded, a connection from an origin that
  /// [allowedOrigins] does not allow, or that asks only for protocols that
  /// [allowedProtocols] does not allow. WebSockets over HTTP/2 are not
  /// supported; such a request is refused with a `501 Not Implemented`.
  Future<bool> handleRequest(RequestContext req, ResponseContext res) async {
    if (req is HttpRequestContext && res is HttpResponseContext) {
      if (!WebSocketTransformer.isUpgradeRequest(req.rawRequest!)) {
        throw AngelHttpException.badRequest();
      }
      _checkOrigin(req);
      var protocol = _protocolOf(req);
      // Read before it is upgraded, after which angel3_framework before
      // 10.5.0 closes the request.
      var ip = req.ip;
      var token = await _signInOfRequest(req);
      var before = token != null || req.container?.has<AngelAuth>() != true
          ? null
          : req.container!.make<AngelAuth>().currentUser(req);

      res.detach();
      WebSocket ws;
      try {
        ws = await WebSocketTransformer.upgrade(
          req.rawRequest!,
          protocolSelector: protocol == null ? null : (_) => protocol,
        );
      } catch (_) {
        // Detached, so not closed by the framework, nor by a socket.
        _closeRequest(req);
        rethrow;
      }
      var channel = IOWebSocketChannel(ws);
      var socket = WebSocketContext(
        channel,
        req,
        res,
        serializer: serializer,
        ip: ip,
      ).._userBefore = before;
      scheduleMicrotask(() => handleClient(socket));
      return false;
    } else if (req is Http2RequestContext && res is Http2ResponseContext) {
      // HTTP/2 has no `Connection: upgrade`; WebSockets over it use an
      // extended CONNECT (RFC 8441), which this does not support.
      throw AngelHttpException(
        statusCode: 501,
        message:
            'WebSockets over HTTP/2 are not supported. Connect over HTTP/1.1.',
      );
    } else {
      throw ArgumentError(
        'Not an HTTP/1.1 or HTTP/2 RequestContext+ResponseContext pair: $req, $res',
      );
    }
  }
}

/// A call of a service by an action of [socket], of
/// [AngelWebSocket.handleData], during which its broadcast is sent: whether
/// it was sent to [socket], which is otherwise sent the result.
class _Call {
  final WebSocketContext socket;

  /// The inner service called, and the name of its [HookedServiceEvent].
  Service? _service;
  String? _eventName;

  /// The broadcast of the call, once [AngelWebSocket.serviceHook] makes it.
  WebSocketEvent? event;

  /// Whether the result was sent to [socket].
  bool sent = false;

  _Call(this.socket);

  /// That of the current zone, if any.
  static _Call? get current => Zone.current[_Call] as _Call?;

  /// Makes this the call of [eventName] of [service].
  void expect(Service service, String? eventName) {
    _service = service is HookedService ? service.inner : service;
    _eventName = eventName;
  }

  /// Whether [e] is the event of this call, not of another made by a hook:
  /// of the same method of the same service, the first such event. That of
  /// a hook's call of the same method of the same service is taken for the
  /// call's if it comes first, as of a hook that runs before
  /// [AngelWebSocket.serviceHook].
  bool isOf(HookedServiceEvent e) =>
      event == null &&
      _eventName != null &&
      e.eventName == _eventName &&
      identical(e.service, _service);

  /// Marks the result as sent to [client], if it is [socket] and [sent] is
  /// the event of this call.
  void sentTo(WebSocketContext client, WebSocketEvent sent) {
    if (identical(client, socket) && identical(sent, event)) this.sent = true;
  }
}
