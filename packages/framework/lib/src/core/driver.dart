import 'dart:async';
import 'dart:io' show Cookie, HttpException;

import 'package:angel3_http_exception/angel3_http_exception.dart';
import 'package:angel3_route/angel3_route.dart';
import 'package:belatuk_combinator/belatuk_combinator.dart';
import 'package:stack_trace/stack_trace.dart';
import 'package:tuple/tuple.dart';

import '../util.dart';
import 'abort.dart';
import 'around.dart' show PipelineHandlers, runHandlers;
import 'core.dart';

/// Base driver class for Angel implementations.
///
/// Powers both AngelHttp and AngelHttp2.
abstract class Driver<
  Request,
  Response,
  Server extends Stream<Request>,
  RequestContextType extends RequestContext,
  ResponseContextType extends ResponseContext
> {
  final Angel app;
  final bool useZone;
  bool _closed = false;

  StreamSubscription<Request>? _sub;

  /// The requests in progress, which [drain] lets finish.
  final Set<Future<void>> _inFlight = {};

  Future<void>? _draining;

  /// How long [drain] waits for the requests in progress to finish, before
  /// it closes their connections.
  Duration closeTimeout = const Duration(seconds: 10);
  //final log = Logger('Driver');

  /// The function used to bind this instance to a server..
  final Future<Server> Function(dynamic, int) serverGenerator;

  Driver(this.app, this.serverGenerator, {this.useZone = true});

  /// The path at which this server is listening for requests.
  Uri get uri;

  /// The native server running this instance.
  Server? server;

  Future<Server> generateServer(Object? address, int port) =>
      serverGenerator(address, port);

  /// Starts, and returns the server.
  ///
  /// If binding fails (e.g. the port is in use), the original error is
  /// rethrown. If a startup hook fails, the bound server is closed again, so
  /// it does not keep holding the port, and the hook's error is rethrown.
  Future<Server> startServer([Object? address, int port = 0]) async {
    var host = address ?? '127.0.0.1';

    Server server;
    try {
      server = await generateServer(host, port);
    } catch (e, st) {
      app.logger.severe('Failed to create server on $host:$port', e, st);
      rethrow;
    }
    this.server = server;

    try {
      // Of the apps mounted on it too.
      await app.runStartupHooks();
    } catch (e, st) {
      app.logger.severe('A startup hook failed; closing the server', e, st);
      this.server = null;
      try {
        await closeServer(server);
      } catch (_) {
        // Already failing; the hook's error is the one to report.
      }
      rethrow;
    }

    app.optimizeForProduction();
    // Served in a zone of its own: an error of a connection that escapes its
    // request (as `dart:io` reports a response's abort) is logged, rather
    // than reaching the root zone, where it would terminate the server.
    _sub = runZonedGuarded(() => server.listen(_serve), (e, st) {
      if (isAbortError(e)) return;
      app.logger.severe('Uncaught error of a connection', e, st);
    });
    return server;
  }

  void _serve(Request request) {
    var stream = createResponseStreamFromRawRequest(request);
    // A broken connection (e.g. HTTP/2) errors outside the per-request
    // error zone. Left unhandled it would terminate the whole server.
    stream.listen(
      (response) => handleRawRequestSafely(request, response),
      onError: (Object e, StackTrace st) {
        app.logger.warning('Connection error', e, st);
      },
    );
  }

  /// Closes a [server] created by [generateServer], with its connections:
  /// one that never started serving (see [startServer]), or one whose
  /// requests did not finish within [closeTimeout] (see [drain]). Drivers whose server can be closed should
  /// override this; the default does nothing.
  Future<void> closeServer(Server server) async {}

  /// Completes once the connections of the server are closed, after [drain]
  /// stopped accepting requests and those in progress finished: a response
  /// that has been sent may still be being written to its socket, which
  /// ending the process (or isolate) right away would cut off. [drain] waits
  /// for it within [closeTimeout]. The default completes at once.
  Future<void> connectionsClosed() async {}

  /// Shuts down the underlying server: it is [drain]ed, then the shutdown
  /// hooks run, and the app is closed.
  ///
  /// A handler still running after [closeTimeout] cannot be stopped: its
  /// connection is closed, but it runs on while the hooks run and the app is
  /// closed, so it may find services and resources gone.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;

    await drain();

    // Of the apps mounted on it too: their shutdown hooks, while services
    // and configuration are still available, then their close, of those
    // whose last start this ends.
    await app.stop();
  }

  /// Stops accepting requests, and waits up to [closeTimeout] for those in
  /// progress to finish, and their connections to close (see
  /// [connectionsClosed]); any still open then are closed (see
  /// [closeServer]). Unlike [close], it neither runs the
  /// shutdown hooks nor closes the app, so that a driver that shares its app
  /// with another (as [AngelHttp2] does for HTTP/1) can be drained alongside
  /// it. Calling it again returns the same future.
  Future<void> drain() => _draining ??= _drain();

  Future<void> _drain() async {
    // Cancelling stops accepting requests; a dart:io server then closes
    // each connection once its response is sent.
    await _sub?.cancel();
    var elapsed = Stopwatch()..start();
    Duration remaining() {
      var left = closeTimeout - elapsed.elapsed;
      return left.isNegative ? Duration.zero : left;
    }

    var timedOut = false;
    void onTimeout() => timedOut = true;
    if (_inFlight.isNotEmpty) {
      await Future.wait(_inFlight.toList())
          .then<void>((_) {})
          .timeout(remaining(), onTimeout: onTimeout);
    }
    if (!timedOut) {
      await connectionsClosed().timeout(remaining(), onTimeout: onTimeout);
    }
    var server = this.server;
    if (timedOut && server != null) {
      try {
        await closeServer(server);
      } catch (e, st) {
        app.logger.warning('Failed to close the server', e, st);
      }
    }
  }

  Future<RequestContextType> createRequestContext(
    Request request,
    Response response,
  );

  Future<ResponseContextType> createResponseContext(
    Request request,
    Response response, [
    RequestContextType? correspondingRequest,
  ]);

  void setHeader(Response response, String key, String value);

  void setContentLength(Response response, int length);

  void setChunkedEncoding(Response response, bool value);

  /// Whether the client of [request] can receive a chunked response; HTTP/1.0
  /// clients cannot, so a driver for them overrides this.
  bool supportsChunkedEncoding(Request request) => true;

  /// Whether a request that every handler continued past (returned `true`,
  /// or called the `next` of an `around` handler) without answering it is
  /// answered with a `404`, as one of no route is: past a fallback of
  /// middleware, for a path of no route.
  ///
  /// `false` by default, so that a driver that answers such a request
  /// itself keeps doing so, as `angel3_shelf`'s passes it on to a shelf
  /// handler; `AngelHttp` and `AngelHttp2` are `true`.
  bool get notFoundIfUnanswered => false;

  void setStatusCode(Response response, int value);

  void addCookies(Response response, Iterable<Cookie> cookies);

  void writeStringToResponse(Response response, String value);

  void writeToResponse(Response response, List<int> data);

  Future closeResponse(Response response);

  /// Ends the raw [response] of a handler that [ResponseContext.detach]ed it,
  /// then failed with [error], so that the client is not left waiting for a
  /// response the handler will not finish: one with nothing sent is answered
  /// with a `500`, and one partly sent is aborted. One the handler closed, or
  /// whose connection it took, as a WebSocket upgrade does, is left as it
  /// is. It must not throw.
  ///
  /// The default does nothing; [AngelHttp] and [AngelHttp2] end theirs.
  Future<void> endFailedDetachedResponse(
    Response response,
    Object error,
  ) async {}

  Stream<Response> createResponseStreamFromRawRequest(Request request);

  /// Like [handleRawRequest], but never fails: errors that happen outside the
  /// per-request error zone are logged and answered, since left unhandled
  /// they would terminate the whole server.
  ///
  /// A malformed request that cannot become a [RequestContext] (a
  /// [FormatException], or an [HttpException] from parsing its headers) is
  /// answered with `400 Bad Request`, and an [AngelHttpException] with its
  /// status code. Any other error is a server bug, answered with
  /// `500 Internal Server Error`.
  Future<void> handleRawRequestSafely(Request request, Response response) {
    late Future<void> handled;
    handled = _handleRawRequestSafely(
      request,
      response,
    ).whenComplete(() => _inFlight.remove(handled));
    _inFlight.add(handled);
    return handled;
  }

  Future<void> _handleRawRequestSafely(Request request, Response response) {
    return handleRawRequest(request, response).catchError((
      Object e,
      StackTrace st,
    ) {
      var status = _statusCodeForUnhandledError(e);
      if (status >= 500) {
        app.logger.severe('Failed to handle request', e, st);
      } else {
        app.logger.warning('Failed to handle request', e, st);
      }
      try {
        setStatusCode(response, status);
        closeResponse(response);
      } catch (_) {
        // The response may already be unusable.
      }
    });
  }

  /// The status code [handleRawRequestSafely] answers [error] with.
  static int _statusCodeForUnhandledError(Object error) => switch (error) {
    AngelHttpException(:var statusCode) => statusCode,
    FormatException() || HttpException() => 400,
    _ => 500,
  };

  /// Handles a single request.
  Future handleRawRequest(Request request, Response response) {
    // Future.sync turns a synchronous throw into a failed Future, so callers'
    // error handlers see it.
    return Future.sync(() => createRequestContext(request, response)).then((
      req,
    ) {
      return createResponseContext(request, response, req).then((res) {
        Future handle() {
          var path = req.path;
          if (path == '/') path = '';

          Tuple4<
            List,
            Map<String, dynamic>,
            ParseResult<RouteResult>,
            MiddlewarePipeline
          >
          resolveTuple() {
            var r = app.optimizedRouter;
            // Not through the router's own cache: in production this one is
            // in front of it, with the same keys, so it would only miss.
            var resolved = resolveRequest(
              r,
              path,
              req.method,
              strip: false,
              cached: false,
            );
            if (resolved.isEmpty) {
              throw AngelHttpException.notFound();
            }
            var pipeline = MiddlewarePipeline<RequestHandler>(resolved);
            return Tuple4(
              pipeline.handlers,
              resolved.fold<Map<String, dynamic>>(
                <String, dynamic>{},
                (out, r) => out..addAll(r.allParams),
              ),
              resolved.first.parseResult,
              pipeline,
            );
          }

          // The method's length first, so that one key is of one method and
          // path only: of `GET` and `users`, not also of `GE` and `Tusers`,
          // which a method override can ask for. Otherwise a request could
          // cache its routes, as a fallback, for another's.
          var cacheKey = '${req.method.length}:${req.method}$path';
          var tuple = app.environment.isProduction
              ? _cachedResolve(cacheKey, resolveTuple)
              : resolveTuple();
          var line = tuple.item4 as MiddlewarePipeline<RequestHandler>;
          var it = MiddlewarePipelineIterator<RequestHandler>(line);

          req.params.addAll(tuple.item2);

          req.container
            ?..registerSingleton<RequestContext>(req)
            ..registerSingleton<ResponseContext>(res)
            ..registerSingleton<MiddlewarePipeline>(tuple.item4)
            ..registerSingleton<MiddlewarePipeline<RequestHandler>>(line)
            ..registerSingleton<MiddlewarePipelineIterator>(it)
            ..registerSingleton<MiddlewarePipelineIterator<RequestHandler>>(it)
            ..registerSingleton<ParseResult<RouteResult>?>(tuple.item3)
            ..registerSingleton<ParseResult?>(tuple.item3);

          if (!app.environment.isProduction) {
            req.container?.registerSingleton<Stopwatch>(Stopwatch()..start());
          }

          return runPipeline(it, req, res, app).then((continued) {
            // Every handler continued, as a fallback that returns `true`
            // (or calls `next`) does, and none answered: there is no route
            // for the request, as when none matched.
            if (continued && notFoundIfUnanswered && _unanswered(res)) {
              throw AngelHttpException.notFound();
            }
            return sendResponse(request, response, req, res);
          });
        }

        if (useZone == false) {
          Future f;

          try {
            f = handle();
          } catch (e, st) {
            f = Future.error(e, st);
          }

          return f
              .catchError((e, StackTrace st) {
                if (e is FormatException) {
                  throw AngelHttpException.badRequest(message: e.message)
                    ..stackTrace = st;
                }
                throw _unexpected(e, st);
              }, test: (e) => e is! AngelHttpException)
              .catchError((ee, StackTrace st) {
                //print(">>>> Framework error: $ee");
                //var t = (st).runtimeType;
                //print(">>>> StackTrace: $t");
                AngelHttpException e;
                if (ee is AngelHttpException) {
                  e = ee;
                } else {
                  e = _unexpected(ee, st);
                }

                var error = e.error ?? e;
                var trace = Trace.from(StackTrace.current).terse;
                app.logger.severe(e.message, error, trace);

                return handleAngelHttpException(
                  e,
                  st,
                  req,
                  res,
                  request,
                  response,
                );
              });
        } else {
          // Completed explicitly once the request is done: an error inside
          // the request's error zone never reaches listeners outside it, so
          // a future returned from the zone would never complete whenever a
          // handler throws.
          var done = Completer<void>();
          void finish() {
            if (!done.isCompleted) done.complete();
          }

          var zoneSpec = ZoneSpecification(
            print: (self, parent, zone, line) {
              app.logger.info(line);
            },
            handleUncaughtError: (self, parent, zone, error, stackTrace) {
              var trace = Trace.from(stackTrace).terse;

              // TODO: To be revisited
              Future(() {
                    AngelHttpException e;

                    if (error is FormatException) {
                      e = AngelHttpException.badRequest(message: error.message);
                    } else if (error is AngelHttpException) {
                      e = error;
                    } else {
                      e = _unexpected(error, stackTrace);
                    }

                    app.logger.severe(e.message, error, trace);

                    return handleAngelHttpException(
                      e,
                      trace,
                      req,
                      res,
                      request,
                      response,
                    );
                  })
                  .catchError((e, StackTrace st) {
                    var trace = Trace.from(st).terse;
                    closeResponse(response);
                    // Ideally, we won't be in a position where an absolutely fatal error occurs,
                    // but if so, we'll need to log it.
                    app.logger.severe(
                      'Fatal error occurred when processing $uri.',
                      e,
                      trace,
                    );
                  })
                  .whenComplete(finish);
            },
          );

          var zone = Zone.current.fork(specification: zoneSpec);
          req.container?.registerSingleton<Zone>(zone);
          req.container?.registerSingleton<ZoneSpecification>(zoneSpec);

          // If a synchronous error is thrown, it's not caught by `zone.run`,
          // so use a try/catch, and recover when need be.

          try {
            // On failure the error goes to handleUncaughtError, which
            // finishes once the error response has been sent.
            zone.run(() => handle().then((_) => finish()));
          } catch (e, st) {
            zone.handleUncaughtError(e, st);
          }
          return done.future;
        }
      });
    });
  }

  /// The `500` an unexpected [error] of a request is answered with: of its
  /// text in development, and in production of none, as it may tell what
  /// clients should not know, as a connection string. It is logged either
  /// way, as the exception's [AngelHttpException.error].
  AngelHttpException _unexpected(Object? error, StackTrace stackTrace) {
    var message = app.environment.isProduction ? null : error?.toString();
    return message == null
        ? AngelHttpException(stackTrace: stackTrace, error: error)
        : AngelHttpException(
            stackTrace: stackTrace,
            error: error,
            message: message,
          );
  }

  /// Looks up [key] in [Angel.handlerCache], resolving and caching on a miss.
  ///
  /// The cache is LRU-bounded by [Angel.maxHandlerCacheSize]: keys are request
  /// paths, so without a bound, distinct paths (e.g. `/users/1`, `/users/2`)
  /// would grow it indefinitely.
  Tuple4<
    List,
    Map<String, dynamic>,
    ParseResult<RouteResult>,
    MiddlewarePipeline
  >
  _cachedResolve(
    String key,
    Tuple4<
      List,
      Map<String, dynamic>,
      ParseResult<RouteResult>,
      MiddlewarePipeline
    >
    Function()
    resolve,
  ) {
    var cache = app.handlerCache;
    if (cache.maxSize <= 0) return resolve();
    return cache[key] ??= resolve();
  }

  /// Handles an [AngelHttpException].
  Future handleAngelHttpException(
    AngelHttpException e,
    StackTrace st,
    RequestContext? req,
    ResponseContext? res,
    Request request,
    Response response, {
    bool ignoreFinalizers = false,
  }) {
    if (req == null || res == null) {
      try {
        app.logger.severe('500 Internal Server Error', e, st);
        setStatusCode(response, 500);
        writeStringToResponse(response, '500 Internal Server Error');
        closeResponse(response);
      } catch (e) {
        app.logger.severe('500 Internal Server Error', e);
      }
      return Future.value();
    }

    // The status and headers are sent, so an error page would only be
    // appended to the body, under the status already sent.
    if (res.isOpen && res.headersSent) {
      app.logger.severe(
        'Failed after the response headers were sent; the response is '
        'aborted.',
        e.error ?? e,
        st,
      );
      return res.abort(e.error ?? e, st).then((_) => req.close());
    }

    // A handler that detached the response, then failed: it will not finish
    // the response, nor close the request, as it would once done, so the
    // driver ends the one, as far as it can, and the other is closed here,
    // which runs its shutdown hooks.
    if (res.isDetached) {
      return endFailedDetachedResponse(
        response,
        e.error ?? e,
      ).whenComplete(req.close);
    }

    Future handleError;

    if (!res.isOpen) {
      handleError = Future.value();
    } else {
      res.statusCode = e.statusCode;
      handleError = Future.sync(() => app.errorHandler(e, req, res)).then((
        result,
      ) {
        return app.executeHandler(result, req, res).then((_) => res.close());
      });
    }

    return handleError.then(
      (_) => sendResponse(
        request,
        response,
        req,
        res,
        ignoreFinalizers: ignoreFinalizers == true,
      ),
    );
  }

  /// Sends a response.
  Future sendResponse(
    Request request,
    Response response,
    RequestContext req,
    ResponseContext res, {
    bool ignoreFinalizers = false,
  }) {
    // Of a handler that detached the response, which writes and closes it:
    // no finalizers run, and nothing is written to it. The handler closes the
    // request too, as ResponseContext.detach says, unless it fails (see
    // handleAngelHttpException).
    if (res.isDetached) return Future.value();

    //app.logger.fine("Calling SendResponse");
    Future<void> cleanup(_) {
      if (!app.environment.isProduction && req.container!.has<Stopwatch>()) {
        var sw = req.container!.make<Stopwatch>();
        app.logger.fine(
          "${res.statusCode} ${req.method} ${req.uri} (${sw.elapsedMilliseconds} ms)",
        );
      }
      return req.close();
    }

    // TODO: Debugging header
    /*
    for (var key in res.headers.keys) {
      app.logger.fine("Response header key: $key");
    }
    */

    if (!res.isBuffered) {
      //if (res.isOpen) {
      return res.close().then(cleanup);
      //}
      //return Future.value();
    }

    //app.logger.fine("Calling finalizers");

    var finalizers = ignoreFinalizers == true
        ? Future.value()
        : res.runFinalizers(req);

    return finalizers.then((_) {
      //if (res.isOpen) res.close();

      // Chosen before headers are sent, since choosing can add a header.
      var encoding = res.selectedEncoder;
      res.validateHeaders();
      for (var key in res.headers.keys) {
        app.logger.fine("Response header key: $key");
        setHeader(response, key, res.headers[key] ?? '');
      }

      setContentLength(response, res.buffer?.length ?? 0);
      // The length is known, so Content-Length is used unless chunked
      // encoding is asked for (HTTP/1.0 clients do not support it).
      setChunkedEncoding(
        response,
        (res.chunked ?? false) && supportsChunkedEncoding(request),
      );

      var outputBuffer = res.buffer?.toBytes() ?? <int>[];

      if (encoding != null) {
        setHeader(response, 'content-encoding', encoding.name);
        outputBuffer = encoding.encoder.convert(outputBuffer);
        setContentLength(response, outputBuffer.length);
      }

      setStatusCode(response, res.statusCode);
      addCookies(response, res.cookies);
      // HEAD responses carry headers only.
      if (req.method != 'HEAD') writeToResponse(response, outputBuffer);
      return closeResponse(response).then(cleanup);
    });
  }

  /// Runs a [MiddlewarePipeline]. Whether every handler of it continued
  /// (returned `true`, or called the `next` of an `around` handler).
  static Future<bool> runPipeline<
    RequestContextType extends RequestContext,
    ResponseContextType extends ResponseContext
  >(
    MiddlewarePipelineIterator<RequestHandler> it,
    RequestContextType req,
    ResponseContextType res,
    Angel app,
  ) async {
    // Each handler that returns `true` is followed by the next, of its route
    // and then of the routes after it; one made by `around` runs the rest.
    // Awaited, not returned, so the pipeline takes as many microtasks as it
    // did: code relies on them (see the README of performance/issue_2, fix 6).
    var continued = await runHandlers(PipelineHandlers(it), req, res, app);
    return continued;
  }

  /// Whether no handler has answered [res]: it is open, has sent nothing,
  /// has its default status, and buffered nothing.
  static bool _unanswered(ResponseContext res) =>
      res.isOpen &&
      !res.headersSent &&
      res.statusCode == 200 &&
      (res.buffer?.isEmpty ?? true);
}
