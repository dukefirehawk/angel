# Role-based access control in angel3_auth: design

Status: implemented, 2026-12-10, in `angel3_framework` 10.5.0, `angel3_openapi` 10.2.0 and `angel3_auth` 10.3.0 (drafted 2026-12-09)

## Summary

Add role- and permission-based authorization to `angel3_auth`, so that routes, controllers and services declare who may use them, as Spring Security's `hasRole` and `@PreAuthorize` do. Today `angel3_auth` only answers whether a request has a user.

The design adds five things:

- an `Authorities` value per request: the user's roles and permissions, with a role hierarchy;
- route middleware: `requireRole`, `requireAnyRole`, `requirePermission` and `requireThat`;
- const annotations for controllers, which need one small interface in `angel3_framework`;
- service hooks: `restrictToRoles` and `restrictToOwner`;
- the required roles in the OpenAPI documents of `angel3_openapi`.

It is additive, with two exceptions: `requireAuthentication` answers 401 instead of 403 without a user, as the new middleware does, and an app may have only one `AngelAuth` (see the breaking changes below). Apps that don't use the new API see no other change.

## Goals and non-goals

Goals:

- Declarative checks on routes, controller classes and methods, and service methods.
- Works with any `User` type and any strategy: local, OAuth2, SAML, OIDC.
- Roles can come from the database, from JWT claims, or from an IdP's groups.
- Correct statuses: 401 without a user, 403 for a user without the authority.
- Fails closed: a misconfiguration denies access, never grants it.
- Required roles appear in the OpenAPI documents.

Non-goals:

- A policy language or attribute-based engine, such as OPA or Casbin.
- Storing roles, or an admin UI for them: the app owns its user model.
- Filtering fields of a response by role.
- Checks on arbitrary Dart methods: Dart has no AOP, so checks attach to routes, controllers and services only.
- Changing the OAuth2 scopes of `angel3_auth_server`, which are for other applications, not for this app's users.

## What exists today

The design builds on five existing pieces. Versions are as of this draft: `angel3_framework` 10.4.0, `angel3_auth` 10.2.0, `angel3_openapi` 10.1.0.

| Piece | What it does | What the design uses it for |
| --- | --- | --- |
| `AngelAuth<User>.configureServer` | Registers a lazy `Future<User>` in the container. It decodes the JWT and calls `deserializer`, so the user is loaded once per request. | Registers a `Future<Authorities>` factory beside it, which keeps the result for each user of a request, but not a failure: a lazy singleton would keep a 401 for the life of a WebSocket's request, even after the socket signs in. |
| `requireAuthentication<User>()` | Passes `OPTIONS`, and answers **403** without a user. | Changed to answer 401, as the new middleware does. |
| `SecurityRequirement.tag` (framework) | Tags a handler with schemes and a status. `angel3_openapi` turns the tags into each operation's `security`, with empty lists. | Gains the required roles. OpenAPI 3.1 allows role names in those lists. |
| `Controller` | Reads `@Expose(middleware:)` and `@Middleware` through the reflector. Both take const lists of handlers, so only top-level functions, with no arguments. | A new framework interface lets an annotation give a handler built from its arguments. |
| `HookedService` events | Carry `request`, `response` and `params`, and can `cancel`. Calls from server code have no `request`. | The hooks read the user from `event.request`, and tell internal calls apart. |

## Authorities

Each request gets one `Authorities` value: the user's roles and permissions, with the role hierarchy already expanded. Every check reads it, so the checks don't need the `User` type and aren't generic.

```dart
/// The roles and permissions of the user of a request.
final class Authorities {
  final Set<String> roles;
  final Set<String> permissions;
  const Authorities({this.roles = const {}, this.permissions = const {}});

  bool hasRole(String role) => roles.contains(role);
  bool hasAnyRole(Iterable<String> any) => any.any(roles.contains);
  bool hasPermission(String permission) => permissions.contains(permission);
}

/// A user type that knows its own roles and permissions.
abstract interface class HasAuthorities {
  Iterable<String> get roles;
  Iterable<String> get permissions;
}
```

