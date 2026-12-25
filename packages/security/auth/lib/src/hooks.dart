/// Hooks of a [HookedService] that restrict its methods by the roles of the
/// request's user, and its records to their owners, as with:
///
/// ```dart
/// final posts = app.use('/api/posts', PostService()) as HookedService;
/// posts
///   ..beforeAll(restrictToRoles(['user']))
///   ..beforeAll(restrictToOwner(field: 'authorId', idOf: (User u) => u.id))
///   ..beforeCreated.listen(
///     associateCurrentUser(field: 'authorId', idOf: (User u) => u.id),
///   );
/// ```
///
/// A call without a request, as from server code, passes them unless
/// `allowInternal` is `false`, which refuses it with a `403`. Without a user
/// they are a `401`, and a user without the roles a `403`.
///
/// They read the user and its [Authorities] that `AngelAuth` gives, so the
/// user type is that of `idOf`'s parameter, which must be given: an `idOf`
/// of an untyped parameter, as `(u) => u.id`, throws an [ArgumentError].
library;

import 'package:angel3_framework/angel3_framework.dart';
import 'package:logging/logging.dart';

import 'authorities.dart';
import 'middleware/challenge.dart';
import 'non_empty.dart';
import 'plugin.dart';
import 'request_user.dart';

final _log = Logger('AngelAuth');

/// Requires the request's user to have one of [roles], of which there must
/// be at least one.
HookedServiceEventListener<Id, Data, T> restrictToRoles<
  Id,
  Data,
  T extends Service<Id, Data>
>(Iterable<String> roles, {bool allowInternal = true}) {
  var any = nonEmpty(roles, 'roles');
  return _challenging((event) async {
    var req = _requestOf(event, allowInternal);
    if (req == null) return;
    if (!(await req.authorities).hasAnyRole(any)) {
      throw AngelHttpException.forbidden();
    }
  });
}

/// Requires the request's user to have [permission].
HookedServiceEventListener<Id, Data, T> restrictToPermission<
  Id,
  Data,
  T extends Service<Id, Data>
>(String permission, {bool allowInternal = true}) {
  return _challenging((event) async {
    var req = _requestOf(event, allowInternal);
    if (req == null) return;
    if (!(await req.authorities).hasPermission(permission)) {
      throw AngelHttpException.forbidden();
    }
  });
}

