library;

import 'dart:async';
import 'dart:convert';

import 'package:angel3_container/angel3_container.dart';
import 'package:angel3_http_exception/angel3_http_exception.dart';
import 'package:angel3_route/angel3_route.dart';
import 'package:belatuk_combinator/belatuk_combinator.dart';
import 'package:http_parser/http_parser.dart';
import 'package:logging/logging.dart';
import 'package:mime/mime.dart';
import 'package:tuple/tuple.dart';

import '../util.dart';
import 'controller.dart';
import 'env.dart';
import 'hooked_service.dart';
import 'request_context.dart';
import 'response_context.dart';
import 'routable.dart';
import 'service.dart';

//final RegExp _straySlashes = RegExp(r'(^/+)|(/+$)');

/// A function that configures an [Angel] server.
typedef AngelConfigurer = FutureOr<void> Function(Angel app);

/// A function that asynchronously generates a view from the given path and data.
typedef ViewGenerator = FutureOr<String> Function(
  String path, [
  Map<String, dynamic>? data,
]);

/// A function that handles error
typedef AngelErrorHandler = dynamic Function(
  AngelHttpException e,
  RequestContext req,
  ResponseContext res,
);

/// The default error handler for [Angel] server
Future<bool> _defaultErrorHandler(
  AngelHttpException e,
  RequestContext req,
  ResponseContext res,
) async {
  if (!req.accepts('text/html', strict: true) &&
      (req.accepts('application/json') ||
          req.accepts('application/javascript'))) {
    await res.json(e.toJson());
    return Future.value(false);
  } else {
    res.contentType = MediaType('text', 'html', {'charset': 'utf-8'});
    res.statusCode = e.statusCode;
    // Messages may echo user input (e.g. a FormatException), so escape them.
    var message = htmlEscape.convert(e.message);
    res.write('<!DOCTYPE html><html><head><title>$message</title>');
    res.write('</head><body><h1>$message</h1><ul>');

    for (var error in e.errors) {
      res.write('<li>${htmlEscape.convert(error)}</li>');
    }

    res.write('</ul></body></html>');
    return Future.value(false);
  }
}

/// Name of the logger used by apps that are not given one.
const String _defaultLoggerName = 'ROOT';

/// The single listener that prints the default logger's records.
///
/// Shared by every app in the process: one listener per app printed each
/// line once per app. It is reinstalled if something clears the root
/// logger's listeners.
StreamSubscription<LogRecord>? _defaultPrinter;

/// Default ROOT level logger
Logger _defaultLogger() {
  // Print through the root zone: request zones redirect `print` to
  // `app.logger`, so an app created inside a request (e.g. lazily by a
  // HostnameRouter) would otherwise feed its log output back into the
  // logger while it is still emitting ("Cannot fire new event").
  void print(Object? line) => Zone.root.print('$line');

  // Listen on the root logger, which receives this logger's records whether
  // or not hierarchical logging is enabled, but print only this logger's
  // records: not those of every other library in the process.
  _defaultPrinter ??= Logger.root.onRecord
      .where((rec) => rec.loggerName == _defaultLoggerName)
      .listen((rec) {
        if (rec.error == null) {
          print(rec.message);
        }

        if (rec.error != null) {
          var err = rec.error;
          if (err is AngelHttpException && err.statusCode != 500) return;
          print('${rec.message} \n');
          print(rec.error);
          if (rec.stackTrace != null) {
            print(rec.stackTrace);
          }
        }
      }, onDone: () => _defaultPrinter = null);

  return Logger(_defaultLoggerName);
}

/// A powerful real-time/REST/MVC server class.
class Angel extends Routable {
  static Future<String> _noViewEngineConfigured(String view, [Map? data]) =>
      Future.value('No view engine has been configured yet.');

  /// Resolved routes cached in production, keyed by method and request path.
  ///
  /// Holds at most [maxHandlerCacheSize] entries, evicting the least
  /// recently used, so requests for many distinct paths cannot grow it
  /// without bound.
  final LruMap<
    String,
    Tuple4<
      List,
      Map<String, dynamic>,
      ParseResult<RouteResult>,
      MiddlewarePipeline
    >
  >
  handlerCache = LruMap(1024);

