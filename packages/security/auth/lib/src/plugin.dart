import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';

import 'auth_token.dart';
import 'middleware/challenge.dart';
import 'authorities.dart';
import 'options.dart';
import 'strategy.dart';

/// Handles authentication within an Angel application.
class AngelAuth<User> {
  final _log = Logger('AngelAuth');

  late Hmac _hs256;
  late int _jwtLifeSpan;

  // Broadcast, so that what no one listens to is not kept.
  final StreamController<User> _onLogin = StreamController<User>.broadcast(),
      _onLogout = StreamController<User>.broadcast();

  /// The apps that this instance configured, which have not shut down: the
  /// streams close once the last one does.
  int _apps = 0;

  /// The streams of which a dropped event was warned about, once each.
  final Set<StreamController<User>> _warnedClosed = {};
  final Random _random = Random.secure();
  final RegExp _rgxBearer = RegExp(r'^Bearer\s+(.+)$', caseSensitive: false);

  /// The default of `jwtLifeSpan`: one day, in milliseconds.
  static final int defaultJwtLifeSpan = const Duration(days: 1).inMilliseconds;

  /// If `true` (default), then JWT's will be stored and retrieved from a `token` cookie.
  final bool allowCookie;

  /// If `true` (default: `false`), then users can include a JWT in the query
  /// string as `token`.
  ///
  /// A query string ends up in the logs of servers and proxies, the browser's
  /// history and `Referer` headers, so enable this only where a JWT cannot be
  /// sent otherwise, as by a browser opening a WebSocket.
  final bool allowTokenInQuery;

  /// Whether emitted cookies should have the `secure` and `HttpOnly` flags,
  /// as well as being restricted to a specific domain.
  final bool secureCookies;

  /// A domain to restrict emitted cookies to.
  ///
  /// Only applies if [allowCookie] is `true`.
  final String? cookieDomain;

  /// A path to restrict emitted cookies to.
  ///
  /// Only applies if [allowCookie] is `true`.
  final String cookiePath;

  /// The `SameSite` attribute of emitted cookies; default: [SameSite.lax],
  /// so that other sites' requests (as a form posted to the app) do not
  /// carry the JWT. `null` sets none.
  ///
  /// Only applies if [allowCookie] is `true`.
  final SameSite? cookieSameSite;

  /// If `true` (default), then JWT's will be considered invalid if used from a different IP than the first user's it was issued to.
  ///
  /// This is a security provision. Even if a user's JWT is stolen, a remote attacker will not be able to impersonate anyone.
  final bool enforceIp;

  /// The endpoint to mount the JWT revival route at. Default: `/auth/token`.
  String reviveTokenEndpoint;

  /// How long after a JWT has expired it may still be revived at
  /// [reviveTokenEndpoint]; default: none, so only a JWT that is still
  /// valid is exchanged for a new one.
  final Duration reviveGracePeriod;

  /// The longest lifespan of a JWT that is issued in place of another, as at
  /// [reviveTokenEndpoint], in milliseconds; default: `jwtLifeSpan`. A JWT
  /// keeps its own lifespan if that is shorter. `-1` sets no limit.
  ///
  /// Raise it for JWTs that a `tokenCallback` gives a longer `lifeSpan`, as
  /// for "remember me", to keep that once renewed.
  final num? maxRenewedLifeSpan;

  /// A set of [AuthStrategy] instances used to authenticate users.
  Map<String, AuthStrategy<User>> strategies = {};

  /// Serializes a user into a unique identifier associated only with one identity.
  FutureOr<String> Function(User) serializer;

  /// Deserializes a unique identifier into its associated identity. In most cases, this is a user object or model instance.
  FutureOr<User> Function(String) deserializer;

  /// The roles and permissions of a request's user and JWT, for a `User`
  /// class that does not implement [HasAuthorities], or roles kept in the
  /// JWT, as with [Authorities.fromClaims]. Without it, the user must be
  /// [HasAuthorities] for checks such as `requireRole` to work: a check of a
  /// user that is not throws a [StateError], a 500, and never passes.
  final FutureOr<Authorities> Function(User user, AuthToken token)?
  authoritiesOf;

  /// The roles that include others, applied to the [Authorities] of every
  /// request.
  final RoleHierarchy? roleHierarchy;

  /// The type of the users of this instance, [User], under which a user is
  /// registered in the container of a request: one that signs a user in
  /// itself, as `angel3_websocket` does a socket, registers it as this, so
  /// that `AngelAuth`, its checks and its hooks find it. The runtime type of
  /// a user may differ, as of a `Map` or a subclass of [User].
  Type get userType => User;