/// Limits each user to the records whose [field] is the ID of the user,
/// [idOf] it:
///
/// * `index` lists only those: it sets [field] in the `query` of `params`,
///   which `MapService` and `angel3_orm_service` read, and drops any record
///   of another owner from the result, by [HookedServiceEvent.mapResult],
///   in case the service ignores the query. The hooks after it still run;
/// * `read`, `modify`, `update` and `remove` of another's record, read of
///   the service first, are a `404`, as of no record, so that the IDs of
///   others' records cannot be probed;
/// * `modify` and `update` keep the owner: an `update`'s data, and a
///   `modify`'s that has [field], get [field] set to the user's ID; data
///   that is not a map gets it of [assign], without which they throw a
///   [StateError], as a user could otherwise give a record to another;
/// * `create` is not checked: use [associateCurrentUser] to set the owner
///   of a new record.
///
/// A user with one of [bypassRoles], such as `admin`, is not limited. A user
/// without an ID, of [idOf] `null`, is a `403`. Owners are compared as
/// values, and also as text if either is a number or a string, so that a
/// user ID of `'1'` owns a record of `1`, and one of a `UuidValue` a record
/// of its text. The query of `index` is compared as the service compares
/// it, as `MapService` strictly: let [idOf] give the ID in the type that
/// records keep it in, or `index` may list fewer records than `read` gives.
///
/// Records and data are read as maps, of [field]; [ownerOf] reads the owner
/// of a record of another type, without which `index`, `read`, `modify`,
/// `update` and `remove` of one throw a [StateError], and [assign] sets the
/// owner of data of another type, as `associateCurrentUser`'s does.
///
/// Register it as a before hook, as with `beforeAll`. As an after hook, it
/// filters the result of `index` and checks that of `read`, lets `create`
/// pass, and throws a [StateError] for `modify`, `update` and `remove`,
/// whose change is made already.
///
/// It limits what the service's methods give, not the events that
/// `angel3_websocket` sends every connected client of a `create`, `modify`,
/// `update` or `remove`: filter those, as with a `ws:filter` of the service,
/// or others' records reach every socket.
///
/// On a service of `service.map`, the hooks of the inner service see the read
/// that checks the owner as a call without a request, which `allowInternal:
/// false` refuses with a `403`: register this on the inner service there.
HookedServiceEventListener<Id, Data, T>
restrictToOwner<User, Id, Data, T extends Service<Id, Data>>({
  required String field,
  required Object? Function(User user) idOf,
  Iterable<String> bypassRoles = const [],
  Object? Function(Data record)? ownerOf,
  Data Function(Data data, Object id)? assign,
  bool allowInternal = true,
}) {
  _checkUserType<User>('restrictToOwner');
  var bypass = bypassRoles.toList();
  Object? owner(Data record) {
    if (ownerOf != null) return ownerOf(record);
    if (record is Map) return record[field];
    throw StateError(
      'restrictToOwner reads the owner of a record of ${record.runtimeType} '
      'with ownerOf: give one.',
    );
  }

  /// [records], a result of `index`, without those of another owner than
  /// [id]: `null`, of a call canceled without a result, is no records.
  Object? listed(Object? records, Object id) {
    if (records is! List) return records;
    return [
      for (var record in records)
        if (_sameOwner(owner(record as Data), id)) record,
    ];
  }

  return _challenging((event) async {
    var req = _requestOf(event, allowInternal);
    if (req == null) return;
    if (bypass.isNotEmpty && (await req.authorities).hasAnyRole(bypass)) {
      return;
    }
    var id = await _userIdOf<User>(req, idOf);

    if (event.isAfter) {
      // Of a hook registered after the call: the result is checked, as
      // the call was made already.
      switch (event.eventName) {
        case HookedServiceEvent.indexed:
          event.result = listed(event.result, id);
        case HookedServiceEvent.read:
          if (event.result == null ||
              !_sameOwner(owner(event.result as Data), id)) {
            throw AngelHttpException.notFound();
          }
        case HookedServiceEvent.created:
          // Not checked, as before the call: associateCurrentUser sets the
          // owner of a new record.
          break;
        default:
          throw StateError(
            'restrictToOwner checks ${event.eventName} before the call: '
            'register it with beforeAll or ${event.eventName}\'s before hook.',
          );
      }
      return;
    }

    switch (event.eventName) {
      case HookedServiceEvent.indexed:
        var query = event.params['query'];
        if (query == null) {
          event.params['query'] = <String, dynamic>{field: id};
        } else if (query is Map) {
          // A copy, as the query of a request's URL may not be changed.
          event.params['query'] = <String, dynamic>{
            for (var MapEntry(:key, :value) in query.entries) '$key': value,
            field: id,
          };
        } else {
          throw StateError(
            'restrictToOwner sets "$field" in a query map, not in a query of '
            '${query.runtimeType}.',
          );
        }
        // Of the result too, so that a service that ignores the query, as
        // MapService(allowQuery: false), does not list others' records.
        event.mapResult((records) => listed(records, id));
      case HookedServiceEvent.read ||
          HookedServiceEvent.modified ||
          HookedServiceEvent.updated ||
          HookedServiceEvent.removed:
        // Of the call's params, as a service may read them, as of a tenant;
        // a copy, as the read may change them.
        var record = await event.service.read(event.id as Id, {
          for (var MapEntry(:key, :value) in event.params.entries)
            '$key': value,
          // Of a service that this one wraps, whose hooks check the user too,
          // as HookedService passes them on for the call itself.
          if (event.service is HookedService) ...{
            '__requestctx': event.request,
            '__responsectx': event.response,
          },
        });
        // No record, of a service that answers null, is a 404 as another's,
        // so that the IDs of records cannot be probed.
        if (record == null || !_sameOwner(owner(record), id)) {
          throw AngelHttpException.notFound();
        }
        var data = event.data;
        if (event.eventName == HookedServiceEvent.read ||
            event.eventName == HookedServiceEvent.removed ||
            data == null) {
          break;
        }
        if (assign != null) {
          event.data = assign(data, id);
        } else if (data is Map) {
          if (event.eventName == HookedServiceEvent.updated ||
              data.containsKey(field)) {
            data[field] = id;
          }
        } else {
          throw StateError(
            'restrictToOwner keeps the owner of data of ${data.runtimeType} '
            'with assign: give one.',
          );
        }
    }
  });
}

