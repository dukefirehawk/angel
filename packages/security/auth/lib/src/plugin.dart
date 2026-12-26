import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:angel3_container/angel3_container.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';

import 'auth_token.dart';
import 'middleware/challenge.dart';
import 'authorities.dart';
import 'options.dart';
import 'request_user.dart';
import 'strategy.dart';

/// Handles authentication within an Angel application.
class AngelAuth<User> {
  final _log = Logger('AngelAuth');

  late Hmac _hs256;
  late int _jwtLifeSpan;

  // Broadcast, so that what no one listens to is not kept.
  final StreamController<User> _onLogin = StreamController<User>.broadcast(),
      _onLogout = StreamController<User>.broadcast();

  // Sync, so that a connection has the expiry of its new token at once. Never
  // closed, as an app that this configures after others shut down has
  // connections to close too.
  final StreamController<RequestContext> _onSessionChange =
      StreamController<RequestContext>.broadcast(sync: true);

  /// The apps that this instance configured, which have not shut down:
  /// [onLogin] and [onLogout] close once the last one does.
  int _apps = 0;

  /// The streams of which a dropped event was warned about, once each.
  final Set<StreamController<User>> _warnedClosed = {};
  final Random _random = Random.secure();
  final RegExp _rgxBearer = RegExp(r'^Bearer\s+(.+)$', caseSensitive: false);

  /// The default of `jwtLifeSpan`: one day, in milliseconds.
  static final int defaultJwtLifeSpan = const Duration(days: 1).inMilliseconds;

  /// The length of a `jwtKey` below which it is warned about: the bytes of a
  /// SHA-256, as RFC 7518 asks for.
  static const int _minKeyLength = 32;

  /// The longest that browsers keep a cookie.
  static const Duration _longestCookie = Duration(days: 400);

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
  /// Only applies if [allowCookie] is `true`. If you change it, change the
  /// `jwtKey` too: a browser keeps the cookies of the old one, which [logout]
  /// cannot expire.
  final String? cookieDomain;

  /// A path to restrict emitted cookies to.
  ///
  /// Only applies if [allowCookie] is `true`. If you change it, change the
  /// `jwtKey` too, as for [cookieDomain].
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
  ///
  /// The `token` cookie lasts that much longer than its JWT, so that a browser
  /// can still send it there. Elsewhere, an expired JWT signs no one in.
  final Duration reviveGracePeriod;

  /// The longest lifespan of a JWT that is issued in place of another, as at
  /// [reviveTokenEndpoint], in milliseconds; default: `jwtLifeSpan`. A JWT
  /// keeps its own lifespan if that is shorter. `-1` sets no limit.
  ///
  /// Raise it for JWTs that a `tokenCallback` gives a longer `lifeSpan`, as
  /// for "remember me", to keep that once renewed.
  final num? maxRenewedLifeSpan;

  /// The payload of a JWT that is issued in place of `token`, of `user`, as at
  /// [reviveTokenEndpoint], or by [authenticate] for a user who is signed in
  /// already; default: that of `token`, unchanged.
  ///
  /// Set it if the payload has roles, as of [Authorities.fromClaims], or
  /// anything else that may change: without it, a role taken away stays in
  /// every JWT that is renewed. An error it throws refuses the renewal.
  final FutureOr<Map<String, dynamic>> Function(User user, AuthToken token)?
  renewPayload;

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