  /// The ID of [user], as [serializer] gives it, for code that holds this
  /// instance as an `AngelAuth<dynamic>`, as of `container.make<AngelAuth>()`:
  /// reading [serializer] so throws a `TypeError` once [User] is a type of
  /// its own. Throws a `TypeError` if [user] is not a [User].
  FutureOr<String> serializeUser(Object? user) => serializer(user as User);

  /// Fires the result of [deserializer] whenever a user signs in to the
  /// application, to those listening then.
  ///
  /// It closes once every app that this instance configured has shut down;
  /// a login after that, of an app it configures again, is not told of,
  /// and is warned about once.
  Stream<User> get onLogin => _onLogin.stream;

  /// Fires `req.user`, which is usually the result of [deserializer],
  /// whenever a user signs out of the application, to those listening then.
  /// It closes as [onLogin] does.
  Stream<User> get onLogout => _onLogout.stream;

  /// The [Hmac] being used to encode JWT's.
  Hmac get hmac => _hs256;

  String _randomString({
    int length = 32,
    String validChars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_',
  }) {
    var chars = <int>[];
    while (chars.length < length) {
      chars.add(validChars.codeUnitAt(_random.nextInt(validChars.length)));
    }
    return String.fromCharCodes(chars);
  }

  /// `jwtLifeSpan` - should be in *milliseconds*; default:
  /// [defaultJwtLifeSpan], one day. `-1` makes JWTs valid for ever.
  AngelAuth({
    String? jwtKey,
    required this.serializer,
    required this.deserializer,
    num? jwtLifeSpan,
    this.allowCookie = true,
    this.allowTokenInQuery = false,
    this.enforceIp = true,
    this.cookieDomain,
    this.cookiePath = '/',
    this.cookieSameSite = SameSite.lax,
    this.secureCookies = true,
    this.reviveTokenEndpoint = '/auth/token',
    this.reviveGracePeriod = Duration.zero,
    this.maxRenewedLifeSpan,
    this.authoritiesOf,
    this.roleHierarchy,
  }) : super() {
    _hs256 = Hmac(sha256, (jwtKey ?? _randomString()).codeUnits);
    _jwtLifeSpan = (jwtLifeSpan ?? defaultJwtLifeSpan).toInt();
    if (_jwtLifeSpan < 0 && jwtKey != null) {
      _log.warning(
        'JWTs signed with a fixed jwtKey never expire, as jwtLifeSpan is '
        '-1: a JWT stolen once is valid for ever.',
      );
    }
  }

  /// Configures an Angel server to decode and validate JSON Web tokens on demand,
  /// whenever an instance of [User] is injected.
  ///
  /// An app has one [AngelAuth]: another, of any `User` type, throws a
  /// [StateError], as the two would share the `token` cookie, the
  /// [reviveTokenEndpoint] and the [Authorities] of each request. Use one
  /// `User` type, with roles for its kinds of user.
  Future<void> configureServer(Angel app) async {
    var appContainer = app.container;
    // Of an app that this instance configured already: of no second
    // registration, revival route or shutdown hook.
    if (appContainer.has<AngelAuth<User>>() &&
        identical(appContainer.make<AngelAuth<User>>(), this)) {
      return;
    }
    if (appContainer.has<AngelAuth>() || appContainer.has<AngelAuth<User>>()) {
      var other = appContainer.has<AngelAuth>()
          ? appContainer.make<AngelAuth>()
          : appContainer.make<AngelAuth<User>>();
      throw StateError(
        'This app already has an AngelAuth, of ${other.runtimeType}, so it '
        'cannot have this $runtimeType: an app has one AngelAuth, of one '
        'User type. Give that type roles for its kinds of user.',
      );
    }

    appContainer.registerSingleton(this);
    // Already so, of an untyped AngelAuth, or a subclass of one.
    if (!appContainer.has<AngelAuth>()) {
      appContainer.registerSingleton(this, as: AngelAuth);
    }

    // Of the JWT of a request, once for each.
    appContainer.registerLazySingleton<_JwtResult<User>>((container) {
      var req = container.make<RequestContext>();
      var res = container.make<ResponseContext>();
      return _JwtResult(_resultOfJwt(req, res));
    });

    // Not lazy singletons, which would keep the login of a `tokenCallback`
    // that goes on to refuse it.
    appContainer.registerFactory<Future<_AuthResult<User>>>((container) async {
      var req = container.make<RequestContext>();
      // Signed in already, as by a login, whatever JWT it came with.
      var session = _loginOf(req);
      if (session == null) {
        if (isRefused(req)) throw AngelHttpException.notAuthenticated();
        session = _session(req);
      }
      if (session != null) return _AuthResult(session.owner, session.token);
      return container.make<_JwtResult<User>>().result;
    });

    appContainer.registerFactory<Future<User>>((container) async {
      var result = await container.makeAsync<_AuthResult<User>>();
      return result.user;
    });

    appContainer.registerFactory<Future<AuthToken>>((container) async {
      var result = await container.makeAsync<_AuthResult<User>>();
      return result.token;
    });

    // Not a lazy singleton, which would keep the first result, even a 401,
    // for the life of the container: of a WebSocket, that of the socket,
    // which may sign in after a call refused for want of a user.
    appContainer.registerFactory<Future<Authorities>>(
      (container) => _storedAuthoritiesOf(container.make<RequestContext>()),
    );

    app.post(reviveTokenEndpoint, _reviveJwt);

    // Of the streams of this instance, which other apps it configured may
    // still use: closed with the last of them.
    _apps++;
    app.shutdownHooks.add((_) async {
      if (--_apps > 0) return;
      await _onLogin.close();
      await _onLogout.close();
    });
  }