/// On `create`, sets [field] of the new record's data to the ID of the
/// request's user, [idOf] it, overwriting any value the client sent. Data
/// is read as a map; [assign] sets the owner of data of another type. A
/// user without an ID, of [idOf] `null`, is a `403`.
HookedServiceEventListener<Id, Data, T>
associateCurrentUser<User, Id, Data, T extends Service<Id, Data>>({
  required String field,
  required Object? Function(User user) idOf,
  Data Function(Data data, Object id)? assign,
  bool allowInternal = true,
}) {
  _checkUserType<User>('associateCurrentUser');
  return _challenging((event) async {
    if (event.eventName != HookedServiceEvent.created) return;
    var req = _requestOf(event, allowInternal);
    if (req == null) return;
    var id = await _userIdOf<User>(req, idOf);
    var data = event.data;
    if (data == null) return;
    if (assign != null) {
      event.data = assign(data, id);
    } else if (data is Map) {
      data[field] = id;
    } else {
      throw StateError(
        'associateCurrentUser sets the owner of data of ${data.runtimeType} '
        'with assign: give one.',
      );
    }
  });
}

/// [listener], whose `401`, of a request without a user, asks for a JWT.
HookedServiceEventListener<Id, Data, T> _challenging<
  Id,
  Data,
  T extends Service<Id, Data>
>(HookedServiceEventListener<Id, Data, T> listener) {
  return (event) async {
    try {
      return await listener(event);
    } on AngelHttpException catch (e) {
      var res = event.response;
      if (e.statusCode == 401 && res != null) challenge(res);
      rethrow;
    }
  };
}

/// The request of [event], or `null` for a call without one that is
/// allowed: one that is not is a `403`.
RequestContext? _requestOf(HookedServiceEvent event, bool allowInternal) {
  var req = event.request;
  if (req != null) return req;
  if (allowInternal) return null;
  throw AngelHttpException.forbidden();
}

/// The ID of the request's user, [idOf] it: a `403` if it has none, so that
/// no user owns the records that have no owner.
Future<Object> _userIdOf<User>(
  RequestContext req,
  Object? Function(User user) idOf,
) async {
  var container = req.container;
  if (container == null) {
    throw StateError('The request has no container, of its user.');
  }
  // The one that the roles of the request are of.
  var auth = container.has<AngelAuth>() ? container.make<AngelAuth>() : null;
  // One of its own type is found with userOf, below.
  var known = auth == null
      ? registeredFor(req, User)
      : auth.userType == User
      ? null
      : auth.registeredUser(req, User);
  var user = known?.$1;
  if (user == null &&
      (auth == null || auth.userType != User) &&
      container.has<Future<User>>()) {
    // Of a type that the app finds itself, as by an API key, whatever the
    // AngelAuth: as requireAuthentication does.
    user = await container.make<Future<User>>();
  }
  user ??= await auth?.userOf(req);
  // Not one of the container of the app, which is of no request.
  if (user is! User) {
    if (user != null) {
      _log.warning(
        'The user of the request is a ${user.runtimeType}, not a $User, which '
        'a hook reads: give its idOf the user type of AngelAuth, or register '
        'a Future<$User>.',
      );
    }
    throw AngelHttpException.notAuthenticated();
  }
  var id = idOf(user);
  if (id == null) throw AngelHttpException.forbidden();
  return id;
}

/// Whether [owner] is [id]: equal, or of the same text if either is a
/// number or a string, as an ID of a URL and one of a database may differ
/// in type. Two other objects must be equal, as two of the default
/// `toString` would be of the same text.
bool _sameOwner(Object? owner, Object id) {
  if (owner == null) return false;
  if (owner == id) return true;
  return (owner is String || owner is num || id is String || id is num) &&
      '$owner' == '$id';
}

/// Throws if [User] was not given, as of an `idOf` of an untyped parameter,
/// which would look up a user of `dynamic` on every request, or is
/// nullable, as `User?`, of which `AngelAuth` registers none.
void _checkUserType<User>(String hook) {
  if (User == dynamic || User == Object) {
    throw ArgumentError(
      '$hook reads the user of the type of idOf\'s parameter: give it, as '
          'in idOf: (User u) => u.id.',
      'idOf',
    );
  }
  if (null is User) {
    throw ArgumentError(
      '$hook reads the user of the type of idOf\'s parameter, $User, which '
          'must not be nullable: AngelAuth gives a user of the non-nullable '
          'type, as in idOf: (User u) => u.id.',
      'idOf',
    );
  }
}
