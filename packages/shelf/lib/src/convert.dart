import 'dart:async';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:stream_channel/stream_channel.dart';

import 'hijack.dart';
import 'parsed_body.dart';
import 'raw_cookie.dart';
import 'shelf_response.dart';

/// Creates a [shelf.Request]  analogous to the input [req].
///
/// The request's `context` will contain [req.container] as `angel3_shelf.container`, as well as
/// the provided [context], if any.
///
/// The context will also have the original request available as `angel3_shelf.request`.
///
/// Its `requestedUri` has the scheme that the client used: over HTTP/1, as with
/// `shelf_io`, that of the `X-Forwarded-Proto` header, if a proxy sends one.
/// With a [handlerPath], which the path must start with, its `url` is the rest
/// of the path.
///
/// Throws a 400 [AngelHttpException] if the `Host` header is not one, or the
/// path or the query cannot be decoded.
///
/// If a handler has parsed the body, a JSON or form body is written again of the
/// parsed data. One of `multipart/form-data` fails once it is read.
Future<shelf.Request> convertRequest(
  RequestContext req,
  ResponseContext res, {
  String? handlerPath,
  Map<String, Object>? context,
}) async {
  var app = req.app;
  var headers = <String, String>{};
  req.headers!.forEach((k, v) {
    headers[k] = v.join(k.toLowerCase() == 'cookie' ? '; ' : ',');
  });
  // Over HTTP/2, the headers are without them.
  if (!headers.containsKey('cookie') && req.cookies.isNotEmpty) {
    headers['cookie'] = [
      for (var Cookie(:name, :value) in req.cookies) '$name=$value',
    ].join('; ');
  }

  headers.remove(HttpHeaders.transferEncodingHeader);

  var requestedUri = _requestedUriOf(req);
  var (body, bodyHeaders) = bodyOf(req);
  bodyHeaders.forEach((name, value) {
    if (value == null) {
      headers.remove(name);
    } else {
      headers[name] = value;
    }
  });

  var hijacked = Completer<void>();
  // For a handler that is not waiting for it, as one of its own adapter.
  hijacked.future.ignore();
  Future<void> onHijack(
    void Function(StreamChannel<List<int>> channel) hijack,
  ) async {
    // The response is detached, so the request is closed, which runs its
    // shutdownHooks, once the handler is done with the connection, or once
    // the hijack fails.
    var closing = false;
    Future<void> closeRequest([Object? error, StackTrace? st]) {
      if (error != null) {
        app?.logger.warning('A hijacked shelf connection failed', error, st);
      }
      if (closing) return Future.value();
      closing = true;
      return Future.sync(req.close).catchError((Object e, StackTrace st) {
        app?.logger.severe('Failed to close a hijacked request', e, st);
      });
    }

    void logFailure(Object error, StackTrace st) => app?.logger.severe(
      'An error occurred while hijacking a shelf request',
      error,
      st,
    );

    // Gives [channel] to the handler, which may be asynchronous, and calls
    // [onFailure] if it fails, as nothing else would end the connection.
    void run(
      StreamChannel<List<int>> channel,
      void Function(Object error, StackTrace st) onFailure,
    ) {
      try {
        var result = (hijack as Object? Function(StreamChannel<List<int>>))(
          channel,
        );
        if (result is Future) result.then((_) {}, onError: onFailure);
      } catch (e, st) {
        onFailure(e, st);
      }
    }

    // As shelf_io does: the handler gets the connection, and writes the whole
    // HTTP response itself. It is done once it closes the connection.
    void runWithConnection(StreamChannel<List<int>> channel) {
      var sink = channel.sink;
      unawaited(sink.done.then((_) => closeRequest(), onError: closeRequest));
      run(channel, (e, st) {
        logFailure(e, st);
        if (sink is Socket) {
          sink.destroy();
        } else {
          sink.close().ignore();
        }
        // The sink of a destroyed socket is never done.
        closeRequest();
      });
    }

    try {
      if (req.rawRequest is HttpRequest) {
        var raw = await res.detach() as HttpResponse;
        var socket = await raw.detachSocket(writeHeaders: false);
        runWithConnection(StreamChannel(socket, socket));
      } else if (res is! ShelfResponseContext ||
          !res.hijack(runWithConnection)) {
        // There is no connection to hand over: the channel writes the response
        // body, and the response is done once it is closed.
        var response = StreamController<List<int>>();
        var incoming = switch (body) {
          Stream<List<int>> stream => stream,
          List<int> bytes => Stream.value(bytes),
          _ => const Stream<List<int>>.empty(),
        };
        run(StreamChannel(incoming, response.sink), (e, st) {
          // Once the handler has closed it, the response is complete.
          if (response.isClosed) return logFailure(e, st);
          // The driver logs it.
          response
            ..addError(e, st)
            ..close();
        });
        await response.stream.pipe(res);
      }
      hijacked.complete();
    } catch (e, st) {
      // The driver answers it, if it can.
      hijacked.completeError(e, st);
    }
  }

  var request = shelf.Request(
    req.method,
    requestedUri,
    protocolVersion: '1.1',
    headers: headers,
    handlerPath: handlerPath,
    body: body,
    context: {'angel3_shelf.request': req}
      ..addAll({'angel3_shelf.container': req.container!})
      ..addAll(context ?? {}),
    onHijack: onHijack,
  );
  setHijack(request, hijacked.future);
  return request;
}