  /// The user registered for [req] as [type], if any: of a typed [AngelAuth],
  /// as [User]; of an untyped one, as the runtime type of a user, which one
  /// of the whole app, as a `Map` of its settings, may have too.
  (User,)? _registeredUser(RequestContext req, Type type) {
    var container = req.container;
    if (container == null || !container.has(type)) return null;
    var user = container.make(type);
    if (User == dynamic) {
      var ofApp = req.app?.container;
      if (ofApp != null &&
          ofApp.has(type) &&
          identical(ofApp.make(type), user)) {
        return null;
      }
    }
    return (user as User,);
  }

  /// The user of [req] and the token that is theirs, if it has them. They are
  /// kept in its container, as its [User] is, so that those of an action of a
  /// WebSocket, which runs in a scope of it, end with the action.
  _Session<User>? _session(RequestContext req) => _find<_Session<User>>(req);

  /// The [T] of the container of [req], if it has one.
  T? _find<T extends Object>(RequestContext req) {
    var container = req.container;
    return container != null && container.has<T>() ? container.make<T>() : null;
  }

  /// Registers [value] in the container of [req], unless it has a [T] of its
  /// own, as opposed to one of a scope outside.
  void _keep<T extends Object>(RequestContext req, T value) {
    try {
      req.container?.registerSingleton<T>(value);
    } on StateError {
      // It has one, which stays, as its user does.
    }
  }

  /// The key of the zone in which a `tokenCallback` runs, of its login.
  final Object _loginKey = Object();

  /// The login of [req] that the `tokenCallback` this runs in may refuse yet.
  _Session<User>? _loginOf(RequestContext req) {
    var login = Zone.current[_loginKey] as (RequestContext, _Session<User>)?;
    return login != null && identical(login.$1, req) ? login.$2 : null;
  }

  /// The user that [req] has already, if any.
  (User,)? _userOfRequest(RequestContext req) {
    if (isRefused(req)) return null;
    if (User != dynamic) return _registeredUser(req, User);
    var session = _session(req);
    return session == null ? null : (session.owner,);
  }

  /// Whether a `tokenCallback` refused a login of [req], which then has no
  /// user: neither that of its JWT, nor of a later login, which is of the next
  /// request, as its container cannot give up the user that was refused.
  @internal
  bool isRefused(RequestContext req) =>
      _loginOf(req) == null && _find<_Refused<User>>(req) != null;

  /// The user of the login of [req] that the `tokenCallback` this runs in may
  /// refuse yet, if any: the one that the authorities of [req] are of then.
  @internal
  Object? userLoggingIn(RequestContext req) => _loginOf(req)?.user;

  /// Makes [user] and [token] those of the request, both or neither: a
  /// request that has a user keeps it, and gets [token] only if it is of the
  /// same user. One of a login that was refused gets neither.
  Future<void> _signIn(RequestContext req, AuthToken token, User user) async {
    var container = req.container;
    if (container == null) {
      _log.severe('RequestContext.container is null');
      throw StateError(
        'RequestContext.container is not set. All authentication will fail.',
      );
    }

    if (isRefused(req)) return;

    var type = User == dynamic ? user.runtimeType : User;
    var owner = user;
    if (_userOfRequest(req) ?? _registeredUser(req, type) case (var known,)) {
      if (!identical(known, user) && await serializer(known) != token.userId) {
        return;
      }
      owner = known;
    } else {
      container.registerSingleton<User>(user);
    }
    if (!identical(_session(req)?.owner, owner)) {
      _keep(req, _Session(owner, user, token));
    }
    if (!container.has<AuthToken>()) {
      container.registerSingleton<AuthToken>(token);
    }
  }