  /// The maximum number of entries in [handlerCache]; `0` disables caching.
  ///
  /// Setting a smaller size evicts the least recently used entries at once.
  int get maxHandlerCacheSize => handlerCache.maxSize;

  set maxHandlerCacheSize(int value) => handlerCache.maxSize = value;

  /// The default for [maxBodySize]: 10 MB.
  static const int defaultMaxBodySize = 10 * 1024 * 1024;

  /// The largest request body, in bytes, that `RequestContext.parseBody`
  /// will read; `null` means unlimited. Larger bodies get a 413 response.
  ///
  /// Raise it for a single route by setting `req.maxBodySize` in middleware.
  int? maxBodySize = defaultMaxBodySize;

  Router<RequestHandler>? _flattened;
  Angel? _parent;

  /// A global Map of converters that can transform responses bodies.
  final Map<String, Converter<List<int>, List<int>>> encoders = {};

  final Map<dynamic, InjectionRequest> _preContained = {};

  /// A [MimeTypeResolver] that can be used to specify the MIME types of files not known by `package:mime`.
  final MimeTypeResolver mimeTypeResolver = MimeTypeResolver();

  /// A middleware to inject a serialize on every request.
  FutureOr<String> Function(dynamic)? serializer;

  /// A [Map] of dependency data obtained via reflection.
  ///
  /// You may modify this [Map] yourself if you intend to avoid reflection entirely.
  Map<dynamic, InjectionRequest> get preContained => _preContained;

  /// Returns the [flatten]ed version of this router in production.
  Router<RequestHandler> get optimizedRouter => _flattened ?? this;

  /// Determines whether to allow HTTP request method overrides.
  bool allowMethodOverrides = true;

  /// How long [close] and [stop] wait for each of this app's services to
  /// close. A service still closing then is logged, with a warning, and left
  /// closing, so that the app closes, as does the driver that serves it.
  /// `null` waits for as long as it takes.
  Duration? serviceCloseTimeout = const Duration(seconds: 10);

  /// The apps mounted on this one, with [mount], or through the routers of
  /// [chain] or `group`, at any depth of the routers between: each once, in
  /// the order they are linked. Not those mounted on them, which are their
  /// [children].
  List<Angel> get children => List<Angel>.unmodifiable(_childApps());

  /// The apps of [children], found by walking the links of the routers
  /// mounted on this one, as they are now.
  ///
  /// An app found without a [parent], as one mounted through a router of the
  /// user's own after that was mounted on this app, gets this one.
  List<Angel> _childApps() {
    var apps = _appsLinkedFrom(this);
    for (var app in apps) {
      app._parent ??= this;
    }
    return apps;
  }

  /// The apps linked from [router], through the routers between that are not
  /// apps, each once, in the order they are linked; not this app.
  List<Angel> _appsLinkedFrom(Router<RequestHandler> router) {
    var apps = <Angel>[];
    var seenApps = Set<Angel>.identity()..add(this);
    var seenRouters = Set<Router<RequestHandler>>.identity()..add(this);
    void walk(Router<RequestHandler> router) {
      for (var link in router.links) {
        var linked = link.router;
        if (linked is Angel) {
          if (seenApps.add(linked)) apps.add(linked);
        } else if (seenRouters.add(linked)) {
          walk(linked);
        }
      }
    }

    walk(router);
    return apps;
  }

  final Map<Pattern, Controller> _controllers = {};

  /// A set of [Controller] objects that have been loaded into the application.
  Map<Pattern, Controller> get controllers => _controllers;

  /// The [AngelEnvironment] in which the application is running.
  ///
  /// By default, it is automatically inferred.
  final AngelEnvironment environment;