/// The absolute URI of [req], with the scheme that its client used.
Uri _requestedUriOf(RequestContext req) {
  try {
    var host = Uri.parse('http://${req.hostname}');
    var uri = req.uri!;
    var path = uri.path;
    var requested = Uri(
      scheme: _schemeOf(req),
      host: host.host,
      port: host.hasPort ? host.port : null,
      path: path.startsWith('/') ? path : '/$path',
      query: uri.hasQuery ? uri.query : null,
    );
    // Which shelf decodes, and would fail on.
    requested
      ..pathSegments
      ..queryParametersAll;
    return requested;
  } on FormatException {
    throw AngelHttpException.badRequest(message: 'Invalid Host header or URL.');
  }
}

String _schemeOf(RequestContext req) {
  String? scheme;
  try {
    scheme = switch (req.rawRequest) {
      HttpRequest(:var requestedUri) ||
      shelf.Request(:var requestedUri) => requestedUri.scheme,
      _ => req.uri?.scheme,
    };
  } on FormatException {
    // Of an invalid X-Forwarded-Proto header.
  }
  return scheme == 'https' ? 'https' : 'http';
}

/// Applies the state of the [shelfResponse] into the [angelResponse].
///
/// Merges all headers, sets the status code, and writes the body.
///
/// In addition, the response's context will be available in `angelResponse.properties`
/// as `shelf_context`.
Future mergeShelfResponse(
  shelf.Response shelfResponse,
  ResponseContext angelResponse,
) {
  angelResponse.headers.addAll(shelfResponse.headers);
  // Several are joined there, which browsers do not split.
  var cookies = shelfResponse.headersAll['set-cookie'];
  if (cookies != null && cookies.length > 1) {
    angelResponse.headers.remove('set-cookie');
    angelResponse.cookies.addAll(cookies.map(RawCookie.new));
  }
  angelResponse.statusCode = shelfResponse.statusCode;
  angelResponse.properties['shelf_context'] = shelfResponse.context;
  angelResponse.properties['shelf_response'] = shelfResponse;
  // As shelf_io does: each part of the body is sent at once, if it is `false`.
  // Over an AngelShelf, shelf gets it with the context.
  if (shelfResponse.context['shelf.io.buffer_output'] case bool buffers) {
    if (angelResponse.rawResponse case HttpResponse raw) {
      raw.bufferOutput = buffers;
    }
  }
  return shelfResponse.read().cast<List<int>>().pipe(angelResponse);
}
