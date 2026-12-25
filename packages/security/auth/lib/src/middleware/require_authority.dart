import 'dart:async';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:logging/logging.dart';

import '../authorities.dart';
import '../plugin.dart';
import '../non_empty.dart';
import 'challenge.dart';
import 'preflight.dart';

final _log = Logger('angel3_auth');

/// Requires the request's user to have [role]: of the [Authorities] that
/// `AngelAuth` gives, with its role hierarchy.
///
/// Like the other checks of this file: a CORS preflight is answered with an
/// empty `204`, as by `requireAuthentication`; any other request without a
/// user, as with no JWT, or an invalid or expired one, is a `401`,
/// with `WWW-Authenticate: Bearer`; a user without the authority is a `403`,
/// whose body does not name it. It is tagged with a [SecurityRequirement]
/// of a `Bearer` JWT and the roles, which documents of the API list.
RequestHandler requireRole(String role) => _authorize(
  [
    [role],
  ],
  'the role "$role"',
  (req, authorities) => authorities.hasRole(role),
);

/// Requires the request's user to have one of [roles], as [requireRole]
/// does. There must be at least one: an empty list throws an
/// [ArgumentError], as do those of the other checks of a list.
RequestHandler requireAnyRole(Iterable<String> roles) {
  var any = nonEmpty(roles, 'roles');
  return _authorize(
    [
      for (var role in any) [role],
    ],
    'one of the roles ${any.join(', ')}',
    (req, authorities) => authorities.hasAnyRole(any),
  );
}

/// Requires the request's user to have every one of [roles], as
/// [requireRole] does.
RequestHandler requireAllRoles(Iterable<String> roles) {
  var all = nonEmpty(roles, 'roles');
  return _authorize(
    [all],
    'the roles ${all.join(', ')}',
    (req, authorities) => authorities.hasAllRoles(all),
  );
}

/// Requires the request's user to have [permission], as [requireRole]
/// does. Documents list permissions as roles, as OpenAPI has no place of
/// their own for them.
RequestHandler requirePermission(String permission) => _authorize(
  [
    [permission],
  ],
  'the permission "$permission"',
  (req, authorities) => authorities.hasPermission(permission),
);

/// Requires the request's user to have one of [permissions], as
/// [requirePermission] does.
RequestHandler requireAnyPermission(Iterable<String> permissions) {
  var any = nonEmpty(permissions, 'permissions');
  return _authorize(
    [
      for (var permission in any) [permission],
    ],
    'one of the permissions ${any.join(', ')}',
    (req, authorities) => authorities.hasAnyPermission(any),
  );
}

/// Requires [test] of the request and its user's [Authorities] to pass, as
/// [requireRole] does, for a check that roles cannot express, such as a role
/// during office hours. [description] says what it requires, in the log and
/// in documents of the API.
RequestHandler requireThat(
  String description,
  FutureOr<bool> Function(RequestContext req, Authorities authorities) test,
) => _authorize(const [[]], description, test, description: description);

RequestHandler _authorize(
  List<List<String>> roles,
  String required,
  FutureOr<bool> Function(RequestContext req, Authorities authorities) test, {
  String? description,
}) {
  var requirement = SecurityRequirement(
    const [SecurityScheme.bearer],
    roles: roles,
    forbiddenStatus: 403,
    description: description,
  );
  return requirement.tag((RequestContext req, ResponseContext res) async {
    if (isPreflight(req)) return answerPreflight(res);
    var authorities = await _authoritiesOf(req, res);
    if (await test(req, authorities)) return true;

    var container = req.container;
    var userId = container != null && container.has<AngelAuth>()
        ? container.make<AngelAuth>().currentToken(req)?.userId
        : null;
    _log.fine(
      'Forbidden: the user $userId lacks $required for '
      '${req.method} ${req.uri?.path}',
    );
    throw AngelHttpException.forbidden();
  });
}

/// The [Authorities] of [req], or a `401` that asks for a JWT.
Future<Authorities> _authoritiesOf(
  RequestContext req,
  ResponseContext res,
) async {
  try {
    return await req.authorities;
  } on AngelHttpException catch (e) {
    if (e.statusCode == 401) challenge(res);
    rethrow;
  }
}