  /// The app this one is mounted on, if any, whose configuration
  /// [findProperty] reads: set by [mount], by the routers of [chain] and
  /// `group`, and as a router of the user's own that this app is mounted on
  /// is mounted on that app. One mounted on such a router after the router
  /// is mounted gets it once that app's [children] are found, as when it
  /// starts. Of an app mounted on several, the last.
  Angel? get parent => _parent;

  /// Outputs diagnostics and debug messages.
  Logger _logger = _defaultLogger();

  Logger get logger => _logger;

  /// Assign a custom logger.
  /// Passing null will reset to default logger
  ///
  /// Listeners are left alone: the default logger's printer is shared by all
  /// apps, and `clearListeners()` on a non-root logger clears the *root*
  /// logger's listeners (unless hierarchical logging is enabled), which
  /// would silently remove the application's own log handlers.
  set logger(Logger? log) {
    _logger = log ?? _defaultLogger();
  }

  /// Plug-ins to be called right before server startup.
  ///
  /// If the server is never started, they will never be called. Those of an
  /// app [mount]ed on another run with the other's; see [runStartupHooks].
  final List<AngelConfigurer> startupHooks = [];

  /// Plug-ins to be called right before server shutdown.
  ///
  /// If the server is never [close]d, they will never be called. Those of an
  /// app [mount]ed on another run with the other's; see [runShutdownHooks].
  final List<AngelConfigurer> shutdownHooks = [];

  /// This app, and the apps mounted on it (see [children]), at any depth,
  /// each once, though it is mounted at several paths or on several apps.
  Iterable<Angel> get _withMounted {
    var seen = Set<Angel>.identity();
    Iterable<Angel> walk(Angel app) sync* {
      if (!seen.add(app)) return;
      yield app;
      for (var child in app._childApps()) {
        yield* walk(child);
      }
    }

    return walk(this);
  }

  /// Runs the [startupHooks] of this app and of the apps mounted on it (see
  /// [children]), at any depth, all at once, each with its own app, as a
  /// driver does before it serves. Fails with the first error, once all are
  /// done.
  ///
  /// Each app counts the starts it is in, as of a driver of its own and of
  /// the apps it is mounted on: its hooks run on the first, and a later one
  /// waits for them, so that an app served several ways starts once.
  /// [runShutdownHooks] and [close] then stop it once the last is done.
  ///
  /// An app that a hook mounts, before or after it awaits, is started once
  /// the hooks are done, and so on, until no app is left unstarted.
  ///
  /// If a hook fails, the start is undone, so that another runs the hooks
  /// again, as a retry once what a hook needs is ready: each app this call
  /// started is counted down, and one of no start left forgets its hooks'
  /// run. What the hooks that did not fail opened is not closed.
  ///
  /// An app that a stop or a [close] is closing, or has closed, is not
  /// started again: the start fails with a [StateError], as its services and
  /// hooks are, or are about to be, gone. Make a new app to serve it again.
  Future<void> runStartupHooks() async {
    var started = Set<Angel>.identity();
    try {
      while (true) {
        var fresh = [
          for (var app in _withMounted)
            if (started.add(app)) app,
        ];
        if (fresh.isEmpty) return;
        await Future.wait([for (var app in fresh) app._start()]);
      }
    } catch (_) {
      for (var app in started) {
        app._undoStart();
      }
      rethrow;
    }
  }

  /// Ends a start of this app that failed, as [runStartupHooks] does.
  void _undoStart() {
    if (--_starts <= 0) {
      _starts = 0;
      _started = null;
    }
  }

  /// The starts this app is in, that [close] has not ended.
  int _starts = 0;

  /// The run of the startup hooks, of the first start.
  Future<void>? _started;

  /// Whether a stop or a [close] closes this app, or has closed it: then it
  /// does not start again.
  bool _closing = false;

  /// Ends this app's starts, as its last stop does, and marks it closing.
  void _endStarts() {
    _starts = 0;
    _started = null;
    _closing = true;
  }