`AngelAuth` gains two options:

- `authoritiesOf: FutureOr<Authorities> Function(User user, AuthToken token)?`, for a `User` class the app can't change, such as a generated ORM model, or for roles that come from the JWT.
- `roleHierarchy: RoleHierarchy?`, such as `RoleHierarchy({'admin': {'editor'}, 'editor': {'viewer'}})`. It is expanded transitively, and a cycle throws an `ArgumentError` when it is built.

Resolution, once per request, in `configureServer`:

1. Without a user, resolving `Future<Authorities>` throws a 401, as `Future<User>` does.
2. With `authoritiesOf`, its result is used.
3. Otherwise, a user that implements `HasAuthorities` gives its roles and permissions.
4. Otherwise, it throws a `StateError` with a message that names both options. The request gets a 500 and a log line, never access.
5. The roles are expanded by `roleHierarchy`.

### One AngelAuth per app

An app has one `AngelAuth`, and so one `User` type. `Future<Authorities>` has no user type in its key, so a second instance would replace the first's, and checks would read the wrong user's roles. Two instances already clash today: they share the `token` cookie, the `reviveTokenEndpoint` route, and the `AngelAuth` registration.

`configureServer` therefore throws a `StateError` when the app's container already holds another `AngelAuth`, of any `User` type, naming both types. An app with several kinds of user, such as staff and customers, uses one `User` type with roles for them (`staff`, `customer`), or separate apps on different paths.

Roles and permissions are plain, case-sensitive strings. There's no `ROLE_` prefix, as Spring has for historical reasons. Permissions are free-form, such as `posts:write`, with no wildcards in this version.

## Route middleware

Six functions in `src/middleware/require_authority.dart` return a `RequestHandler`. Each one resolves the request's `Authorities` and passes, or throws.

| Function | Passes when the user has |
| --- | --- |
| `requireRole(String role)` | that role |
| `requireAnyRole(Iterable<String> roles)` | at least one of the roles |
| `requireAllRoles(Iterable<String> roles)` | every one of the roles |
| `requirePermission(String permission)` | that permission |
| `requireAnyPermission(Iterable<String> permissions)` | at least one of the permissions |
| `requireThat(String description, FutureOr<bool> Function(RequestContext, Authorities) test)` | a custom test, such as a role plus the time of day; `description` goes in the log and the OpenAPI document |

All six behave the same way:

- A CORS preflight is answered with an empty `204`, as by `requireAuthentication`; any other `OPTIONS` request is checked. Until `angel3_auth` 10.4.0, every `OPTIONS` request passed.
- Without a user: 401, with `WWW-Authenticate: Bearer`.
- A user without the authority: 403.
- Each is tagged with a `SecurityRequirement` that carries the roles (see the OpenAPI section).

```dart
app.chain([requireRole('admin')]).get('/admin/users', listUsers);
app.chain([requireAnyRole(['analyst', 'admin'])]).get('/reports', reports);

// Inside a handler, for a decision that depends on the data:
final authorities = await req.authorities;
if (!authorities.hasPermission('posts:publish')) throw AngelHttpException.forbidden();
```

`req.authorities` is an extension getter on `RequestContext` that resolves `Future<Authorities>` from the container.

## Controllers

Controllers get const annotations, on the class or on a method: `@RequireRole('admin')`, `@RequireAnyRole(['analyst', 'admin'])`, `@RequirePermission('posts:write')`.

```dart
@Expose('/posts')
@RequireRole('editor')
class PostController extends Controller {
  @Expose('/', method: 'GET')
  Future<List<Post>> index() => posts.all();

  @Expose('/:id', method: 'DELETE')
  @RequirePermission('posts:delete')
  Future<void> remove(String id) => posts.delete(id);
}
```

`@Expose(middleware:)` can't express this. Annotation arguments must be const, so its list can only hold top-level functions, not `requireRole('admin')`. The framework needs one small interface, in `metadata.dart`:

```dart
/// An annotation that adds a middleware to the routes of the controller,
/// or the method, that it is on.
abstract class HandlerAnnotation {
  const HandlerAnnotation();
  RequestHandler get handler;
}
```

