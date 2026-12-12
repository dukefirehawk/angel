library;

import 'package:angel3_http_exception/angel3_http_exception.dart';

import 'controller.dart' show Controller;
import 'hooked_service.dart' show HookedServiceEventListener;
import 'request_context.dart';
import 'routable.dart';

/// Annotation to map middleware onto a handler.
class Middleware {
  final Iterable<RequestHandler> handlers;

  const Middleware(this.handlers);
}

/// An annotation that adds a middleware to the routes of the [Controller],
/// or of the controller method, that it is on, as `angel3_auth`'s
/// `@RequireRole('admin')` does.
///
/// Unlike `@Expose(middleware: [...])`, whose handlers must be constants and
/// so top-level functions, its [handler] can be built from the annotation's
/// arguments. A controller runs, before a method's handler: the middleware of
/// its class's `@Expose`, the [handler]s of its class's annotations, its
/// `middleware`, the middleware of the method's `@Expose`, then the
/// [handler]s of the method's annotations. A method's annotations add to its
/// class's, and never replace them.
///
/// Those of the class also run first on the routes the controller adds in
/// `configureRoutes`, and those of its superclasses on its own routes, before
/// its own.
///
/// Annotations are read through the reflector: without reflection, or with a
/// reflector that has no information about the controller, they are not, and
/// a reflector that reflects but does not describe the controller logs a
/// warning. Without reflection, add the middleware in `configureRoutes`.
abstract class HandlerAnnotation {
  const HandlerAnnotation();

  /// The middleware this annotation adds.
  ///
  /// Of a method's annotation, it is read once, for the method's route. Of a
  /// class's, or a superclass's, it is read once per controller, as its
  /// `configureServer` runs, and the middleware is shared by every route it
  /// guards, of its methods and of `configureRoutes`, as `@Expose`'s
  /// middleware and [Controller.middleware] are. A middleware that keeps
  /// state of its own, as a counter of requests, keeps it across those
  /// routes: one that should keep it per route keys it by the request, as its
  /// `uri`.
  RequestHandler get handler;
}

/// Attaches hooks to a [HookedService].
class Hooks {
  final List<HookedServiceEventListener> before;
  final List<HookedServiceEventListener> after;

  const Hooks({this.before = const [], this.after = const []});
}

/// Specifies to NOT expose a method to the Internet.
class NoExpose {
  const NoExpose();
}

const NoExpose noExpose = NoExpose();

/// Exposes a [Controller] or a [Controller] method to the Internet.
/// Example:
///
/// ```dart
/// @Expose('/elements')
/// class ElementController extends Controller {
///
///   @Expose('/')
///   List<Element> getList() => someComputationHere();
///
///   @Expose('/int:elementId')
///   getElement(int elementId) => someOtherComputation();
///
/// }
/// ```
class Expose {
  final String method;
  final String path;
  final Iterable<RequestHandler> middleware;
  final String? as;
  final List<String> allowNull;

  static const Expose get = Expose('', method: 'GET'),
      post = Expose('', method: 'POST'),
      patch = Expose('', method: 'PATCH'),
      put = Expose('', method: 'PUT'),
      delete = Expose('', method: 'DELETE'),
      head = Expose('', method: 'HEAD');

  const Expose(
    this.path, {
    this.method = 'GET',
    this.middleware = const [],
    this.as,
    this.allowNull = const [],
  });

  const Expose.method(
    this.method, {
    this.middleware = const [],
    this.as,
    this.allowNull = const [],
  }) : path = '';
}

/// Used to apply special dependency injections or functionality to a function parameter.
class Parameter {
  /// Inject the value of a request cookie.
  final String? cookie;

  /// Inject the value of a request header.
  final String? header;

  /// Inject the value of a key from the session.
  final String? session;

  /// Inject the value of a key from the query.
  final String? query;

  /// Only execute the handler if the value of this parameter matches the given value.
  final dynamic match;

  /// Specify a default value.
  final dynamic defaultValue;

  /// If `true` (default), then an error will be thrown if this parameter is not present.
  final bool required;

  const Parameter({
    this.cookie,
    this.query,
    this.header,
    this.session,
    this.match,
    this.defaultValue,
    this.required = true,
  });

  /// Returns an error that can be thrown when the parameter is not present.
  Object? get error {
    if (cookie?.isNotEmpty == true) {
      return AngelHttpException.badRequest(
        message: 'Missing required cookie "$cookie".',
      );
    }
    if (header?.isNotEmpty == true) {
      return AngelHttpException.badRequest(
        message: 'Missing required header "$header".',
      );
    }
    if (query?.isNotEmpty == true) {
      return AngelHttpException.badRequest(
        message: 'Missing required query parameter "$query".',
      );
    }
    if (session?.isNotEmpty == true) {
      return StateError('Session does not contain required key "$session".');
    }

    return null;
  }

  /// Obtains a value for this parameter from a [RequestContext].
  dynamic getValue(RequestContext req) {
    if (cookie?.isNotEmpty == true) {
      for (var c in req.cookies) {
        if (c.name == cookie) return c.value;
      }
      return defaultValue;
    }
    if (header?.isNotEmpty == true) {
      return req.headers?.value(header ?? '') ?? defaultValue;
    }
    if (session?.isNotEmpty == true) {
      return req.session?[session] ?? defaultValue;
    }
    if (query?.isNotEmpty == true) {
      return req.uri?.queryParameters[query] ?? defaultValue;
    }
    return defaultValue;
  }
}

/// Shortcut for declaring a request header [Parameter].
class Header extends Parameter {
  const Header(String header, {super.match, super.defaultValue, super.required})
    : super(header: header);
}

/// Shortcut for declaring a request session [Parameter].
class Session extends Parameter {
  const Session(
    String session, {
    super.match,
    super.defaultValue,
    super.required,
  }) : super(session: session);
}

/// Shortcut for declaring a request query [Parameter].
class Query extends Parameter {
  const Query(String query, {super.match, super.defaultValue, super.required})
    : super(query: query);
}

/// Shortcut for declaring a request cookie [Parameter].
class CookieValue extends Parameter {
  const CookieValue(
    String cookie, {
    super.match,
    super.defaultValue,
    super.required,
  }) : super(cookie: cookie);
}