  Future<void> _start() {
    // A future, not a throw, so that the other apps of the start are started,
    // and undone, as for a hook that fails.
    if (_closing) {
      return Future.error(
        StateError(
          'The app is being closed, or was closed, and cannot be started '
          'again: make a new app to serve it again',
        ),
      );
    }
    if (_starts++ > 0) return _started ?? Future.value();
    return _started = Future.wait([
      for (var hook in List.of(startupHooks)) configure(hook),
    ]);
  }

  /// Whether a stop of this app ends its last start, or it was never
  /// started: then its shutdown hooks run, and [close] closes it.
  bool get _stopsLast => _starts <= 1;

  /// Runs the [shutdownHooks] of this app and of the apps mounted on it (see
  /// [children]), at any depth, all at once, each with its own app, as a
  /// driver does before it [close]s it: of those whose last start this ends
  /// (see [runStartupHooks]), or that were never started. Fails with the
  /// first error, once all are done; with [onError], each error is given to
  /// it instead.
  Future<void> runShutdownHooks({
    void Function(Object error, StackTrace stackTrace)? onError,
  }) => Future.wait([
    for (var app in _withMounted)
      if (app._stopsLast)
        for (var hook in List.of(app.shutdownHooks))
          onError == null
              ? app.configure(hook)
              : app.configure(hook).then<void>((_) {}, onError: onError),
  ]).then((_) {});

  /// Run once per response, before it is sent.
  ///
  /// On buffered responses (see `ResponseContext.useBuffer`) they run after
  /// the handler, and can read or rewrite `res.buffer`. On unbuffered
  /// responses (the default) they run just before headers are sent: they can
  /// change headers, status and cookies, but see no body, so a finalizer that
  /// needs the body should check `res.isBuffered`. They do not run on
  /// detached responses. See `ResponseContext.runFinalizers`.
  final List<RequestHandler> responseFinalizers = [];

  /// A function that renders views.
  ///
  /// Called by [ResponseContext]@`render`.
  ViewGenerator? viewGenerator = _noViewEngineConfigured;

  /// The handler currently configured to run on [AngelHttpException]s.
  AngelErrorHandler errorHandler = _defaultErrorHandler;

  @override
  Route<RequestHandler> addRoute(
    String method,
    String path,
    RequestHandler handler, {
    Iterable<RequestHandler> middleware = const [],
  }) {
    if (_flattened != null) {
      logger.warning(
        'WARNING: You added a route ($method $path) to the router, after it had been optimized.',
      );
      logger.warning(
        'This route will be ignored, and no requests will ever reach it.',
      );
    }

    return super.addRoute(method, path, handler, middleware: middleware);
  }

  @override
  SymlinkRoute<RequestHandler> mount(
    String path,
    Router<RequestHandler> router,
  ) {
    if (_flattened != null) {
      logger.warning(
        'WARNING: You added mounted a child router ($path) on the router, after it had been optimized.',
      );
      logger.warning(
        'This route will be ignored, and no requests will ever reach it.',
      );
    }

    if (router is Angel) {
      router._parent = this;
    } else {
      // Of the apps already mounted on a router of the user's own, as it is
      // mounted; those mounted on it later get this app from [children].
      for (var app in _appsLinkedFrom(router)) {
        app._parent = this;
      }
    }

    return super.mount(path.toString(), router);
  }

  @override
  ChainedRouter<RequestHandler> chain(Iterable<RequestHandler> middleware) {
    if (_flattened != null) {
      logger.warning(
        'WARNING: You added a chain of middleware to the router, after it had been optimized.',
      );
      logger.warning(
        'Its routes will be ignored, and no requests will ever reach them.',
      );
    }

    return super.chain(middleware);
  }

  /// A chain whose `mount` makes this app the [parent] of an app mounted on
  /// it, as [mount] does.
  @override
  ChainedRouter<RequestHandler> createChain(
    Iterable<RequestHandler> middleware,
  ) => _AppChain(this, this, middleware);

  /// A router for `group` whose `mount` makes this app the [parent] of an
  /// app mounted on it, as [mount] does.
  @override
  Router<RequestHandler> createGroup() => _AppGroup(this);

