import 'dart:async';

import 'package:angel3_framework/angel3_framework.dart';

import '../plugin.dart';
import '../request_user.dart';
import 'challenge.dart';
import 'preflight.dart';

/// Forces Basic authentication over the requested resource, with the given [realm] name, if no JWT is present, or only that of a `token` cookie that has expired.
///
/// [realm] defaults to `'angel3_auth'`.
///
/// A CORS preflight is answered as [requireAuthentication] does.
///
/// It is tagged with a [SecurityRequirement] of a `Bearer` JWT or Basic
/// authentication, and a `401`, which documents of the API list.
RequestHandler forceBasicAuth<User>({String? realm}) {
  return _forceBasicAuth.tag((RequestContext req, ResponseContext res) async {
    if (isPreflight(req)) return answerPreflight(res);
    try {
      if (await _hasUser<User>(req)) return true;
    } on AngelHttpException catch (e) {
      if (e.statusCode != 401) rethrow;
      // A JWT that is not valid, as one that has expired: asked for again,
      // not for a password. But a browser, which sends an expired cookie by
      // itself, asks its user for a password, as without the cookie.
      var container = req.container!;
      if (!container.has<AngelAuth>() ||
          !container.make<AngelAuth>().hasExpiredCookie(req)) {
        challenge(res);
        rethrow;
      }
    }

    res.headers['www-authenticate'] = 'Basic realm="${realm ?? 'angel3_auth'}"';
    throw AngelHttpException.notAuthenticated();
  });
}

const _forceBasicAuth = SecurityRequirement([
  SecurityScheme.bearer,
  SecurityScheme.basic,
], status: 401);

/// Restricts access to a resource via authentication: a request without a
/// user, as with no JWT, or with one that is invalid or has expired, is a
/// `401`, with `WWW-Authenticate: Bearer`.
///
/// A CORS preflight, which a browser sends without credentials, is answered
/// with an empty `204`, and no handler after this runs: use `cors()` before
/// this for its headers. Any other `OPTIONS` request needs a user.
///
/// Called with `throwError: false`, it answers no request, and returns
/// whether it has a user.
///
/// It is tagged with a [SecurityRequirement] of a `Bearer` JWT and a `401`,
/// which documents of the API list. The JWT may also be sent in the `token`
/// cookie or query parameter, as [AngelAuth.getJwt] reads it.
RequestHandler requireAuthentication<User>() {
  return _requireAuthentication.tag((
    RequestContext req,
    ResponseContext res, {
    bool throwError = true,
  }) async {
    if (throwError && isPreflight(req)) return answerPreflight(res);
    try {
      if (await _hasUser<User>(req)) return true;
    } on AngelHttpException catch (e) {
      // Only a 401, of a JWT that is not valid, is no user: another error,
      // as a 503 of a deserializer whose database is down, is thrown.
      if (e.statusCode != 401) rethrow;
      if (!throwError) return false;
      challenge(res);
      rethrow;
    }
    if (!throwError) return false;
    challenge(res);
    throw AngelHttpException.notAuthenticated();
  });
}

const _requireAuthentication = SecurityRequirement([
  SecurityScheme.bearer,
], status: 401);

/// Whether [req] has a [User]: `false` if it sent no JWT. A JWT that is
/// not valid, as one that has expired, throws its error, a 401.
///
/// The `Future<User>` of [AngelAuth] is registered in the container of the
/// app, so for every request, and throws without a JWT: whether one was
/// sent is asked of the [AngelAuth] first.
Future<bool> _hasUser<User>(RequestContext req) async {
  var container = req.container;
  if (container == null) return false;
  var auth = container.has<AngelAuth>() ? container.make<AngelAuth>() : null;
  var known = auth == null
      ? registeredFor(req, User)
      : auth.registeredUser(req, User);
  if (known != null) return true;
  if (auth is AngelAuth<User> && auth.userType == User) {
    if (auth.isSignedIn(req) || await auth.findUser(req)) return true;
    if (auth.getJwt(req) == null) return false;
    await auth.userOf(req);
    return true;
  }
  if (!container.has<Future<User>>()) return false;
  // Not makeAsync, which prefers a User of the container of the app.
  // One that gives `null` found no user.
  Object? user = await container.make<Future<User>>();
  return user != null;
}