`Controller` already reads the annotations of the class and of each method through the reflector. It would also take every `HandlerAnnotation`, in this order: the class's `@Expose` middleware, the class's annotations, the method's `@Expose` middleware, then the method's annotations. Every check runs: a method's annotation adds to the class's, and never replaces it.

The auth annotations implement it, with `handler` returning `requireRole(role)` and so on. They work with the mirrors reflector and with static reflectors, as `@Expose` does. Other packages can use the interface too, such as for rate limits per route.

## Services

Services get hooks: functions that return a `HookedServiceEventListener`, for `HookedService.before`, `beforeAll` and `beforeModify`. They live in `src/hooks.dart`.

| Hook | What it does |
| --- | --- |
| `restrictToRoles(Iterable<String> roles)` | Requires one of the roles. Throws 401 or 403 as the middleware does. |
| `restrictToPermission(String permission)` | Requires the permission. |
| `restrictToOwner({required String field, required Object? Function(User) idOf, Iterable<String> bypassRoles = const [], Object? Function(Data)? ownerOf})` | Limits each user to their own records, as described below. |
| `associateCurrentUser({required String field, required Object? Function(User) idOf, Data Function(Data, Object?)? assign})` | On `create`, sets `field` to the user's ID, overwriting any value the client sent. |

The user type comes from the parameter of `idOf`, as in `idOf: (User u) => u.id`: Dart can't take some type arguments of a call and infer the others, which are the service's. An untyped `idOf` would look up a user of `dynamic`, so the hooks throw an `ArgumentError` for it. A user whose `idOf` is `null` is refused with a 403, so that no user owns the records that have none. Records and data are read as maps; `ownerOf` reads the owner of a record of another type, and `assign` sets the owner of data of another type.

`restrictToOwner` acts on each method:

- `index`: adds `field` = the user's ID to `params['query']`, which `MapService` and `angel3_orm_service` both read, and drops any record of another owner from the result, in case the service ignores the query. It filters through `mapResult`, new on `HookedServiceEvent` in `angel3_framework` 10.5.0, which maps a method's result before the `after` hooks run. Unlike `cancel`, the `before` hooks added after it still run, so two owner hooks (tenant, then author) or a role check after it all apply. Records that aren't maps need `ownerOf`, as on the other methods, or it throws a `StateError`: listing them as the query gives them would fail open on a service that ignores it. As an `after` hook, it filters the result of `index` and checks that of `read`, and throws for `modify`, `update` and `remove`, whose change is already made.
- `read`, `modify`, `update` and `remove`: reads the record through the service first, with a copy of the call's `params`, and throws a 404 unless its `field` is the user's ID, or if the service has no such record. A 404, not a 403, so that IDs of other users' records can't be probed.
- `modify` and `update` keep the owner: an `update`'s data, and a `modify`'s that has `field`, get `field` set to the user's ID.
- A user with one of `bypassRoles`, such as `admin`, passes without the limit.
- `create` isn't checked: `associateCurrentUser` sets the owner of a new record. Data that isn't a map needs `assign` on `modify` and `update`, or they throw, so the owner is always kept.
- WebSocket events aren't filtered: `angel3_websocket` sends every connected client the `created`, `modified`, `updated` and `removed` events of every record. The app filters them with `ws:filter`, or doesn't expose owner-restricted services over WebSockets.
- Owners are compared as values, and as text when either is a number or a string, as a URL's ID and a database's may differ in type, and an ID such as a `UuidValue` may be stored as text. Two other objects must be equal, as any two of the default `toString` would match as text. The query of `index` is compared by the service, `MapService` strictly, so `idOf` should return the ID in the type the records store it in.

```dart
final posts = app.use('/api/posts', PostService()) as HookedService;
posts
  ..beforeAll(restrictToRoles(['user']))
  ..beforeAll(restrictToOwner(field: 'authorId', idOf: (User u) => u.id, bypassRoles: ['admin']))
  ..beforeCreated.listen(associateCurrentUser(field: 'authorId', idOf: (User u) => u.id));
```