  /// Loads some base dependencies into the service container.
  void bootstrapContainer() {
    if (runtimeType != Angel) {
      // Without `as`, this would register under Angel (the static type).
      container.registerSingleton(this, as: runtimeType);
    }

    container.registerSingleton<Angel>(this);
    container.registerSingleton<Routable>(this);
    container.registerSingleton<Router>(this);
  }

  /// Shuts down the server, and closes any open [StreamController]s.
  ///
  /// The server will be **COMPLETELY DEFUNCT** after this operation!
  ///
  /// Closes the apps [mount]ed on it, and its services, all at once, and
  /// completes once they are closed, as a service's close may release a
  /// resource, as a database pool. One that fails is logged, and the first
  /// error fails the returned future, once all are closed and this app's
  /// state is cleared. It does not run the [shutdownHooks]: a driver runs
  /// them first, with [runShutdownHooks].
  ///
  /// An app, and a service, closes once in a call, though it is mounted, or
  /// used, at several paths or by several apps, and its failure is logged
  /// once. A service is waited for for at most [serviceCloseTimeout].
  ///
  /// An app that another start still uses (see [runStartupHooks]), as one
  /// mounted on another app that serves, or served by a driver of its own, is
  /// not closed: the start this ends is, and it is closed once the last is.
  @override
  Future<void> close() => _closeIn(_CloseRun());

  /// Stops this app as a driver does once it has drained: ends the start of
  /// it and of the apps mounted on it (see [runStartupHooks]), runs the
  /// [shutdownHooks] of those whose last start this ends, or that were
  /// never started, all at once, each with its own app, then closes them,
  /// as [close] does. The others are left open, for the starts that still
  /// use them.
  ///
  /// Which apps it stops is settled as it is called, so that stops at once,
  /// as of two drivers of an app closed together, stop it once, with its
  /// hooks. With [onError], each failed hook is given to it; without, the
  /// first error is rethrown once the apps are closed, and an error of
  /// closing them then is logged. The hooks are waited for for at most
  /// [hooksTimeout], if given, after which [onHooksTimeout] is called and the
  /// apps are closed anyway: a hook that fails then is given to [onError], or
  /// without it logged, with its app's logger, and not rethrown.
  Future<void> stop({
    void Function(Object error, StackTrace stackTrace)? onError,
    Duration? hooksTimeout,
    void Function()? onHooksTimeout,
  }) async {
    // Settled at once, before any await.
    var stopping = <Angel>[];
    var seen = Set<Angel>.identity();
    void countDown(Angel app) {
      if (!seen.add(app)) return;
      if (app._stopsLast) {
        app._endStarts();
        stopping.add(app);
      } else {
        app._starts--;
      }
      app._childApps().forEach(countDown);
    }

    countDown(this);

    Object? hookError;
    StackTrace? hookTrace;
    // Once the hooks are no longer waited for, a failure is logged, not
    // rethrown, however long the apps then take to close.
    var timedOut = false;
    Future<void> hooks = Future.wait([
      for (var app in stopping)
        for (var hook in List.of(app.shutdownHooks))
          app
              .configure(hook)
              .then<void>(
                (_) {},
                onError: (Object e, StackTrace st) {
                  if (onError != null) return onError(e, st);
                  if (timedOut) {
                    return app.logger.severe(
                      'A shutdown hook failed, after the time limit',
                      e,
                      st,
                    );
                  }
                  hookError ??= e;
                  hookTrace ??= st;
                },
              ),
    ]).then((_) {});
    if (hooksTimeout != null) {
      hooks = hooks.timeout(
        hooksTimeout,
        onTimeout: () {
          timedOut = true;
          onHooksTimeout?.call();
        },
      );
    }
    await hooks;

    var run = _CloseRun();
    run.apps.addAll(stopping);
    Object? closeError;
    StackTrace? closeTrace;
    await Future.wait([
      for (var app in stopping)
        app._closeOwn(run).catchError((Object e, StackTrace st) {
          closeError ??= e;
          closeTrace ??= st;
        }),
    ]);

    if (hookError case var e?) {
      if (closeError case var c?) {
        logger.severe(
          'Failed to close the app, after a shutdown hook failed',
          c,
          closeTrace,
        );
      }
      Error.throwWithStackTrace(e, hookTrace!);
    }
    if (closeError case var e?) Error.throwWithStackTrace(e, closeTrace!);
  }