  /// Throws a 401 if [token] may not be used by [req]: of another IP address
  /// when [enforceIp].
  void _checkIp(AuthToken token, RequestContext req) {
    if (enforceIp && req.ip != token.ipAddress) {
      _log.warning('JWT cannot be accessed from this IP address');
      throw AngelHttpException.notAuthenticated(
        message: 'JWT cannot be accessed from this IP address.',
      );
    }
  }

  /// Adds [user] to [stream], unless it was closed, as once every app that
  /// this instance configured has shut down; that is warned about once, so
  /// that no event is dropped unknown, and the login or logout goes on.
  void _emit(StreamController<User> stream, User user) {
    if (!stream.isClosed) {
      stream.add(user);
    } else if (_warnedClosed.add(stream)) {
      _log.warning(
        'An event of ${identical(stream, _onLogin) ? 'onLogin' : 'onLogout'} '
        'was dropped: its stream closed when the apps that this AngelAuth '
        'configured shut down. Create an AngelAuth for each app.',
      );
    }
  }

  /// The user of [userId], or a 403 if there is none (any more), or a 401
  /// if [ofRequest], as of a JWT that a request came with. A [deserializer]
  /// that throws a 404, as the `read` of a service does, has none.
  Future<User> _userOf(String userId, {bool ofRequest = false}) async {
    User? user;
    try {
      user = await deserializer(userId);
    } on AngelHttpException catch (e) {
      if (e.statusCode != 404) rethrow;
    }
    if (user == null) {
      _log.warning('The user of a JWT does not exist');
      const message = 'The user of the JWT does not exist.';
      throw ofRequest
          ? AngelHttpException.notAuthenticated(message: message)
          : AngelHttpException.forbidden(message: message);
    }
    return user;
  }

  /// The `token` cookies that this instance set, which a later login of the
  /// same request replaces, as it does not one that the app set itself.
  final Expando<bool> _ownCookies = Expando('cookies');

  /// The [Authorities] of each request, with the user they are of.
  final Expando<_StoredAuthorities<User>> _storedAuthorities = Expando(
    'authorities',
  );

  /// The [Authorities] of the user of [req]: of the user it has already, as
  /// of a login, or else of its JWT. They are read once for a user and token,
  /// again when those change, as when a WebSocket signs in, and never kept of
  /// a failure, as a `401`, nor while a `tokenCallback` may change the token.
  Future<Authorities> _storedAuthoritiesOf(RequestContext req) async {
    if (_loginOf(req) case var login?) {
      return _authoritiesOf(login.user, login.token);
    }
    var (owner, user, token) = await _sessionOf(req);
    var stored = _storedAuthorities[req];
    if (stored != null &&
        identical(stored.user, owner) &&
        identical(stored.token, token)) {
      return stored.authorities;
    }
    var authorities = await _authoritiesOf(user, token);
    _storedAuthorities[req] = _StoredAuthorities(owner, token, authorities);
    return authorities;
  }

  /// The [Authorities] that [authoritiesOf] or [user] gives, with those of
  /// the [roleHierarchy].
  Future<Authorities> _authoritiesOf(User user, AuthToken token) async {
    Authorities authorities;
    if (authoritiesOf case var of?) {
      authorities = await of(user, token);
    } else if (user case HasAuthorities u) {
      authorities = Authorities(
        roles: u.roles.toSet(),
        permissions: u.permissions.toSet(),
      );
    } else {
      _log.severe(
        'The roles of a user of ${user.runtimeType} are unknown: give '
        'AngelAuth an authoritiesOf, or make ${user.runtimeType} '
        'HasAuthorities.',
      );
      throw StateError(
        'The roles of a user of ${user.runtimeType} are unknown: give '
        'AngelAuth an authoritiesOf, or make ${user.runtimeType} '
        'HasAuthorities.',
      );
    }

    var hierarchy = roleHierarchy;
    return hierarchy == null
        ? authorities
        : Authorities(
            roles: hierarchy.expand(authorities.roles),
            permissions: authorities.permissions,
          );
  }

  /// The user of [req], whom its authorities are kept for, the user to read
  /// them of, and the token of both. A token is of no other user than its
  /// own, as one that a handler registered: that is a 401.
  Future<(User, User, AuthToken)> _sessionOf(RequestContext req) async {
    if (isRefused(req)) throw AngelHttpException.notAuthenticated();
    var container = req.container!;
    var known = _userOfRequest(req);

    // The session, unless the request has got another user since, as a
    // WebSocket that signs in.
    _Session<User>? current() {
      var session = _session(req);
      return session != null &&
              (known == null || identical(known.$1, session.owner))
          ? session
          : null;
    }

    var session = current();
    if (session == null && (known == null || !container.has<AuthToken>())) {
      // Of its JWT, which starts a session, if it is of the same user.
      await container.makeAsync<_AuthResult<User>>();
      session = current();
    }
    if (session != null) return (session.owner, session.user, session.token);

    // Of a user and a token that others registered.
    if (known != null && container.has<AuthToken>()) {
      var token = container.make<AuthToken>();
      if (await serializer(known.$1) == token.userId) {
        return (known.$1, known.$1, token);
      }
    }
    _log.warning('The JWT is not of the user of the request');
    throw AngelHttpException.notAuthenticated(
      message: 'The JWT is not of the user of the request.',
    );
  }