**Internal calls.** A call from server code, such as a job or another service, has no `event.request`. The hooks let such calls through by default, as they come from trusted code. `allowInternal: false` on each hook refuses them instead.

## OpenAPI

The required roles appear in each operation's `security`. OpenAPI 3.1, which `angel3_openapi` writes, allows role names in the list of a non-OAuth scheme. Today those lists are always empty.

`SecurityRequirement`, in `angel3_framework`, gains alternatives of roles, the status of a user without them, and a description:

```dart
const SecurityRequirement(
  this.schemes, {
  this.status = 401,
  this.roles = const [[]], // alternatives, each a set of roles required together
  this.forbiddenStatus, // 403 for the checks of angel3_auth
  this.description, // of requireThat
});
```

- `requireRole('admin')` is tagged with `roles: [['admin']]`.
- `requireAnyRole(['analyst', 'admin'])` is tagged with `[['analyst'], ['admin']]`.
- `requireAllRoles(['a', 'b'])` is tagged with `[['a', 'b']]`.

`angel3_openapi`'s `_secure` already writes every combination of the schemes of the requirements. It would also combine their role alternatives, joining the roles of one scheme. For `requireAnyRole(['analyst', 'admin'])`, the operation gets:

```json
"security": [{"bearer": ["analyst"]}, {"bearer": ["admin"]}],
"responses": {"401": {"description": "Not authenticated"}, "403": {"description": "Forbidden"}}
```

Permissions are listed in the same lists, as OpenAPI has no separate place for them. `requireThat` can't be described as roles: its `description` is added to the operation's description, as `Requires: <description>.`

## Where roles come from

Roles can come from three places. The app picks one per deployment.

| Source | How | Trade-off |
| --- | --- | --- |
| The database (recommended) | The `User` implements `HasAuthorities`, or `authoritiesOf` reads the user's roles. | `deserializer` already loads the user on each request, so a role change applies at once. Costs one user load per request, which happens anyway. |
| JWT claims | `serializer` puts `roles` in `AuthToken.payload` at sign-in, and `authoritiesOf: (user, token) => Authorities.fromClaims(token.payload)` reads them. | No lookup, but a role change or removal applies only when the token expires. Keep tokens short-lived. |
| An IdP: SAML or OIDC | At sign-in, the strategy's verifier maps the IdP's groups to roles and stores them on the user, as with the database. | The IdP manages membership. The app controls the mapping. |

For IdPs, `angel3_auth` adds a small `RoleMapping`:

```dart
const mapping = RoleMapping({
  'cn=app-admins,ou=groups,dc=example,dc=com': {'admin'},
  'Engineering': {'editor'},
});

// In the Saml2Strategy verifier:
final roles = mapping.rolesOf(assertion.attributes['groups'] ?? const []);
return users.upsert(email: assertion.attribute('email'), roles: roles);
```

Groups that aren't in the mapping are dropped. An IdP's group names are never trusted as roles directly, so that a group created at the IdP can't grant `admin` by its name.

## Errors, logging and testing

Responses:

- No credentials, or invalid ones: 401, with `WWW-Authenticate: Bearer`.
- Authenticated but without the authority: 403. The body doesn't name the missing role, so that it reveals nothing about the authorization model.
- A record owned by someone else, through `restrictToOwner`: 404.
- A JWT that the token revival route can't revive: 401, with `WWW-Authenticate: Bearer`.
- An empty list of roles or permissions, given to a check: an `ArgumentError` when the route is set up.
- A misconfiguration, such as no `authoritiesOf` and a `User` that isn't `HasAuthorities`: 500, logged at `SEVERE`. Never a pass.

Each denial is logged at `FINE` on the `angel3_auth` logger, with the user's ID, the method and path, and what was required, for audits. Logging every check is left to the app, as most checks pass.

Tests to write:

- `RoleHierarchy`: transitive expansion, and cycles refused.
- Resolution: `authoritiesOf`, `HasAuthorities`, neither (500), and no user (401).
- A second `AngelAuth` in an app throws in `configureServer`, of the same or another `User` type; the same instance configured twice still returns quietly.
- Each middleware: 401, 403, a pass, and `OPTIONS`.
- Controller annotations: on the class, on a method, and both, which must all run. With the mirrors reflector and with a static one.
- Hooks: internal calls with and without `allowInternal`; `restrictToOwner` on `index` (the query is filtered) and on `read`, `modify` and `remove` (404); `bypassRoles`; `associateCurrentUser` overwriting a value from the client.
- OpenAPI: the `security` alternatives and the 403 response, for each middleware and for combinations.

Apps test through `angel3_test` with a real JWT, as today. For unit tests of handlers, a test can register `Future<Authorities>` in the request's container directly.

## Breaking change: requireAuthentication answers 401

`requireAuthentication` answers 401 without a user, or with an invalid or expired JWT, instead of 403, with `WWW-Authenticate: Bearer`. HTTP means 401 for a request that isn't authenticated and 403 for one that is but isn't allowed. With the new middleware, 403 then always means "signed in, but not allowed", so a client can tell signing in again from asking for access.

- Its `SecurityRequirement` status becomes 401, so the OpenAPI documents list a 401 response, not a 403.
- `forceBasicAuth` already answers 401, and is unchanged.
- Clients that treat 403 as "sign in again" must also handle 401. Browsers' `fetch` and most HTTP clients don't act on 401 by themselves, so the change is in app code only.
- Tests to update: `test/requirement_test.dart` and `test/local_test.dart` and `test/security_test.dart` of `angel3_auth`, and `test/security_test.dart` of `angel3_openapi`.

It is listed under "Breaking changes" in the CHANGELOG, as 10.0.1 did for its changes to `iss` and the Basic realm.

## Breaking change: one AngelAuth per app

A second `AngelAuth` in the same app throws in `configureServer` (see [One AngelAuth per app](#one-angelauth-per-app)). Today it is accepted, with the clashes described there. Apps with two instances move to one `User` type with roles, or to separate apps. It is listed under "Breaking changes" in the CHANGELOG, beside the 401.

Supporting several user types properly, with separate cookies, token refresh routes and authorities, can be designed later if an app needs it.

## Versions and rollout

All changes but the two above are additive, so each package takes a minor version. They are released in dependency order: framework, then OpenAPI, then auth.

| Order | Package | Change | Version |
| --- | --- | --- | --- |
| 1 | `angel3_framework` | `HandlerAnnotation`, read by `Controller`; `SecurityRequirement.roles`; `HookedServiceEvent.mapResult` | 10.4.0 → 10.5.0 |
| 2 | `angel3_openapi` | Roles in `security`, and the 403 response | 10.1.0 → 10.2.0, requires framework 10.5.0 |
| 3 | `angel3_auth` | `Authorities`, `HasAuthorities`, `RoleHierarchy`, `RoleMapping`, the middleware, annotations and hooks, `AngelAuth.authoritiesOf` and `roleHierarchy`; `requireAuthentication` answers 401; one `AngelAuth` per app | 10.2.0 → 10.3.0, requires framework 10.5.0 |

Documentation: an "Authorization" section in `angel3_auth`'s README, a role-protected admin route and service in its example, and a CHANGELOG entry in each package. `angel3_auth_saml2`'s README links to `RoleMapping` from its verifier example.

## Decisions

Decided:

- `requireAuthentication` answers 401 (see [Breaking change](#breaking-change-requireauthentication-answers-401)).
- One `AngelAuth` per app; a second one throws (see [One AngelAuth per app](#one-angelauth-per-app)).

Deferred to a later version, if apps ask for them. The first version does as described above:

- **Wildcard permissions**, such as `posts:*`: permissions are exact strings. The role hierarchy covers broad access, such as an `admin` role.
- **Hooks that refuse internal calls by default**: hooks let calls without a request through, as they come from server code, and `allowInternal: false` refuses them per hook.
- **Records with several owners**, such as a list of member IDs: `restrictToOwner` takes one owner field. `requireThat` or a custom hook covers other cases.
- **`HandlerAnnotation` on services** mounted by `app.use`: it applies to controllers only. Services use the hooks.