  Future<void> _closeIn(_CloseRun run) async {
    // Once in a run, as of an app mounted on several apps, or on itself.
    if (!run.apps.add(this)) return;

    // Of an app another start still uses, as a driver of its own or another
    // app it is mounted on: its start is ended, and it is left open, but the
    // apps mounted on it are stopped as it would stop them.
    if (!_stopsLast) {
      _starts--;
      await Future.wait([for (var child in _childApps()) child._closeIn(run)]);
      return;
    }
    _endStarts();

    Object? error;
    StackTrace? errorTrace;
    void failed(Object e, StackTrace st) {
      error ??= e;
      errorTrace ??= st;
    }

    await Future.wait([
      // Each logs what of it failed.
      for (var child in _childApps())
        child
            ._closeIn(run)
            .catchError((Object e, StackTrace st) => failed(e, st)),
      _closeOwn(run).catchError((Object e, StackTrace st) => failed(e, st)),
    ]);
    if (error case var e?) Error.throwWithStackTrace(e, errorTrace!);
  }

  /// Closes this app's services and clears its state, but not the apps
  /// mounted on it; fails with the first error, once all are closed.
  Future<void> _closeOwn(_CloseRun run) async {
    Object? error;
    StackTrace? errorTrace;
    await Future.wait([
      for (var service in List.of(services.values))
        run.closeService(service, logger, serviceCloseTimeout).catchError((
          Object e,
          StackTrace st,
        ) {
          error ??= e;
          errorTrace ??= st;
        }),
    ]);

    super.close();
    viewGenerator = _noViewEngineConfigured;
    _preContained.clear();
    handlerCache.clear();
    encoders.clear();
    //_parent = null;
    //logger = null;
    //_flattened = null;
    startupHooks.clear();
    shutdownHooks.clear();
    responseFinalizers.clear();
    if (error case var e?) Error.throwWithStackTrace(e, errorTrace!);
  }

  @override
  void dumpTree({
    Function(String tree)? callback,
    String header = 'Dumping route tree:',
    String tab = '  ',
    bool showMatchers = false,
  }) {
    if (environment.isProduction) {
      _flattened ??= flatten(this);

      _flattened!.dumpTree(
        callback: callback,
        header: header.isNotEmpty == true
            ? header
            : (environment.isProduction
                  ? 'Dumping flattened route tree:'
                  : 'Dumping route tree:'),
        tab: tab,
      );
    } else {
      super.dumpTree(
        callback: callback,
        header: header.isNotEmpty == true
            ? header
            : (environment.isProduction
                  ? 'Dumping flattened route tree:'
                  : 'Dumping route tree:'),
        tab: tab,
      );
    }
  }

  Future getHandlerResult(
    dynamic handler,
    RequestContext req,
    ResponseContext res,
  ) {
    if (handler is RequestHandler) {
      var result = handler(req, res);
      return getHandlerResult(result, req, res);
    }

    if (handler is Future) {
      return handler.then((result) => getHandlerResult(result, req, res));
    }

    if (handler is Function) {
      var result = runContained(handler, req, res);
      return getHandlerResult(result, req, res);
    }

    if (handler is Stream) {
      return getHandlerResult(handler.toList(), req, res);
    }

    return Future.value(handler);
  }

  /// Runs some [handler]. Returns `true` if request execution should continue.
  Future<bool> executeHandler(
    dynamic handler,
    RequestContext req,
    ResponseContext res,
  ) {
    return getHandlerResult(handler, req, res).then((result) {
      if (result == null) {
        return false;
      } else if (result is bool) {
        return result;
      } else if (result != null) {
        return res.serialize(result);
      } else {
        return res.isOpen;
      }
    });
  }

