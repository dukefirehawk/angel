import 'dart:async';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart' as shelf;
import 'package:stream_channel/stream_channel.dart';

import 'hijack.dart';

/// Creates a [shelf.Request]  analogous to the input [req].
///
/// The request's `context` will contain [req.container] as `angel3_shelf.container`, as well as
/// the provided [context], if any.
///
/// The context will also have the original request available as `angel3_shelf.request`.
///
/// Throws a 400 [AngelHttpException] if the `Host` header is not one.
///
/// If you want to read the request body, you *must* set `keepRawRequestBuffers` to `true`
/// on your application instance.
Future<shelf.Request> convertRequest(
  RequestContext req,
  ResponseContext res, {
  String? handlerPath,
  Map<String, Object>? context,
}) async {
  var app = req.app;
  var headers = <String, String>{};
  req.headers!.forEach((k, v) {
    headers[k] = v.join(',');
  });

  headers.remove(HttpHeaders.transferEncodingHeader);

  void Function(void Function(StreamChannel<List<int>>)) onHijack;
  String protocolVersion;
  Uri requestedUri;

  protocolVersion = '1.1';
  try {
    requestedUri = Uri.parse('http://${req.hostname}');
  } on FormatException {
    throw AngelHttpException.badRequest(message: 'Invalid Host header.');
  }
  requestedUri = requestedUri.replace(path: req.uri!.path);

  var hijacked = Completer<void>();
  onHijack = (void Function(StreamChannel<List<int>> channel) hijack) async {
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

    try {
      var raw = await res.detach();
      if (raw is HttpResponse) {
        // As shelf_io does: the handler gets the socket, and writes the whole
        // HTTP response itself. It is done once it closes the socket.
        var socket = await raw.detachSocket(writeHeaders: false);
        unawaited(
          socket.done.then((_) => closeRequest(), onError: closeRequest),
        );
        hijack(StreamChannel(socket, socket));
        return;
      }

      // Other drivers have no socket to hand over: the channel writes the
      // response body, and is done once it is closed.
      var ctrl = StreamChannelController<List<int>>();
      if (req.hasParsedBody) {
        req.body!.listen(
          ctrl.local.sink.add,
          onError: ctrl.local.sink.addError,
          onDone: ctrl.local.sink.close,
        );
      } else {
        await ctrl.local.sink.close();
      }
      unawaited(
        ctrl.local.stream
            .pipe(res)
            .then((_) => closeRequest(), onError: closeRequest),
      );
      hijack(ctrl.foreign);
    } catch (e, st) {
      app?.logger.severe(
        'An error occurred while hijacking a shelf request',
        e,
        st,
      );
      await closeRequest();
    } finally {
      hijacked.complete();
    }
  };

  var url = req.uri!;

  if (p.isAbsolute(url.path)) {
    url = url.replace(path: url.path.substring(1));
  }

  var request = shelf.Request(
    req.method,
    requestedUri,
    protocolVersion: protocolVersion,
    headers: headers,
    handlerPath: handlerPath,
    url: url,
    body: req.body,
    context: {'angel3_shelf.request': req}
      ..addAll({'angel3_shelf.container': req.container!})
      ..addAll(context ?? {}),
    onHijack: onHijack,
  );
  setHijack(request, hijacked.future);
  return request;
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
    try {
      angelResponse.cookies.addAll([
        for (var cookie in cookies) Cookie.fromSetCookieValue(cookie),
      ]);
      angelResponse.headers.remove('set-cookie');
    } on Exception catch (e) {
      // One that dart:io does not take: they stay joined.
      angelResponse.app?.logger.warning('A cookie could not be read', e);
    }
  }
  angelResponse.statusCode = shelfResponse.statusCode;
  angelResponse.properties['shelf_context'] = shelfResponse.context;
  angelResponse.properties['shelf_response'] = shelfResponse;
  return shelfResponse.read().pipe(angelResponse);
}
