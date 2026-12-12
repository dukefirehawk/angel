import 'dart:async';
import 'dart:convert';
import 'dart:io'
    show
        ContentType,
        Cookie,
        HttpRequest,
        HttpResponse,
        HttpException,
        HttpServer,
        HttpStatus,
        Platform,
        SecurityContext;

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_route/string_util.dart';
import 'package:path/path.dart' as p;

import '../core/abort.dart';
import '../core/core.dart';
import 'bind_secure.dart';
import 'connections.dart';
import 'headers.dart';
import 'http_request_context.dart';
import 'http_response_context.dart';

typedef ServerGeneratorType = Future<HttpServer> Function(dynamic, int);

/// Adapts `dart:io`'s [HttpServer] to serve Angel.
class AngelHttp
    extends
        Driver<
          HttpRequest,
          HttpResponse,
          HttpServer,
          HttpRequestContext,
          HttpResponseContext
        > {
  @override
  Uri get uri {
    return Uri(
      scheme: _secure ? 'https' : 'http',
      host: server?.address.address,
      port: server?.port,
    );
  }

  final bool _secure;

  AngelHttp._(
    super.app,
    super.serverGenerator,
    bool useZone, [
    this._secure = false,
  ]) : super(useZone: useZone);

  factory AngelHttp(Angel app, {bool useZone = true}) {
    return AngelHttp._(app, HttpServer.bind, useZone);
  }

  /// An instance mounted on a server started by the [serverGenerator].
  factory AngelHttp.custom(
    Angel app,
    ServerGeneratorType serverGenerator, {
    bool useZone = true,
    Map<String, String> headers = const {},
  }) {
    return AngelHttp._(app, serverGenerator, useZone);
  }

  /// An HTTPS server of [context].
  ///
  /// If [requestClientCertificate], the server asks each client for a
  /// certificate (mutual TLS), which [RequestContext.clientCertificate]
  /// gives. A client may still connect without one. Trust the
  /// certificates that may sign one with [SecurityContext.setClientAuthorities]
  /// and [SecurityContext.setTrustedCertificates]: a client whose certificate
  /// does not verify fails the handshake.
  ///
  /// If [requireClientCertificate], the server asks for one too, and a
  /// client that presents none fails the handshake: every request then has
  /// a [RequestContext.clientCertificate].
  factory AngelHttp.fromSecurityContext(
    Angel app,
    SecurityContext context, {
    bool useZone = true,
    bool requestClientCertificate = false,
    bool requireClientCertificate = false,
  }) {
    return AngelHttp._(
      app,
      (address, int port) {
        return bindSecure(
          address,
          port,
          context,
          requestClientCertificate: requestClientCertificate,
          requireClientCertificate: requireClientCertificate,
        );
      },
      useZone,
      true,
    );
  }

  /// Creates an HTTPS server.
  ///
  /// Provide paths to a certificate chain and server key (both .pem).
  /// If no password is provided, a random one will be generated upon running
  /// the server.
  ///
  /// [requestClientCertificate] and [requireClientCertificate] are as of
  /// [AngelHttp.fromSecurityContext]:
  /// give [clientAuthoritiesPath], a .pem of the certificates that may sign
  /// a client's, to trust them.
  ///
  /// Each path is of a file, as [resolveFilePath] reads it: an absolute one,
  /// as `C:\certs\server.pem` on Windows, as it is, and a relative one of the
  /// directory of the script.
  factory AngelHttp.secure(
    Angel app,
    String certificateChainPath,
    String serverKeyPath, {
    String? password,
    bool useZone = true,
    bool requestClientCertificate = false,
    bool requireClientCertificate = false,
    String? clientAuthoritiesPath,
  }) {
    var certificateChain = resolveFilePath(certificateChainPath);
    var serverKey = resolveFilePath(serverKeyPath);
    var serverContext = SecurityContext();
    serverContext.useCertificateChain(certificateChain, password: password);
    serverContext.usePrivateKey(serverKey, password: password);
    if (clientAuthoritiesPath != null) {
      var authorities = resolveFilePath(clientAuthoritiesPath);
      serverContext
        ..setClientAuthorities(authorities)
        ..setTrustedCertificates(authorities);
    }

    return AngelHttp.fromSecurityContext(
      app,
      serverContext,
      useZone: useZone,
      requestClientCertificate: requestClientCertificate,
      requireClientCertificate: requireClientCertificate,
    );
  }

  /// The file of [path], as [AngelHttp.secure] reads its paths:
  ///
  /// * an absolute path, as `C:\certs\server.pem` on Windows or
  ///   `/etc/certs/server.pem`, as it is;
  /// * a `file:` URI, as `file:///etc/certs/server.pem`, as its path;
  /// * a relative path, of either separator on Windows, of the directory of
  ///   [Platform.script] if it is a file, as of `dart run`, and else of the
  ///   current directory.
  ///
  /// The path was resolved as a URI of the script, where a Windows path is
  /// not one: `C:\certs\server.pem` was of a scheme `c`, which failed.
  static String resolveFilePath(String path) {
    if (path.startsWith('file:')) return Uri.parse(path).toFilePath();
    if (p.isAbsolute(path)) return path;
    var script = Platform.script;
    if (script.isScheme('file')) {
      return p.normalize(p.join(p.dirname(script.toFilePath()), path));
    }
    return p.absolute(path);
  }

  /// Handles [request], for use with a server created outside of
  /// [startServer]. Like [handleRawRequestSafely], the returned future never
  /// fails: a malformed request gets `400 Bad Request`, and an error in the
  /// server `500 Internal Server Error`; both are logged.
  Future handleRequest(HttpRequest request) =>
      handleRawRequestSafely(request, request.response);

  @override
  void addCookies(HttpResponse response, Iterable<Cookie> cookies) =>
      response.cookies.addAll(cookies);

  @override
  Future<void> close() async {
    return await super.close();
  }

  /// Removes the given default headers of the server's responses, as
  /// [HttpHeadersValues.removeValues] does: a list removes each of its
  /// values, a value matches exactly, or ignoring case if nothing matches
  /// exactly, and a `null` value removes the header, whatever its values.
  void removeResponseHeader(Map<String, Object?> headers) {
    headers.keys.forEach(checkHeaderName);
    server?.defaultResponseHeaders.removeValues(headers);
  }

  /// Adds default headers to the server's responses, as
  /// [HttpHeadersValues.addValues] does: each value of a list, skipping a
  /// `null`. A header that a handler sets replaces one of the same name.
  ///
  /// A header that cannot be sent throws an [ArgumentError], and none of
  /// [headers] is added.
  void addResponseHeader(Map<String, Object?> headers) {
    checkHeaders(headers);
    server?.defaultResponseHeaders.addValues(headers);
  }

  @override
  Future<void> closeServer(HttpServer server) => server.close(force: true);

  /// Waits until `dart:io` has closed every connection, as it does once its
  /// response is sent.
  @override
  Future<void> connectionsClosed() async {
    var server = this.server;
    if (server != null) await allConnectionsClosed(server);
  }

  @override
  Future closeResponse(HttpResponse response) => response.close();

  /// `dart:io` refuses a status code once the headers are sent, and an error
  /// once the response is closed or its socket detached: each says what the
  /// handler did with the response.
  @override
  Future<void> endFailedDetachedResponse(
    HttpResponse response,
    Object error,
  ) async {
    try {
      response
        ..statusCode = HttpStatus.internalServerError
        ..headers.contentType = ContentType.text
        ..write('500 Internal Server Error');
      await response.close();
      return;
    } on StateError {
      // The headers are sent.
    } catch (_) {
      return;
    }
    try {
      response.addError(abortErrorOf(error));
      await response.done.then((_) {}, onError: (_) {});
    } catch (_) {
      // Closed, or its socket taken.
    }
  }

  @override
  Future<HttpRequestContext> createRequestContext(
    HttpRequest request,
    HttpResponse response,
  ) {
    var path = stripStraySlashes(request.uri.path);
    if (path.isEmpty) path = '/';
    return HttpRequestContext.from(request, app, path);
  }

  @override
  Future<HttpResponseContext> createResponseContext(
    HttpRequest request,
    HttpResponse response, [
    HttpRequestContext? correspondingRequest,
  ]) {
    var context = HttpResponseContext(response, app, correspondingRequest);
    context.serializer = (app.serializer ?? json.encode);
    context.encoders.addAll(app.encoders);
    return Future<HttpResponseContext>.value(context);
  }

  @override
  Stream<HttpResponse> createResponseStreamFromRawRequest(
    HttpRequest request,
  ) => Stream.fromIterable([request.response]);

  /// Asking for chunked encoding on an HTTP/1.0 response is ignored, as
  /// those clients cannot receive it (see [supportsChunkedEncoding]); any
  /// other failure is thrown.
  @override
  void setChunkedEncoding(HttpResponse response, bool value) {
    try {
      response.headers.chunkedTransferEncoding = value;
    } on HttpException catch (e) {
      // dart:io reports HTTP/1.0 only through this message.
      if (!value || !e.message.contains('HTTP 1.0')) rethrow;
    }
  }

  /// A request that every handler continued past without answering it is a
  /// `404`, as one of no route is.
  @override
  bool get notFoundIfUnanswered => true;

  /// HTTP/1.0 has no chunked encoding; Content-Length is sent instead.
  @override
  bool supportsChunkedEncoding(HttpRequest request) =>
      request.protocolVersion != '1.0';

  @override
  void setContentLength(HttpResponse response, int length) =>
      response.headers.contentLength = length;

  @override
  void setHeader(HttpResponse response, String key, String value) =>
      response.headers.set(key, value);

  @override
  void setStatusCode(HttpResponse response, int value) =>
      response.statusCode = value;

  @override
  void writeStringToResponse(HttpResponse response, String value) =>
      response.write(value);

  @override
  void writeToResponse(HttpResponse response, List<int> data) =>
      response.add(data);
}