  /// Attempts to find a property by the given name within this application.
  dynamic findProperty(dynamic key) {
    if (configuration.containsKey(key)) return configuration[key];

    //return parent != null ? parent?.findProperty(key) : null;
    if (parent != null) {
      return parent?.findProperty(key);
    }

    return null;
  }

  /// Runs several optimizations, *if* [angelEnv.isProduction] is `true`.
  ///
  /// * Preprocesses all dependency injection, and eliminates the burden of reflecting handlers
  /// at run-time.
  /// * [flatten]s the route tree into a linear one.
  ///
  /// You may [force] the optimization to run, if you are not running in production.
  void optimizeForProduction({bool force = false}) {
    if (environment.isProduction || force == true) {
      _flattened ??= flatten(this);
      logger.info('Angel is running in production mode.');
    }
  }

  /// Run a function after injecting from service container.
  /// If this function has been reflected before, then
  /// the execution will be faster, as the injection requirements were stored beforehand.
  Future runContained(
    Function handler,
    RequestContext req,
    ResponseContext res, [
    Container? container,
  ]) {
    // A null container falls back to `req.container` (see [resolveInjection]
    // and [runReflected]), which carries the app's reflector and singletons.
    return Future.sync(() {
      if (_preContained.containsKey(handler)) {
        return handleContained(handler, _preContained[handler]!, container)(
          req,
          res,
        );
      }

      return runReflected(handler, req, res, container);
    });
  }

  /// Runs with DI, and *always* reflects. Prefer [runContained].
  Future runReflected(
    Function handler,
    RequestContext req,
    ResponseContext res, [
    Container? container,
  ]) {
    container ??=
        req.container ?? res.app?.container ?? Container(EmptyReflector());

    if (container.reflector is EmptyReflector) {
      throw ArgumentError("No `reflector` passed");
    }
    var h = handleContained(
      handler,
      _preContained[handler] = preInject(handler, container.reflector),
      container,
    );
    return Future.sync(() => h(req, res));
    // return   closureMirror.apply(args).reflectee;
  }

  /// Applies an [AngelConfigurer] to this instance.
  Future configure(AngelConfigurer configurer) {
    return Future.sync(() => configurer(this));
  }

  /// Shorthand for using the [container] to instantiate, and then mount a [Controller].
  /// Returns the created controller.
  ///
  /// Just like [Container].make, in contexts without properly-reified generics (dev releases of Dart 2),
  /// provide a [type] argument as well.
  ///
  /// If you are on `Dart >=2.0.0`, simply call `mountController<T>()`.
  Future<T> mountController<T extends Controller>([Type? type]) {
    var controller = container.make<T>(type);
    return configure(controller.configureServer).then((_) => controller);
  }

  /// Shorthand for calling `all('*', handler)`.
  Route<RequestHandler?> fallback(RequestHandler handler) {
    return all('*', handler);
  }

  @override
  HookedService<Id, Data, T> use<Id, Data, T extends Service<Id, Data>>(
    String path,
    T service,
  ) {
    service.app = this;
    return super.use(path, service)..app = this;
  }

  static const String _reflectionErrorMessage =
      '${ContainerConst.defaultErrorMessage} $_reflectionInfo';

  static const String _reflectionInfo =
      'Without reflection, `@Expose` controller methods, `@Middleware`/`@Hooks` annotations, '
      'automatic constructor injection, and `ioc` without an explicit `injection:` are unavailable. '
      'Routes, services, `Controller.configureRoutes` and container-registered types still work.\n\n'
      'For more, see the documentation:\n'
      'https://angel3-docs.dukefirehawk.com/guides/dependency-injection#enabling-dart-mirrors-or-other-reflection';