  /// Fires with each request that gets a user, or another one, or a new
  /// token, or none, as of a JWT, [signIn], [login] or [logout].
  ///
  /// For code that keeps a request open, as `angel3_websocket` does, which
  /// closes a socket once its [currentToken] expires. A change that a listener
  /// makes itself is told once all have been told of the one before.
  ///
  /// It does not close, as [onLogin] does: cancel a subscription of an app that
  /// shuts down.
  Stream<RequestContext> get onSessionChange => _onSessionChange.stream;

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
  /// [defaultJwtLifeSpan], one day. `-1` makes JWTs valid for ever; any other
  /// below 0, or one that is infinite, throws an [ArgumentError], as does one of
  /// [maxRenewedLifeSpan].
  ///
  /// `jwtKey` signs the JWTs: give 32 random ASCII characters or more, of a
  /// secret. A shorter one is warned about, and an empty one, with which anyone
  /// could make a JWT, throws an [ArgumentError]. So is one with characters
  /// beyond Latin-1, of which only the low byte counts. Without one, it is
  /// random.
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
    this.renewPayload,
    this.authoritiesOf,
    this.roleHierarchy,
  }) : super() {
    for (var (name, value) in [
      ('jwtLifeSpan', jwtLifeSpan),
      ('maxRenewedLifeSpan', maxRenewedLifeSpan),
    ]) {
      if (value != null && (!value.isFinite || (value < 0 && value != -1))) {
        throw ArgumentError.value(
          value,
          name,
          'must be 0 or more, and finite, or -1 for no limit',
        );
      }
    }
    if (jwtKey != null && jwtKey.isEmpty) {
      throw ArgumentError.value(
        jwtKey,
        'jwtKey',
        'must not be empty, as anyone could make a JWT: is the environment '
            'variable of the key set?',
      );
    }
    if (jwtKey != null && jwtKey.length < _minKeyLength) {
      _log.warning(
        'The jwtKey has ${jwtKey.length} characters: one who guesses it can '
        'sign in as anyone. Use $_minKeyLength random ones or more.',
      );
    }
    if (jwtKey != null && jwtKey.codeUnits.any((unit) => unit > 0xff)) {
      _log.warning(
        'The jwtKey has characters beyond Latin-1, of which only the low byte '
        'counts, so it is easier to guess than it looks. Use random ASCII '
        'ones: that signs everyone out once.',
      );
    }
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

    // Not lazy singletons, as the user of a request may change, by a login or
    // a logout.
    appContainer.registerFactory<Future<_AuthResult<User>>>((container) async {
      var state = _state(container.make<RequestContext>());
      if (state == null) {
        if (_isJwtIgnored[container.make<RequestContext>()] == true) {
          throw AngelHttpException.notAuthenticated();
        }
        return container.make<_JwtResult<User>>().result;
      }
      // Signed in already, as by a login, whatever JWT it came with; or logged
      // out.
      var session = state.session;
      if (session == null) throw AngelHttpException.notAuthenticated();
      return _AuthResult(session.owner, session.token);
    });

    appContainer.registerFactory<Future<User>>(_futureUserOf);

    // Of the same user, or a 401. A `Future<User>` of the request is not asked
    // for its user, as it may wait for this itself.
    appContainer.registerFactory<Future<AuthToken>>((container) async {
      var req = container.make<RequestContext>();
      if (_sessionOfJwt(req) case var session?) return session.token;
      if (_userOfRequest(req) != null) return (await _sessionOf(req)).token;
      var result = await container.makeAsync<_AuthResult<User>>();
      // Of a user that a handler registered while the JWT was read, whose
      // it may not be.
      if (_state(req)?.session == null && _userOfRequest(req) != null) {
        return (await _sessionOf(req)).token;
      }
      return _tokenOfResult(result);
    });

    // Not a lazy singleton, which would keep the first result, even a 401,
    // for the life of the container: of a WebSocket, that of the socket,
    // which may sign in after a call refused for want of a user.
    appContainer.registerFactory<Future<Authorities>>(
      (container) => _storedAuthoritiesOf(container.make<RequestContext>()),
    );

    if (User != dynamic && appContainer.has<User>()) {
      _log.warning(
        'The container of the app has a $User, which is no user of a request: '
        'give AngelAuth a type of its own, as handlers that inject a $User '
        'may get that one.',
      );
    }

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

  /// The user of the request of [container]: the one it has already, as one
  /// that a handler registered, as the checks and [currentUser] have it, or
  /// that of its JWT, or a 401.
  Future<User> _futureUserOf(Container container) async {
    var known = _userOfRequest(container.make<RequestContext>());
    if (known != null) return known.$1;
    return _userOfJwt(container);
  }

  /// The user of the JWT of the request of [container], or the one that the
  /// request got while that was read, as of a login, or a 401: not of a login
  /// that may still be refused.
  Future<User> _userOfJwt(Container container) async {
    var req = container.make<RequestContext>();
    try {
      var result = await _resultFor(req);
      return _acceptedUser(req)?.$1 ?? result.user;
    } catch (_) {
      if (_acceptedUser(req) case (var user,)) return user;
      rethrow;
    }
  }

  /// The user and token of the JWT of [req], or those of its session, or a
  /// 401: not of a login that began while the caller waited for another, and
  /// may still be refused, but of what the request was before it.
  Future<_AuthResult<User>> _resultFor(RequestContext req) async {
    var container = req.container!, login = _loginMeanwhile(req);
    if (login == null) return container.makeAsync<_AuthResult<User>>();
    var state = login.before!.state;
    if (state?.session case var session?) {
      return _AuthResult(session.owner, session.token);
    }
    if (state != null || _isJwtIgnored[req] == true) {
      throw AngelHttpException.notAuthenticated();
    }
    return container.make<_JwtResult<User>>().result;
  }

  /// The login of [req] that may still be refused, if any, for code that
  /// waited for its user since before that: `null` if the `tokenCallback`
  /// logged the request out.
  _Session<User>? _loginMeanwhile(RequestContext req) =>
      isLoggedOut(req) ? null : _outerLogin(req);

  /// The user that [req] has already, if any, as [_userOfRequest]: that of
  /// before a login whose `tokenCallback` runs, unless that logged it out.
  (User,)? _acceptedUser(RequestContext req) {
    var login = _loginMeanwhile(req);
    return login == null ? _userOfRequest(req) : login.before!.user;
  }

  /// The token of [result], or a 401 if the JWT is not of its user.
  AuthToken _tokenOfResult(_AuthResult<User> result) =>
      result.token ?? (throw _notOfUser());

  /// Whom [req] is signed in as, or that it is logged out, once it is known:
  /// kept in its container, as its [User] is, so that a login of an action of
  /// a WebSocket, which runs in a scope of it, ends with the action.
  _State<User>? _state(RequestContext req) {
    var container = req.container;
    return container != null && container.has<_State<User>>()
        ? container.make<_State<User>>()
        : null;
  }

  /// The user registered for [req] as [type], if any: of a request that was
  /// logged out, only one registered since, if [type] is [User]. One of another
  /// type, which the app finds itself, is not logged out.
  @internal
  (Object,)? registeredUser(RequestContext req, Type type) {
    // An untyped AngelAuth cannot tell which types are of its users.
    var isOwn = User == dynamic || type == User;
    if (isOwn && isLoggedOut(req) && !_isRegisteredSince(req, type)) {
      return null;
    }
    return registeredFor(req, type);
  }

  /// Whether a [type] was registered for [req], which was logged out, since
  /// then: in the container that the logout was in, or in a scope of it, but
  /// not in one outside that, as of a logout of a scope.
  ///
  /// A factory counts too, as [logout] replaces those there were with its own,
  /// which are a `401`. But not of an untyped [AngelAuth], whose [logout]
  /// does not know the types that handlers registered users as.
  bool _isRegisteredSince(RequestContext req, Type type) => User == dynamic
      ? req.container!.hasSingletonUpTo(_State<User>, type)
      : req.container!.hasUpTo(_State<User>, type);

  /// Set in the zone of the `Future<User>` of a request, to the request, as it
  /// may read the user of the JWT itself.
  static final Object _findingKey = Object();

  /// The `Future<User>`s that gave no user, which are not awaited again: one
  /// that failed never ends in another error zone than that of its request,
  /// as that of a listener of a WebSocket.
  final Expando<bool> _foundNone = Expando('foundNone');

  /// The registration of the last `Future<User>` of a request that gave no
  /// user, which is not asked again once the request has the user of its JWT.
  /// Another, registered since, or in a scope, is.
  final Expando<Object> _hasNoOther = Expando('hasNoOther');

  /// The session of [req], if its user is only that of the JWT it came with,
  /// as once a handler read its [AuthToken]: a `Future<User>` that a handler
  /// registered goes before it, and [findUser] has not asked it yet.
  _Session<User>? _sessionOfJwt(RequestContext req) {
    var session = _state(req)?.session;
    if (session == null || !session.isOfJwt) return null;
    if (_hasNoOther[req] case var asked?) {
      if (req.container!.registrationOf<Future<User>>() == asked) return null;
    }
    var known = _userOfRequest(req);
    return known != null && identical(known.$1, session.owner) ? session : null;
  }

  /// Finds the user of a `Future<User>` that a handler registered for [req],
  /// as by an API key, which goes before its JWT, and makes it that of the
  /// request, as the checks and hooks do. None is of `null`, or of a `401`, or
  /// one registered before a [logout]. Any other error, as of a database that
  /// is down, is thrown. Returns whether the request has a user.
  ///
  /// A request that has a user already, as of a login, also one made meanwhile,
  /// keeps it. That of its JWT, as once a handler read its [AuthToken], gives
  /// way to the one found, and so does the JWT, if it is of another user. A
  /// login made meanwhile that may still be refused does not count: whether
  /// the request had a user before it is returned.
  ///
  /// For code that reads [currentUser] before any check, as `angel3_websocket`
  /// does before it upgrades a request.
  Future<bool> findUser(RequestContext req) async =>
      await _findUser(req) != null;

  /// The user of [req], as [findUser] finds it, or `null`: if a login that may
  /// still be refused began meanwhile, that of before it, which the request
  /// itself does not have then.
  Future<(User,)?> _findUser(RequestContext req) async {
    var ofJwt = _sessionOfJwt(req);
    if (ofJwt == null && isSignedIn(req)) return _userOfRequest(req);
    var before = _state(req);
    if (User == dynamic ||
        (isLoggedOut(req) && !_isRegisteredSince(req, Future<User>)) ||
        identical(Zone.current[_findingKey], req) ||
        !isRegisteredFor(req, Future<User>)) {
      return ofJwt == null ? null : (ofJwt.owner,);
    }
    User? user;
    Future<User>? finding;
    var registration = req.container!.registrationOf<Future<User>>();
    try {
      var found = finding = runZoned<Future<User>>(
        () => req.container!.make<Future<User>>(),
        zoneValues: {_findingKey: req},
      );
      if (_foundNone[found] == true) return _userOfRequest(req);
      user = await found;
    } on AngelHttpException catch (e) {
      if (e.statusCode != 401) rethrow;
    }
    if (user == null) {
      if (finding != null) _foundNone[finding] = true;
      _hasNoOther[req] = registration;
      return _acceptedUser(req);
    }
    // Of the JWT, which the `Future<User>` may have read itself.
    var isSame = false;
    if (_sessionOfJwt(req) case var session?) {
      isSame = await serializer(user) == session.token.userId;
    }
    // Got another meanwhile, as by a login, whose token would be of another
    // user.
    if (_loginMeanwhile(req) case var login?) {
      // Not registered, in place of the user of the login: it is asked for
      // again if that is refused.
      var (:state, user: known, token: _) = login.before!;
      if (known != null && !(state?.session?.isOfJwt ?? false)) return known;
      var isOut = state != null && state.isLoggedOut;
      return isOut && !identical(state, before) ? null : (user,);
    }
    ofJwt = _sessionOfJwt(req);
    if (ofJwt == null && isSignedIn(req)) return _userOfRequest(req);
    // Logged out meanwhile: it is of before that.
    if (isLoggedOut(req) && !identical(_state(req), before)) return null;
    req.container!.replaceSingleton<User>(user, overridable: true);
    if (ofJwt != null) _leaveJwt(req, user, ofJwt, isSame: isSame);
    return (user,);
  }

  /// Makes [user], that [findUser] found, the one of the session of the JWT of
  /// [req], [ofJwt], or ends that session, if the JWT is not of the same one:
  /// its token, roles and expiry are not of [user].
  void _leaveJwt(
    RequestContext req,
    User user,
    _Session<User> ofJwt, {
    required bool isSame,
  }) {
    var container = req.container!, login = _state(req)?.login;
    if (isSame) {
      container.replaceSingleton<_State<User>>(
        _State(_Session(user, user, ofJwt.token), login: login),
      );
      return;
    }
    container.replaceSingleton<_State<User>>(
      _State(null, login: login, isLoggedOut: false),
    );
    if (identical(_tokenIn(container), ofJwt.token)) {
      container.unregisterSingleton<AuthToken>();
      // One of a scope around this.
      if (isRegisteredFor(req, AuthToken)) {
        container.replaceFactory<AuthToken>(
          (_) => throw AngelHttpException.notAuthenticated(),
        );
      }
    }
    // A factory would read the JWT again, which does not count now.
    _replaceFutureUser(req);
    _sessionChanged(req);
  }

  /// The user of [req], of its JWT if it has none yet, or a 401.
  @internal
  Future<User> userOf(RequestContext req) async {
    if (await _findUser(req) case (var user,)) return user;
    return _userOfJwt(req.container!);
  }

  /// Whether [req] has a user, as [userOf] gives it: `false` if it sent no JWT
  /// either. One that is not valid is a 401.
  @internal
  Future<bool> hasUser(RequestContext req) async {
    if (await _findUser(req) != null) return true;
    if (getJwt(req) == null) return false;
    await _userOfJwt(req.container!);
    return true;
  }

  /// Whether [req] is signed in, without reading its JWT.
  @internal
  bool isSignedIn(RequestContext req) => _userOfRequest(req) != null;

  /// The user that [req] has already, as of a login, or one that a handler
  /// registered in its container, or `null`: its JWT is not read, and a user
  /// in the container of the app does not count.
  ///
  /// With `req.container!.makeAsync<User>()`, a handler gets the user of the
  /// JWT too.
  User? currentUser(RequestContext req) => _userOfRequest(req)?.$1;

  /// The token that [req] is signed in with, or `null`: its JWT is not read.
  /// Of a request whose user a handler registered, the token it registered.
  AuthToken? currentToken(RequestContext req) {
    return _state(req)?.session?.token ?? _registeredToken(req);
  }

  /// The token in the container of [req], if any: of a request that was
  /// logged out, only one registered since, as [registeredUser].
  AuthToken? _registeredToken(RequestContext req) {
    var container = req.container;
    if (container == null) return null;
    if (isLoggedOut(req) && !_isRegisteredSince(req, AuthToken)) return null;
    return _tokenIn(container);
  }

  /// The token in [container], if any: none of a factory that is a `401`, as
  /// that of [logout].
  AuthToken? _tokenIn(Container container) {
    if (!container.has<AuthToken>()) return null;
    try {
      return container.make<AuthToken>();
    } on AngelHttpException catch (e) {
      if (e.statusCode != 401) rethrow;
      return null;
    }
  }

  /// The requests that [onSessionChange] is to be told of, while it is told
  /// of another.
  final Queue<RequestContext> _changed = Queue();
  bool _isTelling = false;

  void _sessionChanged(RequestContext req) {
    _changed.add(req);
    // Of a listener, which changes a session itself: told of after this.
    if (_isTelling) return;
    _isTelling = true;
    try {
      while (_changed.isNotEmpty) {
        var next = _changed.removeFirst();
        _onSessionChange.add(next);
      }
    } finally {
      _isTelling = false;
    }
  }

  /// Whether [req] was logged out, by [logout], and has not signed in since:
  /// the JWT it came with does not count.
  bool isLoggedOut(RequestContext req) {
    var state = _state(req);
    return state != null && state.isLoggedOut;
  }

  /// Makes [user] and [token] those of [req], in place of any it has, also
  /// after a [logout]. They are trusted: verify a JWT first, by
  /// [AuthToken.validate], which checks its signature, [AuthToken.isExpired],
  /// and, if [enforceIp], its [AuthToken.ipAddress].
  ///
  /// Handlers may register a [User] of their own in place of [user]. It is kept
  /// if [token] is of the same one, as a renewed JWT is, but its roles are
  /// those of [user]. An [AuthToken] that they register is what handlers
  /// inject, but the roles and the expiry are those of [token]: to change them,
  /// call this again.
  ///
  /// It sets no cookie, and does not tell [onLogin]: for code that signs a
  /// connection in itself, as `angel3_websocket` does. To log a user in over
  /// HTTP, use [login] or [loginById].
  void signIn(RequestContext req, AuthToken token, User user) {
    var container = _containerOf(req);
    var state = _state(req);
    var isKept = false, owner = user;
    if (state?.session case var session?) {
      var type = _typeOf(session.owner);
      isKept =
          session.token.userId == token.userId &&
          type == _typeOf(user) &&
          container.hasSingleton(type) &&
          // Of a handler: not the one that a sign-in registered.
          !identical(container.make(type), session.user);
      if (isKept) {
        owner = container.make(type) as User;
      } else {
        container.unregisterSingleton(type);
      }
    }
    if (!isKept) container.replaceSingleton<User>(user, overridable: true);
    container
      ..replaceSingleton<AuthToken>(token, overridable: true)
      ..replaceSingleton<_State<User>>(
        _State(_Session(owner, user, token), login: state?.login),
      );
    _replaceFutureUser(req);
    _sessionChanged(req);
  }

  /// Has a `Future<User>` that a handler registered for [req], as by an API
  /// key, give the user of a login, which it would hide from the handlers that
  /// inject a [User], until that login is refused, if it is.
  void _replaceFutureUser(RequestContext req) {
    if (!isRegisteredFor(req, Future<User>)) return;
    // One that it made already is put back by the undo of [_begin].
    req.container!.unregisterSingleton<Future<User>>();
    var undo = req.container!.replaceFactory<Future<User>>(_futureUserOf);
    _pendingLogin(req)?.undos.add(undo);
  }

  Container _containerOf(RequestContext req) {
    var container = req.container;
    if (container == null) {
      _log.severe('RequestContext.container is null');
      throw StateError(
        'RequestContext.container is not set. All authentication will fail.',
      );
    }
    return container;
  }

  /// The type that [user] is registered as: [User], or, of an untyped
  /// [AngelAuth], its runtime type.
  Type _typeOf(User user) => User == dynamic ? user.runtimeType : User;

  /// The user that [req] has already, if any.
  (User,)? _userOfRequest(RequestContext req) {
    if (User == dynamic) {
      var session = _state(req)?.session;
      return session == null ? null : (session.owner,);
    }
    var known = registeredUser(req, User);
    return known == null ? null : (known.$1 as User,);
  }

  /// Makes [user] and [token] those of the request, both or neither: a
  /// request that has a user keeps it, and gets [token] only if it has none of
  /// its own, and [token] is of the same user. [isOfJwt] if they are of the
  /// JWT that the request came with, and not of a login: a login or a logout
  /// made while that was read goes before it, and so does an
  /// [ignoreRequestJwt].
  ///
  /// [then] runs in the same step as that, so that no logout comes between.
  Future<void> _signIn(
    RequestContext req,
    AuthToken token,
    User user, {
    bool isOfJwt = false,
    void Function()? then,
  }) async {
    var container = _containerOf(req);
    // The JWT is only read of a request that has no state yet.
    bool isLate() =>
        isOfJwt && (_state(req) != null || _isJwtIgnored[req] == true);
    if (isLate()) return;
    var type = _typeOf(user);
    (User,)? known;
    var isSame = true;
    while (true) {
      known = _userOfRequest(req);
      if (known == null) {
        var registered = registeredUser(req, type);
        if (registered != null) known = (registered.$1 as User,);
      }
      isSame = true;
      if (known == null || identical(known.$1, user)) break;
      // The registration, as a factory makes another user each time.
      var state = _state(req);
      var registration = container.registrationOf<User>(type);
      isSame = await serializer(known.$1) == token.userId;
      if (isLate()) return;
      // Otherwise it has another user since, or none, as of a logout.
      if (identical(_state(req), state) &&
          container.registrationOf<User>(type) == registration) {
        break;
      }
    }
    if (isSame) _startSession(req, token, user, known, isOfJwt: isOfJwt);
    then?.call();
  }

  /// Makes [token] that of [req], with [user], or the one [known] of it
  /// already, who is the same.
  void _startSession(
    RequestContext req,
    AuthToken token,
    User user,
    (User,)? known, {
    required bool isOfJwt,
  }) {
    var container = req.container!, owner = user;
    if (known == null) {
      container.replaceSingleton<User>(user);
    } else {
      owner = known.$1;
      var session = _state(req)?.session;
      if (session != null && identical(session.owner, owner)) {
        if (!isOfJwt) _replaceFutureUser(req);
        // The token of a `tokenCallback` that logs its user in with its own.
        if (!session.isPending) return;
        session.token = session.issued = token;
        container.replaceSingleton<AuthToken>(token);
        _sessionChanged(req);
        return;
      }
    }
    container.replaceSingleton<_State<User>>(
      _State(
        _Session(owner, user, token, isOfJwt: isOfJwt && known == null),
        login: _state(req)?.login,
      ),
    );
    // A handler may have registered the token of its user, too.
    if (known == null || _tokenIn(container)?.userId != token.userId) {
      container.replaceSingleton<AuthToken>(token);
    }
    // One that reads the JWT itself goes before the user of the JWT.
    if (!isOfJwt) _replaceFutureUser(req);
    _sessionChanged(req);
  }

  /// Makes [user] and [token] those of the request, in place of any it has,
  /// for a login that is not accepted yet, and returns what undoes that.
  void Function() _begin(
    RequestContext req,
    ResponseContext res,
    AuthToken token,
    User user, {
    required bool isNew,
  }) {
    var container = req.container!;
    var types = {
      _typeOf(user),
      Future<User>,
      AuthToken,
      _State<User>,
      _JwtResult<User>,
    };
    // Not a user that a lazy singleton of the app made for the request, which
    // would be taken for one registered for it when put back.
    bool isKept(Type type) =>
        container.hasSingleton(type) &&
        (type != _typeOf(user) || isRegisteredFor(req, type));
    var before = {
      for (var type in types)
        type: isKept(type)
            ? (container.make(type), overridable: container.isOverridable(type))
            : null,
    };
    var cookies = [...res.cookies];

    var current = _state(req)?.session;
    var login = _Session(
      user,
      !isNew && identical(current?.owner, user) ? current!.user : user,
      token,
      isPending: true,
      outer: _pendingLogin(req),
      before: (
        state: _state(req),
        user: _userOfRequest(req),
        token: container.hasSingleton(AuthToken) ? _registeredToken(req) : null,
      ),
    );
    container
      ..replaceSingleton<User>(user)
      ..replaceSingleton<_State<User>>(_State(login, login: login));
    // Otherwise none, as the `tokenCallback` may register it itself.
    if (container.has<AuthToken>()) {
      container.replaceSingleton<AuthToken>(token);
    }
    _replaceFutureUser(req);

    return () {
      for (var undo in login.undos.reversed) {
        undo();
      }
      // Of another type, if the callback logged another user in.
      if (_state(req)?.session case var session?) {
        var type = _typeOf(session.owner);
        if (!types.contains(type)) container.unregisterSingleton(type);
      }
      for (var MapEntry(key: type, :value) in before.entries) {
        // Read again: one that finished during the login signed nobody in.
        var isReread =
            type == (_JwtResult<User>) && before[_State<User>] == null;
        if (value == null || isReread) {
          container.unregisterSingleton(type);
        } else {
          container.replaceSingleton<dynamic>(
            value.$1,
            as: type,
            overridable: value.overridable,
          );
        }
      }

      // The cookies that this instance set since are of the login; those of
      // the app are its own.
      bool isOwn(Cookie cookie) => _ownCookies[cookie] == true;
      res.cookies.removeWhere((c) => isOwn(c) && !cookies.contains(c));
      for (var cookie in cookies.where(isOwn)) {
        if (!res.cookies.contains(cookie)) res.cookies.add(cookie);
      }
      _sessionChanged(req);
    };
  }

  /// The login of [req] whose `tokenCallback` runs, and may refuse it, if
  /// any, even if the callback logged the user out since.
  _Session<User>? _pendingLogin(RequestContext req) {
    var login = _state(req)?.login;
    while (login != null && !login.isPending) {
      login = login.outer;
    }
    return login;
  }

  /// The first login of [req] that may still be refused, if any, whose
  /// `tokenCallback` may have made others: what the request was before it is
  /// what it is again if it is refused.
  _Session<User>? _outerLogin(RequestContext req) {
    _Session<User>? first;
    for (var login = _state(req)?.login; login != null; login = login.outer) {
      if (login.isPending) first = login;
    }
    return first;
  }

  /// Ends [login], that [_begin] began for [req], as accepted, and tells
  /// [onLogin] and [onLogout] of those that its callbacks made.
  void _accept(RequestContext req, _Session<User> login) {
    login
      ..isPending = false
      ..before = null;
    for (var (stream, user) in login.events) {
      _tell(req, stream, user);
    }
    // Of a login around it, which may still be refused.
    _pendingLogin(req)?.undos.addAll(login.undos);
    // Of a callback that logged the user out, no more.
    if (identical(_state(req)?.session, login)) _sessionChanged(req);
  }

  /// Returns what puts [res] back as it is now, once a login is refused: its
  /// `callback` may have given the JWT to the client, in any form, in its body,
  /// a header or a cookie. The `token` cookies are those of the login.
  void Function() _restoring(ResponseContext res) {
    bool isOwn(Cookie cookie) => _ownCookies[cookie] == true;
    var status = res.statusCode;
    var headers = {...res.headers};
    var cookies = [...res.cookies.where((cookie) => !isOwn(cookie))];
    // The bytes, as the callback may have written others in their place.
    var buffered = res.buffer?.toBytes();
    var queued = res.unsentLength - (buffered?.length ?? 0);

    return () {
      res
        ..statusCode = status
        ..discardUnsent(keep: queued, reopen: true);
      if (buffered != null) res.buffer!.add(buffered);
      res.headers
        ..clear()
        ..addAll(headers);
      // After the undo of the login, which put back its own.
      var own = res.cookies.where(isOwn).toList();
      res.cookies
        ..clear()
        ..addAll(cookies)
        ..addAll(own);
    };
  }

  /// Gives [req] the token of [login] once its `tokenCallback` is done, or
  /// [login] the one that this registered.
  void _keepToken(RequestContext req, _Session<User> login) {
    if (!identical(_state(req)?.session, login)) return;
    var container = req.container!;
    var token = _tokenIn(container);
    if (token == null) {
      container.registerSingleton<AuthToken>(login.token);
    } else if (token.userId == login.token.userId) {
      // Of one that the callback registered.
      login.token = token;
    }
  }

  /// Tells [stream] of [user], once the login of [req] that is not accepted
  /// yet, if any, is: if it is refused, what its callback did is undone.
  void _tell(RequestContext req, StreamController<User> stream, User user) {
    var login = _pendingLogin(req);
    if (login == null) {
      _emit(stream, user);
    } else {
      login.events.add((stream, user));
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
    var session = await _sessionOf(req);
    var stored = _storedAuthorities[req];
    if (stored != null &&
        !session.isPending &&
        identical(stored.owner, session.owner) &&
        identical(stored.user, session.user) &&
        identical(stored.token, session.token)) {
      return stored.authorities;
    }
    var token = session.token, isPending = session.isPending;
    var authorities = await _authoritiesOf(session.user, token);
    if (!isPending) {
      _storedAuthorities[req] = _StoredAuthorities(
        session.owner,
        session.user,
        token,
        authorities,
      );
    }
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

  /// The user of [req] and their token. A token is of no other user than its
  /// own, as one that a handler registered: that is a 401.
  Future<_Session<User>> _sessionOf(RequestContext req) async {
    var container = req.container!;
    var known = _userOfRequest(req);
    if (known == null || _sessionOfJwt(req) != null) {
      var found = await _findUser(req);
      if (_loginMeanwhile(req) case var login?) {
        return _sessionBefore(req, login, found);
      }
      if (found != null) known = _userOfRequest(req);
    }

    // The session, unless the request has got another user since, as a
    // WebSocket that signs in.
    _Session<User>? current() {
      var session = _state(req)?.session;
      return session != null &&
              (known == null || identical(known.$1, session.owner))
          ? session
          : null;
    }

    var session = current();
    var registered = _registeredToken(req);
    if (session == null && (known == null || registered == null)) {
      // Of its JWT, which starts a session, if it is of the same user.
      var result = await container.makeAsync<_AuthResult<User>>();
      // Of a login that began while it was read, and may be refused.
      if (known == null && _outerLogin(req) != null) {
        var token = _tokenOfResult(result);
        return _outerLogin(req)!.before!.state?.session ??
            _Session(result.user, result.user, token);
      }
      session = current();
    }
    if (session != null) {
      // Of an object that a handler registered, whose ID [signIn] did not check.
      if (identical(session.owner, session.user) ||
          session.isPending ||
          await serializer(session.owner) == session.token.userId) {
        return session;
      }
      known = null;
    }

    // Of a user and a token that others registered.
    if (known != null) {
      var token = registered ?? _registeredToken(req);
      if (token != null && await serializer(known.$1) == token.userId) {
        return _Session(known.$1, known.$1, token);
      }
    }
    _log.warning('The JWT is not of the user of the request');
    throw _notOfUser();
  }

  /// As [_sessionOf], of [req] as it was before [login], which began while
  /// [found], its user then, was looked for, and may still be refused. Once the
  /// login has ended, that of what the request is since.
  Future<_Session<User>> _sessionBefore(
    RequestContext req,
    _Session<User> login,
    (User,)? found,
  ) async {
    // Of another login since, if that may be refused too.
    Future<_Session<User>> again() => switch (_loginMeanwhile(req)) {
      null => _sessionOf(req),
      var next => _sessionBefore(req, next, found),
    };

    var (:state, user: _, token: registered) = login.before!;
    var session = state?.session;
    if (found == null || (session == null && registered == null)) {
      _AuthResult<User> result;
      try {
        result = await _resultFor(req);
      } catch (_) {
        if (identical(_loginMeanwhile(req), login)) rethrow;
        return again();
      }
      if (!identical(_loginMeanwhile(req), login)) return again();
      session = _Session(result.user, result.user, _tokenOfResult(result));
    }
    if (found == null) return session!;
    var (user,) = found;
    var token = session?.token ?? registered!;
    if (await serializer(user) != token.userId) throw _notOfUser();
    return session != null && identical(session.owner, user)
        ? session
        // Of a JWT read before, the roles are of the user found, as of
        // [_leaveJwt].
        : _Session(
            user,
            state?.session == null ? session?.user ?? user : user,
            token,
          );
  }

  AngelHttpException _notOfUser() => AngelHttpException.notAuthenticated(
    message: 'The JWT is not of the user of the request.',
  );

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
      await _signIn(req, token, user, isOfJwt: true);
      // While it was read, the request may have signed in as another, or was
      // logged out, or the JWT was ignored: it does not count then.
      if (isLoggedOut(req)) throw AngelHttpException.notAuthenticated();
      // Not of a login that may still be refused, nor after it, as its
      // `tokenCallback` may wait for this: of what the request was before.
      var login = _outerLogin(req);
      var state = login == null ? _state(req) : login.before!.state;
      if (state?.session case var session?) {
        return _AuthResult(session.owner, session.token);
      }
      if (state != null || _isJwtIgnored[req] == true) {
        throw AngelHttpException.notAuthenticated();
      }
      if (login?.before!.user case (var known,)) {
        var isSame = await serializer(known) == token.userId;
        return _AuthResult(known, isSame ? token : null);
      }
      return _AuthResult(user, token);
    }

    return null;
  }

  /// Makes the JWT of [req] not count: a later resolution of its user, as by
  /// the checks and hooks of this instance, finds none, and is a `401`, as
  /// of a request without a JWT, also if the JWT is still being read. A request
  /// that is signed in already, as by a login or by that JWT, stays so. One
  /// whose user a handler registered keeps that user, without the roles of the
  /// JWT.
  ///
  /// For a request whose JWT should not be trusted, such as the `token`
  /// cookie of a WebSocket's upgrade request, which a browser sends to a
  /// socket that another site opens too.
  void ignoreRequestJwt(RequestContext req) => _isJwtIgnored[req] = true;

  /// The requests of [ignoreRequestJwt].
  final Expando<bool> _isJwtIgnored = Expando('isJwtIgnored');

  /// Retrieves a JWT from a request, if any was sent at all: of a `Bearer`
  /// `Authorization` header, or else of the `token` cookie, if
  /// [allowCookie], or of the `token` query parameter, if
  /// [allowTokenInQuery].
  ///
  /// A cookie whose JWT can sign no one in, as one that has expired, or is of
  /// another key or IP address, gives way to the query parameter: a browser
  /// keeps sending it. It does not if it can still be revived, within the
  /// [reviveGracePeriod], and the JWT of the query cannot.
  ///
  /// With an `Authorization` header of another scheme, as Basic, it is
  /// `null`, even if the request has the cookie or the query parameter. With
  /// several of those headers, it throws a 400.
  String? getJwt(RequestContext req) {
    // Other schemes (e.g. Basic) are for the strategies.
    if (authorizationOf(req) != null) return _bearerJwt(req);

    var ofCookie = _cookieJwt(req);
    if (ofCookie != null &&
        !(allowTokenInQuery && _isUnusable(req, ofCookie))) {
      return ofCookie;
    }

    if (allowTokenInQuery) {
      // A query that cannot be decoded is a 400, of req.queryParameters.
      var token = req.queryParameters['token'] as String?;
      if (token != null &&
          token.isNotEmpty &&
          (ofCookie == null || _replacesCookie(req, token, ofCookie))) {
        return token;
      }
    }

    return ofCookie;
  }

  /// The JWT of a `Bearer` `Authorization` header of [req], if any.
  String? _bearerJwt(RequestContext req) {
    var header = authorizationOf(req);
    return header == null
        ? null
        : _rgxBearer.firstMatch(header)?.group(1)?.trim();
  }

  /// The JWT of the `token` cookie of [req], if any. A browser sends several if
  /// the [cookiePath] or [cookieDomain] was changed: of those that can sign
  /// their user in, or else that can be revived, the one issued last, as of the
  /// latest login, or else the first.
  String? _cookieJwt(RequestContext req) {
    if (!allowCookie) return null;
    var jwts = [
      for (var cookie in req.cookies)
        if (cookie.name == 'token' && cookie.value.isNotEmpty) cookie.value,
    ];
    if (jwts.length < 2) return jwts.firstOrNull;
    return _latestOf(jwts.where((jwt) => !_isUnusable(req, jwt))) ??
        _latestOf(jwts.where((jwt) => _isRevivable(req, jwt))) ??
        jwts.first;
  }

  /// The one of [jwts], which are valid, that was issued last, if any: of those
  /// of the same second, the last, as a browser sends older cookies first.
  String? _latestOf(Iterable<String> jwts) {
    String? latest;
    DateTime? issuedAt;
    for (var jwt in jwts) {
      var at = AuthToken.validate(jwt, _hs256).issuedAt;
      if (issuedAt == null || !at.isBefore(issuedAt)) {
        latest = jwt;
        issuedAt = at;
      }
    }
    return latest;
  }

  /// Whether [jwt] can be exchanged for a new one by [req], if its user still
  /// exists.
  bool _isRevivable(RequestContext req, String jwt) =>
      !_isUnusable(req, jwt, DateTime.now().subtract(reviveGracePeriod));

  /// Whether [jwt], which a client sent beside a cookie of [ofCookie], which
  /// signs no one in, goes before it: not if only the cookie can be revived.
  bool _replacesCookie(RequestContext req, String jwt, String ofCookie) =>
      _isRevivable(req, jwt) || !_isRevivable(req, ofCookie);

  /// Whether [jwt] can sign no one in to [req], whoever its user is: one that
  /// has expired at [now] (default: now), is malformed, or is of another key or
  /// IP address.
  bool _isUnusable(RequestContext req, String jwt, [DateTime? now]) {
    try {
      var token = AuthToken.validate(jwt, _hs256);
      return token.isExpired(now) || (enforceIp && req.ip != token.ipAddress);
    } on AngelHttpException {
      return true;
    }
  }

  /// Whether the JWT of [req], as [getJwt] reads it, is that of a `token`
  /// cookie, which a browser keeps sending, also if it signs no one in.
  @internal
  bool isJwtOfCookie(RequestContext req) {
    if (authorizationOf(req) != null) return false;
    var ofCookie = _cookieJwt(req);
    return ofCookie != null && getJwt(req) == ofCookie;
  }

  /// Sets the `token` cookie to [jwt], that of [token], until it can no longer
  /// be revived, [reviveGracePeriod] after it expires, in place of one that
  /// this instance set before, as by [logout]. One that the app set itself, as
  /// in a `tokenCallback`, is kept, unless [force].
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
    var longest = DateTime.now().add(_longestCookie);
    var expiry = token.expiresAt;
    // Not after the longest, as one of a long lifespan may have no later date.
    if (expiry != null && expiry.isBefore(longest)) {
      expiry = expiry.add(reviveGracePeriod);
    }
    if (expiry == null ? _jwtLifeSpan > 0 : expiry.isAfter(longest)) {
      // Not the default lifespan of protectCookie.
      expiry = longest;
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
    var lifeSpan = token.lifeSpan;
    var longest = maxRenewedLifeSpan ?? _jwtLifeSpan;
    if (longest == -1) return lifeSpan;
    return lifeSpan == -1 ? longest : min(lifeSpan, longest);
  }

  /// The payload of a JWT issued in place of [token], of [user]: a copy, as a
  /// `tokenCallback` may change it, and then refuse.
  Future<Map<String, dynamic>> _renewedPayload(
    User user,
    AuthToken token,
  ) async {
    var payload = _copyOf(token.payload) as Map<String, dynamic>;
    if (renewPayload case var renew?) {
      var old = AuthToken(
        userId: token.userId,
        lifeSpan: token.lifeSpan,
        issuedAt: token.issuedAt,
        ipAddress: token.ipAddress,
        payload: payload,
      );
      payload = _copyOf(await renew(user, old)) as Map<String, dynamic>;
    }
    return payload;
  }

  /// Applies security protections to a [cookie]. Without a `maxAge` or
  /// `expires` of its own, it lasts as long as a JWT does by default.
  Cookie protectCookie(Cookie cookie) {
    if (secureCookies != false) {
      cookie.httpOnly = true;
      cookie.secure = true;
    }

    var lifeSpan = min(_jwtLifeSpan, _longestCookie.inMilliseconds);
    // Both or neither, as browsers have `Max-Age` go before `Expires`.
    if (lifeSpan > 0 && cookie.maxAge == null && cookie.expires == null) {
      cookie
        ..maxAge = lifeSpan ~/ 1000
        ..expires = DateTime.now().add(Duration(milliseconds: lifeSpan));
    }

    cookie.domain ??= cookieDomain;
    cookie.path ??= cookiePath;
    cookie.sameSite ??= cookieSameSite;
    return cookie;
  }

  /// Exchanges a JWT that is still valid, or expired by no more than
  /// [reviveGracePeriod], for a new one, of the user it is of, who must still
  /// exist. The new one has the payload of the old, or of [renewPayload], and
  /// its lifespan, up to
  /// [maxRenewedLifeSpan]. A JWT that cannot be revived is a `401`, as one
  /// that cannot authenticate a request: the client must sign in again.
  ///
  /// The `token` cookie is set to the new one, but not if the old one came in a
  /// form, or in the query without a JSON body, as another site can send those.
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
    } else if (isJwtOfCookie(req) && _isUnusable(req, jwt)) {
      // Gives way to one that the client sent itself, if any, unless only the
      // cookie can be revived: a body that cannot be read has none.
      try {
        await req.parseBody();
        var ofBody = req.bodyAsMap['token']?.toString();
        if (ofBody != null &&
            ofBody.isNotEmpty &&
            _replacesCookie(req, ofBody, jwt)) {
          jwt = ofBody;
        }
      } on FormatException catch (e) {
        _log.fine('The body of a renewal could not be read', e);
      } on AngelHttpException catch (e) {
        _log.fine('The body of a renewal could not be read', e);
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
      payload: await _renewedPayload(user, token),
    );
    var serialized = revived.serialize(_hs256);

    if (allowCookie) {
      if (_isSentByOwnSite(req, jwt)) {
        _setTokenCookie(res, revived, serialized, force: true);
      } else {
        _log.fine('No cookie of a JWT that a form of another site may send');
      }
    }

    return {'data': user, 'token': serialized};
  }

  /// Whether no other site can have a browser send [jwt] with [req], as with
  /// a form, to sign a visitor in to an account of its own: not one of the body
  /// or the query, unless its content type is one that a browser asks the app
  /// for first, by a CORS preflight, as JSON.
  bool _isSentByOwnSite(RequestContext req, String jwt) =>
      // Not any header: a browser adds one of Basic to a form itself.
      _bearerJwt(req) == jwt ||
      _cookieJwt(req) == jwt ||
      !const {
        'application/x-www-form-urlencoded',
        'multipart/form-data',
        'text/plain',
      }.contains(req.contentType.mimeType);

  /// Whether the JWT of [req] is of [userId], and one that another site may
  /// have had a browser send: a cookie of a JWT issued in its place would keep
  /// a visitor signed in to the account of that site.
  bool _mayBeOfOtherSite(RequestContext req, String userId) {
    if (_isJwtIgnored[req] == true) return false;
    var jwt = getJwt(req);
    if (jwt == null || _isSentByOwnSite(req, jwt)) return false;
    try {
      return AuthToken.validate(jwt, _hs256).userId == userId;
    } on AngelHttpException {
      // It signed no one in.
      return false;
    }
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
  /// Of a request that has a user already, as of its JWT once that is read, or
  /// then of a `Future<User>` that a handler registered, no strategy runs:
  /// the credentials it sent are not checked, and that user gets a new JWT, of
  /// the payload of the current one, or of [renewPayload], and its lifespan, up
  /// to [maxRenewedLifeSpan]. The `token` cookie is not set to it if the JWT of
  /// the request is of the query, without a JSON body, as another site can send
  /// that. After a [logout], a strategy does run.
  ///
  /// The `tokenCallback` and the `callback` run with the request signed in as
  /// the user. If one throws, the login is refused, and the request, its
  /// container and the `token` cookie are as they were before: it has the user
  /// it had, if any, or the one of its JWT. A `callback` that throws once its
  /// answer is being sent, with the cookie, is too late: the login stands.
  /// Before that, what it did to the response is undone, as it may have given
  /// the JWT away: its status, headers, cookies and body. [onLogin] is told once the `callback` is done.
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

        // A `Future<User>` goes before the JWT, as for the checks.
        if (_sessionOfJwt(req) != null) await _findUser(req);
        var existing = _userOfRequest(req);
        var before = _state(req);
        var hasExisting = existing != null;
        // The registration, as a factory makes another user each time.
        Object? registered() => existing == null
            ? null
            : reqContainer!.registrationOf<User>(_typeOf(existing.$1));
        var registration = registered();
        var result = hasExisting
            ? existing.$1
            : await strategy.authenticate(req, res, authOption);

        if (result == true) {
          return result;
        } else if (result != null && result != false) {
          var userId = await serializer(result);
          // The JWT that a user who is signed in already has.
          AuthToken? current;
          Map<String, dynamic>? payload;
          if (hasExisting) {
            var session = _state(req)?.session;
            current = session?.token;
            if (current?.userId != userId) {
              session = null;
              current = _tokenIn(reqContainer!);
            }
            if (current?.userId != userId) current = null;
            if (current != null) {
              // Of the user of the token, as for the roles, and not of an
              // object that a handler registered.
              payload = await _renewedPayload(session?.user ?? result, current);
            }
            // Another user since, or none, as of a logout, after which the
            // credentials count.
            if (!identical(_state(req), before) ||
                registered() != registration) {
              i--;
              continue;
            }
          }

          // Create JWT
          var token = AuthToken(
            userId: userId,
            lifeSpan: current == null
                ? _jwtLifeSpan
                : _renewedLifeSpan(current),
            ipAddress: req.ip,
            payload: payload,
          );
          var jwt = token.serialize(_hs256);

          if (reqContainer == null) {
            throw StateError(
              'RequestContext.container is not set. All authentication will '
              'fail.',
            );
          }

          var isOfOtherSite =
              allowCookie && hasExisting && _mayBeOfOtherSite(req, userId);
          var cookies = Set<Cookie>.identity()..addAll(res.cookies);
          var undo = _begin(req, res, token, result, isNew: !hasExisting);
          var login = _state(req)!.session!;
          Object? answer;
          User? userOfAnswer;
          var isJson =
              authOption.callback == null &&
              authOption.successRedirect?.isNotEmpty != true &&
              authOption.canRespondWithJson &&
              req.accepts('application/json');
          try {
            answer = await authOption.tokenCallback?.call(
              req,
              res,
              token,
              result,
            );
            // As the callback may have changed it, or logged the user in with
            // one of its own; it may not be JSON.
            token = _state(req)?.session?.issued ?? token;
            jwt = token.serialize(_hs256);
            // Before the login is accepted, which an error of it refuses.
            if (answer == null &&
                isJson &&
                !hasExisting &&
                identical(_state(req)?.session, login)) {
              userOfAnswer = await deserializer(userId);
            }
          } catch (_) {
            undo();
            rethrow;
          }
          _keepToken(req, login);
          // Another, if the callback logged the user out and another in, or
          // `null`, if it left the request logged out.
          var session = _state(req)?.session;
          var isKept = identical(session, login);
          // It may refuse the login too, which is accepted after it then.
          var callback = answer == null && session != null
              ? authOption.callback
              : null;
          if (callback == null) _accept(req, login);
          // Of a new login, once it is accepted, however it is answered; not
          // of a user who is signed in already. If the callback signed the
          // same user in again, once: not if that was told of.
          if (!hasExisting &&
              (isKept ||
                  (session?.token.userId == userId &&
                      !login.events.any((e) => identical(e.$1, _onLogin))))) {
            _tell(req, _onLogin, result);
          }
          if (answer != null) return answer;

          // The callback logged the user out, as one who is suspended: the JWT
          // is given to no one.
          if (session == null) {
            if (!res.isOpen) return false;
            if (authOption.failureRedirect != null) {
              await res.redirect(authOption.failureRedirect);
              return false;
            }
            throw AngelHttpException.notAuthenticated();
          }
          if (!isKept) {
            token = session.issued;
            jwt = token.serialize(_hs256);
          }

          // Unless the callback set one, as by a `login` of its own, and not
          // only that of a `logout`, which expires it.
          if (allowCookie &&
              !(isOfOtherSite && session.token.userId == userId) &&
              !res.cookies.any(
                (c) =>
                    c.name == 'token' &&
                    !cookies.contains(c) &&
                    (c.value.isNotEmpty || _ownCookies[c] != true),
              )) {
            _setTokenCookie(res, token, jwt);
          }

          if (callback != null) {
            Object? result;
            var restore = _restoring(res);
            try {
              result = await callback(req, res, jwt);
            } catch (_) {
              // The client gets the cookie of an answer that is on its way.
              if (res.isOpen && !res.headersSent) {
                undo();
                restore();
              } else {
                _accept(req, login);
              }
              rethrow;
            }
            _accept(req, login);
            return result;
          }

          if (authOption.successRedirect?.isNotEmpty == true) {
            await res.redirect(authOption.successRedirect);
            return false;
          } else if (isJson) {
            var user = !isKept
                ? session.owner
                : hasExisting
                ? result
                : userOfAnswer;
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

  /// Log a user in on-demand, of [token], whose signature is trusted: read one
  /// that a client sent by [AuthToken.validate], since [AuthToken.parse] does
  /// not check it. Throws a 403 if its user does not exist.
  ///
  /// Throws a 401 if [token] has expired, or, if [enforceIp], is of another IP
  /// address. If it has none, a copy of it with that of [req] is used.
  ///
  /// Of a request whose user is known already, as of its JWT, the request
  /// keeps that user and token: the new one is of the cookie, and so of the
  /// next request. After a [logout], it is of the request too.
  ///
  /// In a `tokenCallback` or `callback`, [onLogin] is told once the login of
  /// that is accepted; if it is refused, this one is undone with it.
  Future login(AuthToken token, RequestContext req, ResponseContext res) async {
    if (token.isExpired()) {
      _log.warning('Expired JWT');
      throw AngelHttpException.notAuthenticated(message: 'Expired JWT.');
    }
    // Without one, the next request would be refused. A copy, as the app may
    // log others in with the same token.
    if (enforceIp && token.ipAddress == null) {
      token = AuthToken(
        userId: token.userId,
        lifeSpan: token.lifeSpan,
        issuedAt: token.issuedAt,
        ipAddress: req.ip,
        payload: _copyOf(token.payload) as Map<String, dynamic>,
      );
    }
    _checkIp(token, req);

    var user = await _userOf(token.userId);
    // Before the user is signed in, as a payload that is no JSON throws.
    var jwt = allowCookie ? token.serialize(_hs256) : null;
    await _signIn(
      req,
      token,
      user,
      then: () {
        if (jwt != null) _setTokenCookie(res, token, jwt);
        _tell(req, _onLogin, user);
      },
    );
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
    await _signIn(
      req,
      token,
      user,
      then: () {
        if (allowCookie) _setTokenCookie(res, token, token.serialize(_hs256));
        _tell(req, _onLogin, user);
      },
    );
  }

  /// The user of [req], as its JWT has it, even if no handler asked for it
  /// yet, or `null` if it has none: no JWT, or one that cannot authenticate
  /// it, as an expired one. Any other error, as of a [deserializer], or of a
  /// factory that a handler registered, is logged, so that the user is still
  /// logged out: then it is the user of the JWT, if that was read already.
  Future<User?> _userToLogOut(RequestContext req) async {
    var container = req.container;
    if (container == null) return null;
    try {
      if (_sessionOfJwt(req) == null) {
        if (_userOfRequest(req) case (var user,)) return user;
      }
      if (await findUser(req)) return _userOfRequest(req)?.$1;
      // As requireAuthentication: of an app that this did not configure, or a
      // request of no JWT, there is no user to read.
      if (!container.has<Future<_AuthResult<User>>>() || getJwt(req) == null) {
        return null;
      }
      return await userOf(req);
    } on AngelHttpException catch (e) {
      if (e.statusCode == 401) return null;
      _log.warning('The user of a logout could not be read: $e');
      return _sessionOfJwt(req)?.owner;
    } catch (e, st) {
      _log.warning('The user of a logout could not be read.', e, st);
      return _sessionOfJwt(req)?.owner;
    }
  }

  /// Log an authenticated user out: the `token` cookie, if [allowCookie], is
  /// expired, so the browser drops it, and [onLogout] is told of the user,
  /// if the request has one, as of its JWT.
  ///
  /// The request has no [User] and no [AuthToken] after it, and its JWT does
  /// not count: checks are a 401, until a login of it, which checks the
  /// credentials it sent, or a handler registers another [User] for it. A user
  /// of another type, which the app finds itself, as of an API key, stays. So
  /// may any that a handler registered, if this is an untyped [AngelAuth],
  /// which cannot tell them apart: use an `AngelAuth<User>`.
  ///
  /// Without a `successRedirect`, the request goes on to the handlers after
  /// it, which answer it. A `Future<User>`, or a factory of a [User], that a
  /// handler registered for the request is not asked for its user again.
  ///
  /// A JWT is not revoked: one that was copied stays valid until it expires.
  RequestHandler logout([AngelAuthOptions<User>? options]) {
    return (RequestContext req, ResponseContext res) async {
      var user = await _userToLogOut(req);
      if (user != null) _tell(req, _onLogout, user);
      req.container
        ?..unregisterSingleton(user == null ? User : _typeOf(user))
        ..unregisterSingleton<Future<User>>()
        ..unregisterSingleton<AuthToken>()
        ..replaceSingleton<_State<User>>(
          _State(null, login: _state(req)?.login),
        );
      if (req.container case var container?) {
        // As a middleware registered them, which would give the user again:
        // for as long as the request lasts, or the scope that this is in.
        var undos = [
          if (isRegisteredFor(req, user == null ? User : _typeOf(user)))
            container.replaceFactory<User>(
              (_) => throw AngelHttpException.notAuthenticated(),
              as: user == null ? User : _typeOf(user),
            ),
          if (isRegisteredFor(req, Future<User>))
            container.replaceFactory<Future<User>>(_futureUserOf),
          // One of a scope around this, or of a factory.
          if (isRegisteredFor(req, AuthToken))
            container.replaceFactory<AuthToken>(
              (_) => throw AngelHttpException.notAuthenticated(),
            ),
        ];
        _pendingLogin(req)?.undos.addAll(undos);
      }
      _sessionChanged(req);

      if (allowCookie == true) {
        bool isOfApp(Cookie cookie) =>
            cookie.name == 'token' && _ownCookies[cookie] != true;
        var ofApp = res.cookies.where(isOfApp).toList();
        if (ofApp.isNotEmpty) {
          _pendingLogin(req)?.undos.add(() {
            // Unless the app has set another since.
            if (!res.cookies.any(isOfApp)) res.cookies.addAll(ofApp);
          });
        }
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
  final User owner, user;
  final AuthToken token;
  final Authorities authorities;
  _StoredAuthorities(this.owner, this.user, this.token, this.authorities);
}

/// Whom a request is signed in as, or `null`, once it is logged out, or its JWT
/// does not count.
class _State<User> {
  final _Session<User>? session;

  /// The last login of the request that had a `tokenCallback` to accept it,
  /// if any: the [session] may be another since, or none, of that callback.
  final _Session<User>? login;

  /// Whether it has no [session] since a logout, and not since its user was
  /// found to be another than that of its JWT.
  final bool isLoggedOut;

  _State(this.session, {this.login, bool isLoggedOut = true})
    : isLoggedOut = isLoggedOut && session == null;
}

/// The [owner] of a request, with the [token] that is theirs. The [user] is
/// the same one, as the token gives it, where a handler registered [owner]:
/// it has the roles.
class _Session<User> {
  final User owner;
  final User user;
  AuthToken token;

  /// The token whose JWT a login answers with: the one it began with, or that
  /// its `tokenCallback` logged the user in with, but not one that a handler
  /// only registered for the request.
  AuthToken issued;

  /// Whether it is only of the JWT that the request came with, and not of a
  /// login or a user that a handler registered: a `Future<User>` that reads
  /// the JWT itself goes before it.
  final bool isOfJwt;

  /// Whether a `tokenCallback` may refuse it yet.
  bool isPending;

  /// The login whose `tokenCallback` made this one, if any.
  final _Session<User>? outer;

  /// Of a login that [isPending]: whom the request was signed in as before it,
  /// and its user and the token in its container.
  ({_State<User>? state, (User,)? user, AuthToken? token})? before;

  /// The logins and logouts of the `tokenCallback`, told of once accepted.
  final List<(StreamController<User>, User)> events = [];

  /// What puts back the factories that the login, or a [AngelAuth.logout] of
  /// its `tokenCallback`, replaced, and the `token` cookies of the app that it
  /// removed, if it is refused.
  final List<void Function()> undos = [];

  _Session(
    this.owner,
    this.user,
    this.token, {
    this.isOfJwt = false,
    this.isPending = false,
    this.outer,
    this.before,
  }) : issued = token;
}

/// What the JWT of a request gives, or the 401 it fails with.
class _JwtResult<User> {
  final Future<_AuthResult<User>> result;
  _JwtResult(this.result);
}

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

class _AuthResult<User> {
  final User user;

  /// `null` if the request has a [user] that a handler registered, and whose
  /// the JWT is not.
  final AuthToken? token;

  _AuthResult(this.user, this.token);
}