  /// The user and token of the JWT of [req], or a 401.
  Future<_AuthResult<User>> _resultOfJwt(
    RequestContext req,
    ResponseContext res,
  ) async {
    // No challenge here: a caller may catch the 401 and go on, as
    // requireAuthentication(throwError: false) does. Those that answer
    // with it, as the checks and the hooks, ask for a JWT.
    var result = await _decodeJwt(req, res);
    if (result != null) return result;
    _log.fine('JWT is null');
    throw AngelHttpException.notAuthenticated();
  }

  Future<_AuthResult<User>?> _decodeJwt(
    RequestContext req,
    ResponseContext res,
  ) async {
    var jwt = getJwt(req);

    if (jwt != null) {
      var token = AuthToken.validate(jwt, _hs256);
      // A JWT that cannot authenticate the request: a 401, as no JWT.
      _checkIp(token, req);

      if (token.isExpired()) {
        _log.warning('Expired JWT');
        throw AngelHttpException.notAuthenticated(message: 'Expired JWT.');
      }

      var user = await _userOf(token.userId, ofRequest: true);
      // The JWT came with the request: one of an `Authorization` header is
      // not put in a cookie, and one of a cookie is already there.
      await _signIn(req, token, user);
      return _AuthResult(user, token);
    }

    return null;
  }

  /// Makes the JWT of [req] not count: a later resolution of its user, as by
  /// the checks and hooks of this instance, finds none, and is a `401`, as
  /// of a request without a JWT. Of a request that has a user already, as
  /// of a login, it changes nothing.
  ///
  /// For a request whose JWT should not be trusted, such as the `token`
  /// cookie of a WebSocket's upgrade request, which a browser sends to a
  /// socket that another site opens too.
  void ignoreRequestJwt(RequestContext req) {
    var container = req.container;
    if (container == null || container.has<User>()) return;
    var none = Future<_AuthResult<User>>.error(
      AngelHttpException.notAuthenticated(),
    )..ignore();
    try {
      container.registerSingleton<_JwtResult<User>>(_JwtResult(none));
    } on StateError {
      // Resolved already, as a 401, or as a user, which it then has.
    }
  }

  /// Retrieves a JWT from a request, if any was sent at all: of a `Bearer`
  /// `Authorization` header, or else of the `token` cookie, if
  /// [allowCookie], or of the `token` query parameter, if
  /// [allowTokenInQuery].
  ///
  /// With an `Authorization` header of another scheme, as Basic, it is
  /// `null`, even if the request has the cookie or the query parameter.
  String? getJwt(RequestContext req) {
    final authHeader = req.headers?.value('Authorization');
    if (authHeader != null) {
      // Other schemes (e.g. Basic) are for the strategies.
      return _rgxBearer.firstMatch(authHeader)?.group(1)?.trim();
    }

    if (allowCookie) {
      for (var cookie in req.cookies) {
        if (cookie.name == 'token' && cookie.value.isNotEmpty) {
          return cookie.value;
        }
      }
    }

    if (allowTokenInQuery) {
      // A query that cannot be decoded is a 400, of req.queryParameters.
      var token = req.queryParameters['token'] as String?;
      if (token != null && token.isNotEmpty) return token;
    }

    return null;
  }

  /// Sets the `token` cookie to [jwt], that of [token], until it expires, in
  /// place of one that this instance set before, as by [logout]. One that the
  /// app set itself, as in a `tokenCallback`, is kept, unless [force].
  void _setTokenCookie(
    ResponseContext res,
    AuthToken token,
    String jwt, {
    bool force = false,
  }) {
    res.cookies.removeWhere(
      (c) => c.name == 'token' && (force || _ownCookies[c] == true),
    );
    if (res.cookies.any((c) => c.name == 'token')) return;

    var cookie = Cookie('token', jwt);
    var expiry = token.expiresAt;
    if (expiry == null && _jwtLifeSpan > 0) {
      // Not the default lifespan of protectCookie, but the longest that
      // browsers keep a cookie.
      expiry = DateTime.now().add(const Duration(days: 400));
    }
    if (expiry != null) {
      var left = expiry.difference(DateTime.now()).inMilliseconds;
      cookie
        ..maxAge = max(0, (left / 1000).ceil())
        ..expires = expiry;
    }
    _addOwnCookie(res, cookie);
  }