  Angel({
    Reflector reflector = const ThrowingReflector(
      errorMessage: _reflectionErrorMessage,
    ),
    this.environment = angelEnv,
    Logger? logger,
    this.allowMethodOverrides = true,
    this.serializer,
    this.viewGenerator,
  }) : super(reflector) {
    // Override default logger
    if (logger != null) {
      this.logger = logger;
    }

    if (reflector is EmptyReflector || reflector is ThrowingReflector) {
      var msg =
          'No `reflector` was passed to the Angel constructor, so reflection will not be available.\n$_reflectionInfo';
      // Running without reflection is supported (and required for AOT), so
      // this is informational rather than a warning.
      this.logger.info(msg);
    }

    bootstrapContainer();
    viewGenerator ??= _noViewEngineConfigured;
    serializer ??= json.encode;
  }
}

/// One call of [Angel.close], over the apps mounted on the app: what of them
/// it has closed, so that each app and service closes once in it.
class _CloseRun {
  final Set<Angel> apps = Set.identity();
  final Map<Service, Future<void>> _services = Map.identity();
  final Map<Service, Object> _failures = Map.identity();

  /// The services warned about, as still closing, with those they wrap.
  final Set<Service> _warned = Set.identity();

  /// Closes [service] once in the run, with its own `close`, in which a
  /// [HookedService] closes the service it wraps through the run too; a
  /// failure is logged to [logger] once, by the service that fails, and not
  /// again by a [HookedService] that fails as the service it wraps.
  ///
  /// With [timeout], the returned future completes once it has passed, with a
  /// warning, if the service is still closing; a failure of it later is still
  /// logged. The services a [HookedService] wraps are waited for as part of
  /// it. Each app waits for its own [timeout], but a service is warned about
  /// once in the run, as is one that a service warned about wraps, or that
  /// wraps it: it is the same close that is left.
  Future<void> closeService(
    Service service,
    Logger logger, [
    Duration? timeout,
  ]) {
    var closing = _close(service, logger);
    if (timeout == null) return closing;
    return closing.timeout(
      timeout,
      onTimeout: () {
        if (!_warnOnce(service)) return;
        logger.warning(
          'A service, ${service.runtimeType}, did not close within $timeout; '
          'it is left closing',
        );
      },
    );
  }

  /// Whether [service] is the first of the services it wraps, and that wrap
  /// it, to be warned about; it and those it wraps are then marked warned.
  bool _warnOnce(Service service) {
    var wrapped = [service];
    for (Service s = service; s is HookedService;) {
      s = s.inner;
      wrapped.add(s);
    }
    if (wrapped.any(_warned.contains)) return false;
    _warned.addAll(wrapped);
    return true;
  }

  Future<void> _close(Service service, Logger logger) => _services[service] ??=
      runZoned(
        () => Future.sync(service.close),
        zoneValues: {
          closeInnerZoneKey: (Service inner) => _close(inner, logger),
        },
      ).then<void>(
        (_) {},
        onError: (Object e, StackTrace st) {
          _failures[service] = e;
          if (service is! HookedService ||
              !identical(_failures[service.inner], e)) {
            logger.severe('Failed to close a service', e, st);
          }
          Error.throwWithStackTrace(e, st);
        },
      );
}

/// A router of [Angel.chain], whose `mount` makes [app] the parent of an app
/// mounted on it, as [Angel.mount] does.
class _AppChain extends ChainedRouter<RequestHandler> {
  final Angel app;

  _AppChain(this.app, super.root, super.middleware);

  @override
  SymlinkRoute<RequestHandler> mount(
    String path,
    Router<RequestHandler> router,
  ) {
    if (router is Angel) router._parent = app;
    return super.mount(path, router);
  }
}

/// A router of `Angel.group`, whose `mount` makes [app] the parent of an app
/// mounted on it, as [Angel.mount] does, as do the routers of its own groups
/// and chains.
class _AppGroup extends Router<RequestHandler> {
  final Angel app;

  _AppGroup(this.app);

  @override
  SymlinkRoute<RequestHandler> mount(
    String path,
    Router<RequestHandler> router,
  ) {
    if (router is Angel) router._parent = app;
    return super.mount(path, router);
  }

  @override
  ChainedRouter<RequestHandler> createChain(
    Iterable<RequestHandler> middleware,
  ) => _AppChain(app, this, middleware);

  @override
  Router<RequestHandler> createGroup() => _AppGroup(app);
}
