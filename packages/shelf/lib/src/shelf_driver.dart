import 'dart:async';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf.dart';

import 'shelf_request.dart';
import 'shelf_response.dart';

Future<Stream<Request>> process(dynamic param1, int param2) {
  return Future.value(Stream.empty());
}

class AngelShelf
    extends
        Driver<
          shelf.Request,
          ShelfResponseContext?,
          Stream<shelf.Request>,
          ShelfRequestContext,
          ShelfResponseContext
        > {
  final StreamController<shelf.Request> incomingRequests = StreamController();

  final FutureOr<shelf.Response> Function()? notFound;

  AngelShelf(Angel app, {FutureOr<shelf.Response> Function()? notFound})
    : notFound = notFound ?? (() => shelf.Response.notFound('Not Found')),
      super(app, process, useZone: false) {
    // Inject a final handler that will keep responses open, if we are using the
    // driver as a middleware.
    app.fallback((req, res) {
      if (res is ShelfResponseContext) {
        res.closeSilently();
      }
      return true;
    });
  }

  @override
  Future<void> close() {
    incomingRequests.close();
    return super.close();
  }

  @override
  Future<Stream<shelf.Request>> Function(dynamic, int) get serverGenerator =>
      (_, _) async => incomingRequests.stream;

  static UnsupportedError _unsupported() => UnsupportedError(
    'AngelShelf cannot mount a standalone server, or return a URI.',
  );

  /// Answers a request that failed [checkRequestFraming] through Angel's
  /// error pipeline, so `app.errorHandler`, finalizers and logging apply as
  /// for any other error.
  ///
  /// The request context drops the framing headers (see
  /// [ShelfRequestContext.framingError]); the error response never reads the
  /// body.
  Future<shelf.Response> _rejectFraming(
    AngelHttpException e,
    StackTrace st,
    shelf.Request request,
  ) async {
    app.logger.warning(e.message, e, st);
    var response = ShelfResponseContext(app);
    var req = await createRequestContext(request, response);
    var res = await createResponseContext(req.rawRequest, response, req);
    return handleAngelHttpException(e, st, req, res, req.rawRequest, response);
  }

  /// Runs the handlers, and returns their response: once they are done, or
  /// already when one streams its body, as it then waits for shelf to read it.
  /// `null` if none answered.
  Future<shelf.Response?> _respond(shelf.Request request) {
    var response = ShelfResponseContext(app);
    var answer = Completer<shelf.Response?>();
    response.handedOver.then((handedOver) {
      if (!answer.isCompleted) answer.complete(handedOver);
    });
    Future.sync(() => handleRawRequest(request, response)).then(
      (result) {
        if (answer.isCompleted) return;
        answer.complete(
          result is shelf.Response
              ? result
              : response.isOpen
              ? null
              : response.shelfResponse,
        );
      },
      onError: (Object e, StackTrace st) {
        if (!answer.isCompleted) {
          answer.completeError(e, st);
        } else {
          app.logger.severe('Failed after the response was sent', e, st);
        }
      },
    );
    return answer.future;
  }

  Future<shelf.Response> handler(shelf.Request request) async {
    shelf.Request checked;
    try {
      checked = checkRequestFraming(request);
    } on AngelHttpException catch (e, st) {
      return _rejectFraming(e, st, request);
    }
    return await _respond(checked) ?? await notFound!();
  }

  shelf.Handler middleware(shelf.Handler handler) {
    return (request) async {
      shelf.Request checked;
      try {
        checked = checkRequestFraming(request);
      } on AngelHttpException catch (e, st) {
        return _rejectFraming(e, st, request);
      }
      // The checked request, so the inner handler can read its length.
      return await _respond(checked) ?? await handler(checked);
    };
  }

  @override
  Future<shelf.Response> handleAngelHttpException(
    AngelHttpException e,
    StackTrace st,
    RequestContext? req,
    ResponseContext? res,
    shelf.Request request,
    ShelfResponseContext? response, {
    bool ignoreFinalizers = false,
  }) async {
    response?.clearFailure();
    await super.handleAngelHttpException(
      e,
      st,
      req,
      res,
      request,
      response,
      ignoreFinalizers: ignoreFinalizers,
    );
    return response!.shelfResponse;
  }

  @override
  void addCookies(ShelfResponseContext? response, Iterable<Cookie> cookies) {
    // Nothing: `shelfResponse` has those of the response itself.
  }

  @override
  Future closeResponse(ShelfResponseContext? response) {
    return response!.close();
  }

  @override
  Future<void> endFailedDetachedResponse(
    ShelfResponseContext? response,
    Object error,
  ) async => response!.failDetached(error);

  @override
  Uri get uri => throw _unsupported();

  static final RegExp _straySlashes = RegExp(r'(^/+)|(/+$)');

  @override
  Future<ShelfRequestContext> createRequestContext(
    shelf.Request request,
    ShelfResponseContext? response,
  ) {
    var path = request.url.path.replaceAll(_straySlashes, '');
    if (path.isEmpty) path = '/';
    var rq = ShelfRequestContext(
      app,
      app.container.createChild(),
      request,
      path,
    );
    return Future.value(rq);
  }

  @override
  Future<ShelfResponseContext> createResponseContext(
    shelf.Request request,
    ShelfResponseContext? response, [
    ShelfRequestContext? correspondingRequest,
  ]) {
    // Return the original response.
    return Future.value(response!..correspondingRequest = correspondingRequest);
  }

  @override
  Stream<ShelfResponseContext?> createResponseStreamFromRawRequest(
    shelf.Request request,
  ) {
    return Stream.fromIterable([null]);
  }

  @override
  void setChunkedEncoding(ShelfResponseContext? response, bool value) {
    response!.chunked = value;
  }

  @override
  void setContentLength(ShelfResponseContext? response, int length) {
    response!.contentLength = length;
  }

  @override
  void setHeader(ShelfResponseContext? response, String key, String value) {
    response!.headers[key] = value;
  }

  @override
  void setStatusCode(ShelfResponseContext? response, int value) {
    response!.statusCode = value;
  }

  @override
  void writeStringToResponse(ShelfResponseContext? response, String value) {
    response!.write(value);
  }

  @override
  void writeToResponse(ShelfResponseContext? response, List<int> data) {
    response!.add(data);
  }
}