  /// Adds [cookie], protected, as one of this instance.
  void _addOwnCookie(ResponseContext res, Cookie cookie) {
    var own = protectCookie(cookie);
    _ownCookies[own] = true;
    res.cookies.add(own);
  }

  /// The lifespan of a JWT issued in place of [token]: the same, so that one
  /// of a short life cannot be exchanged for one of a longer, but at most
  /// [maxRenewedLifeSpan], also if [token] never expires.
  num _renewedLifeSpan(AuthToken token) {
    var lifeSpan = token.lifeSpan > -1 ? token.lifeSpan : -1;
    var longest = maxRenewedLifeSpan ?? _jwtLifeSpan;
    if (longest < 0) return lifeSpan;
    return lifeSpan < 0 ? longest : min(lifeSpan, longest);
  }

  /// Applies security protections to a [cookie]. Without a `maxAge` or
  /// `expires` of its own, it lasts as long as a JWT does by default.
  Cookie protectCookie(Cookie cookie) {
    if (secureCookies != false) {
      cookie.httpOnly = true;
      cookie.secure = true;
    }

    var lifeSpan = _jwtLifeSpan;
    if (lifeSpan > 0) {
      cookie.maxAge ??= lifeSpan ~/ 1000;
      cookie.expires ??= DateTime.now().add(Duration(milliseconds: lifeSpan));
    }

    cookie.domain ??= cookieDomain;
    cookie.path ??= cookiePath;
    cookie.sameSite ??= cookieSameSite;
    return cookie;
  }

