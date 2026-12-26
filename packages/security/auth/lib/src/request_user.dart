import 'package:angel3_framework/angel3_framework.dart';

/// The `Authorization` header of [req], if any, or a 400 if it has several, as
/// it is not known which of them counts.
String? authorizationOf(RequestContext req) {
  var values = req.headers?['authorization'];
  if (values == null || values.isEmpty) return null;
  if (values.length > 1) {
    throw AngelHttpException.badRequest(
      message: 'The request has more than one Authorization header.',
    );
  }
  return values.single;
}

/// The value registered for [req] as [type], as its user, if any: not one of
/// the container of its app, or of an app it is mounted on, as a `Map` of
/// settings, which is of every request. A factory there does not run, and what
/// it made for [req] earlier, as a lazy singleton, does not count. Nor does
/// `null`, as a handler may register for a request without a user, nor a
/// factory of the request that throws a `401`, as without a session.
(Object,)? registeredFor(RequestContext req, Type type) {
  if (!isRegisteredFor(req, type)) return null;
  Object? value;
  try {
    value = req.container!.make(type);
  } on AngelHttpException catch (e) {
    if (e.statusCode != 401) rethrow;
  }
  return value == null ? null : (value,);
}

/// Whether a value, or `null`, is registered for [req] as [type], as
/// [registeredFor] reads it.
bool isRegisteredFor(RequestContext req, Type type) {
  var container = req.container;
  if (container == null || !container.has(type)) return false;
  for (var app = req.app; app != null; app = app.parent) {
    if (!container.hasBelow(app.container, type)) return false;
  }
  return true;
}