  /// Exchanges a JWT that is still valid, or expired by no more than
  /// [reviveGracePeriod], for a new one, of the user it is of, who must still
  /// exist. The new one has the payload of the old, and its lifespan, up to
  /// [maxRenewedLifeSpan]. A JWT that cannot be revived is a `401`, as one
  /// that cannot authenticate a request: the client must sign in again.
  Future<Map<String, dynamic>> _reviveJwt(
    RequestContext req,
    ResponseContext res,
  ) async {
    try {
      return await _revive(req, res);
    } on AngelHttpException catch (e) {
      if (e.statusCode == 401) challenge(res);
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _revive(
    RequestContext req,
    ResponseContext res,
  ) async {
    var jwt = getJwt(req);

    if (jwt == null) {
      try {
        await req.parseBody();
        jwt = req.bodyAsMap['token']?.toString();
      } on FormatException {
        throw AngelHttpException.badRequest(message: 'Malformed body');
      }
    }

    if (jwt == null || jwt.isEmpty) {
      _log.warning('No JWT provided');
      throw AngelHttpException.notAuthenticated(message: 'No JWT provided');
    }

    var token = AuthToken.validate(jwt, _hs256);
    _checkIp(token, req);

    if (token.isExpired(DateTime.now().subtract(reviveGracePeriod))) {
      _log.warning('Expired JWT');
      throw AngelHttpException.notAuthenticated(message: 'Expired JWT.');
    }

    var user = await _userOf(token.userId, ofRequest: true);
    var revived = AuthToken(
      userId: token.userId,
      lifeSpan: _renewedLifeSpan(token),
      ipAddress: token.ipAddress,
      payload: token.payload,
    );
    var serialized = revived.serialize(_hs256);

    if (allowCookie) {
      _setTokenCookie(res, revived, serialized, force: true);
    }

    return {'data': user, 'token': serialized};
  }

  /// Attempts to authenticate a user using one or more strategies.
  ///
  /// [type] is a strategy name to try, or a `List` of such.
  ///
  /// If a strategy returns `null` or `false`, either the next one is tried,
  /// or a `401 Not Authenticated` is thrown, if it is the last one.
  ///
  /// Any other result is considered an authenticated user, and terminates the loop.
  ///
  /// Of a request that has a user already, as of its JWT, no strategy runs:
  /// the credentials it sent are not checked, and that user gets a new JWT, of
  /// the payload of the current one, and its lifespan, up to
  /// [maxRenewedLifeSpan]. After a [logout], a strategy does run; the request
  /// keeps its user, and the new one is of the next request, as of [login].
  ///
  /// If the `tokenCallback` throws, a new login is refused: the request has no
  /// user from then on, and every check of it is a 401, though the user stays
  /// registered in its container. A later login is of the next request.
  RequestHandler authenticate(Object type, [AngelAuthOptions<User>? opt]) {
    return (RequestContext req, ResponseContext res) async {
      var authOption = opt ?? AngelAuthOptions<User>();

      var names = <String>[];

      var arr = type is Iterable
          ? type.map((x) => x.toString()).toList()
          : [type.toString()];

      for (var t in arr) {
        var n = t
            .split(',')
            .map((s) => s.trim())
            .where((String s) => s.isNotEmpty)
            .toList();
        names.addAll(n);
      }

      for (var i = 0; i < names.length; i++) {
        var name = names[i];

        var strategy = strategies[name];
        if (strategy == null) {
          _log.severe('No strategy "$name" found.');
          throw ArgumentError('No strategy "$name" found.');
        }

        var reqContainer = req.container;
        if (reqContainer == null) {
          _log.warning('RequestContext.container is null');
        }

        // Of a request that was logged out, the credentials count.
        var existing = _find<_LoggedOut<User>>(req) == null
            ? _userOfRequest(req)
            : null;
        var hasExisting = existing != null;
        var result = hasExisting
            ? existing.$1
            : await strategy.authenticate(req, res, authOption);

        if (result == true) {
          return result;
        } else if (result != null && result != false) {
          var userId = await serializer(result);

          // The JWT that a user who is signed in already has.
          AuthToken? current;
          if (hasExisting) {
            current = _session(req)?.token;
            if (current?.userId != userId && reqContainer!.has<AuthToken>()) {
              current = reqContainer.make<AuthToken>();
            }
            if (current?.userId != userId) current = null;
          }

          // Create JWT
          var token = AuthToken(
            userId: userId,
            lifeSpan: current == null
                ? _jwtLifeSpan
                : _renewedLifeSpan(current),
            ipAddress: req.ip,
            // A copy, as the callback may change it, and then refuse.
            payload: current == null
                ? null
                : _copyOf(current.payload) as Map<String, dynamic>,
          );
          var jwt = token.serialize(_hs256);

          var cookies = Set<Cookie>.identity()..addAll(res.cookies);
          if (authOption.tokenCallback != null) {
            var type = User == dynamic ? result.runtimeType : User;
            if (reqContainer != null && _registeredUser(req, type) == null) {
              reqContainer.registerSingleton<User>(result);
            }

            // What it reads of the request, as its authorities, is of this
            // login, not of a JWT that it came with. The request is signed in
            // after it, as it may refuse the login.
            Object? r;
            try {
              r = await runZoned(
                () async =>
                    await authOption.tokenCallback!(req, res, token, result),
                zoneValues: {
                  _loginKey: (req, _Session<User>(result, result, token)),
                },
              );
            } catch (_) {
              if (!hasExisting) _keep(req, _Refused<User>());
              rethrow;
            }
            if (r != null) {
              // The next handler runs.
              if (r == true) await _signIn(req, token, result);
              if (!hasExisting) _emit(_onLogin, result);
              return r;
            }
            jwt = token.serialize(_hs256);
          }

          await _signIn(req, token, result);
          // Of a new login, once it is accepted, however it is answered; not
          // of a user who is signed in already.
          if (!hasExisting) _emit(_onLogin, result);

          // Unless the callback set one, as by a `login` of its own.
          if (allowCookie &&
              !res.cookies.any(
                (c) => c.name == 'token' && !cookies.contains(c),
              )) {
            _setTokenCookie(res, token, jwt);
          }

          // Options is not null
          if (authOption.callback != null) {
            return await authOption.callback!(req, res, jwt);
          }

          if (authOption.successRedirect?.isNotEmpty == true) {
            await res.redirect(authOption.successRedirect);
            return false;
          } else if (authOption.canRespondWithJson &&
              req.accepts('application/json')) {
            var user = hasExisting ? result : await deserializer(userId);
            return {'data': user, 'token': jwt};
          }

          return true;
        } else {
          // A strategy that answered the request itself, as with an error
          // page, or a redirect: no other is tried.
          if (!res.isOpen) return false;
          if (i < names.length - 1) continue;
          if (res.statusCode == 301 ||
              res.statusCode == 302 ||
              res.headers.containsKey('location')) {
            return false;
          } else if (authOption.failureRedirect != null) {
            await res.redirect(authOption.failureRedirect);
            return false;
          } else {
            _log.warning('Not authenticated');
            throw AngelHttpException.notAuthenticated();
          }
        }
      }
    };
  }

  /// Log a user in on-demand, of [token], which is trusted: verify one of a
  /// request first, as by [AuthToken.validate], since [AuthToken.parse] does
  /// not check its signature. Throws a 403 if its user does not exist.
  ///
  /// Of a request whose user is known already, as of its JWT, the request
  /// keeps that user and token: the new one is of the cookie, and so of the
  /// next request.
  Future login(AuthToken token, RequestContext req, ResponseContext res) async {
    var user = await _userOf(token.userId);
    await _signIn(req, token, user);
    if (allowCookie) _setTokenCookie(res, token, token.serialize(_hs256));
    _emit(_onLogin, user);
  }

  /// Log a user in on-demand, of [userId]. Throws a 403 if the user does
  /// not exist. As with [login], a request whose user is known already
  /// keeps that user; the new one is of the next request.
  Future loginById(
    String userId,
    RequestContext req,
    ResponseContext res,
  ) async {
    var user = await _userOf(userId);
    var token = AuthToken(
      userId: userId,
      lifeSpan: _jwtLifeSpan,
      ipAddress: req.ip,
    );
    await _signIn(req, token, user);
    if (allowCookie) _setTokenCookie(res, token, token.serialize(_hs256));
    _emit(_onLogin, user);
  }

  /// The user of [req], as its JWT has it, even if no handler asked for it
  /// yet, or `null` if it has none: no JWT, or one that cannot authenticate
  /// it, as an expired one. Any other error, as of a [deserializer] that
  /// fails, is logged, so that the user is still logged out.
  Future<User?> _userToLogOut(RequestContext req) async {
    var container = req.container;
    if (container == null) return null;
    if (_userOfRequest(req) case (var user,)) return user;
    // As requireAuthentication: of an app that this did not configure, or a
    // request of no JWT, there is no user to read.
    if (!container.has<Future<User>>() || getJwt(req) == null) return null;
    try {
      // After a login that was refused, whose user the container has, of the
      // JWT itself.
      return isRefused(req)
          ? (await container.make<_JwtResult<User>>().result).user
          : await container.makeAsync<User>();
    } on AngelHttpException catch (e) {
      if (e.statusCode == 401) return null;
      _log.warning('The user of a logout could not be read: $e');
      return null;
    } catch (e, st) {
      _log.warning('The user of a logout could not be read.', e, st);
      return null;
    }
  }

  /// Log an authenticated user out: the `token` cookie, if [allowCookie], is
  /// expired, so the browser drops it, and [onLogout] is told of the user,
  /// if the request has one, as of its JWT.
  ///
  /// The request keeps its user, for the handlers after it, but a later
  /// [authenticate] of it checks the credentials it sent.
  ///
  /// Without a `successRedirect`, the request goes on to the handlers after
  /// it, which answer it.
  ///
  /// A JWT is not revoked: one that was copied stays valid until it expires.
  RequestHandler logout([AngelAuthOptions<User>? options]) {
    return (RequestContext req, ResponseContext res) async {
      var user = await _userToLogOut(req);
      if (user != null) _emit(_onLogout, user);
      _keep(req, _LoggedOut<User>());

      if (allowCookie == true) {
        res.cookies.removeWhere((cookie) => cookie.name == 'token');
        _addOwnCookie(
          res,
          Cookie('token', '')
            ..maxAge = 0
            ..expires = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        );
      }

      if (options != null &&
          options.successRedirect != null &&
          options.successRedirect!.isNotEmpty) {
        await res.redirect(options.successRedirect);
      }

      // Of no handler after it, once it has redirected.
      return res.isOpen;
    };
  }
}

/// [authorities] of [user] and [token], as [AngelAuth._storedAuthoritiesOf]
/// keeps them.
class _StoredAuthorities<User> {
  final User user;
  final AuthToken token;
  final Authorities authorities;
  _StoredAuthorities(this.user, this.token, this.authorities);
}

/// The [owner] of a request, with the [token] that is theirs. The [user] is
/// the same one, as the token gives it, where a handler registered [owner]:
/// it has the roles.
class _Session<User> {
  final User owner;
  final User user;
  final AuthToken token;
  _Session(this.owner, this.user, this.token);
}

/// What the JWT of a request gives, or the 401 it fails with.
class _JwtResult<User> {
  final Future<_AuthResult<User>> result;
  _JwtResult(this.result);
}

/// That a `tokenCallback` refused a login of a request.
class _Refused<User> {}

/// A copy of [value], of the payload of a JWT, and of the lists and maps in it.
Object? _copyOf(Object? value) => switch (value) {
  Map<String, dynamic>() => <String, dynamic>{
    for (var MapEntry(:key, :value) in value.entries) key: _copyOf(value),
  },
  Map() => <dynamic, dynamic>{
    for (var MapEntry(:key, :value) in value.entries) key: _copyOf(value),
  },
  List() => <dynamic>[for (var item in value) _copyOf(item)],
  Set() => <dynamic>{for (var item in value) _copyOf(item)},
  _ => value,
};

/// That a request was logged out.
class _LoggedOut<User> {}

class _AuthResult<User> {
  final User user;
  final AuthToken token;

  _AuthResult(this.user, this.token);
}
