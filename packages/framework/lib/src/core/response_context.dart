library;

import 'dart:async';
import 'dart:convert';
import 'dart:convert' as c show json;
import 'dart:io' show BytesBuilder, Cookie;
import 'dart:typed_data';

import 'package:angel3_http_exception/angel3_http_exception.dart';
import 'package:angel3_route/angel3_route.dart';
import 'package:collection/collection.dart' show IterableExtension;
import 'package:file/file.dart';
import 'package:http_parser/http_parser.dart';
import 'package:mime/mime.dart';

import 'controller.dart';
import 'request_context.dart';
import 'server.dart' show Angel;
import 'quality_list.dart';
import '../util.dart';

final RegExp _straySlashes = RegExp(r'(^/+)|(/+$)');

/// Whether each ASCII character may be in a header name (an RFC 9110 token).
final List<bool> _tokenChars = () {
  var table = List<bool>.filled(128, false);
  const symbols = "!#\$%&'*+-.^_`|~";
  for (var c in symbols.codeUnits) {
    table[c] = true;
  }
  for (var c = 0x30; c <= 0x39; c++) {
    table[c] = true;
  }
  for (var c = 0x41; c <= 0x5a; c++) {
    table[c] = true;
    table[c + 0x20] = true;
  }
  return table;
}();

/// A convenience wrapper around an outgoing HTTP request.
abstract class ResponseContext<RawResponse>
    implements StreamConsumer<List<int>>, StreamSink<List<int>>, StringSink {
  final Map properties = {};
  final CaseInsensitiveMap<String> _headers = _ValidatingHeaders.defaults();

  //final log = Logger('ResponseContext');

  /// The completer of [done], made in the zone that first reads it: a
  /// future's error is not delivered across error zones, so one made here, in
  /// the zone the response is created in, would never fail for a handler
  /// awaiting it in the request's error zone.
  Completer<void>? _done;

  /// Whether [done] has completed, and with what error, if any.
  bool _doneCompleted = false;
  Object? _doneError;
  StackTrace? _doneStackTrace;
  int _statusCode = 200;

  /// The [Angel] instance that is sending a response.
  Angel? app;

  /// Is `Transfer-Encoding` chunked?
  bool? chunked;

  /// Any and all cookies to be sent to the user.
  final List<Cookie> cookies = [];

  /// A set of [Converter] objects that can be used to encode response data.
  ///
  /// At most one encoder will ever be used to convert data.
  final Map<String, Converter<List<int>, List<int>>> encoders = {};

  /// Whether [name] is a valid HTTP header name (an RFC 9110 token).
  static bool isValidHeaderName(String name) {
    if (name.isEmpty) return false;
    for (var i = 0; i < name.length; i++) {
      var c = name.codeUnitAt(i);
      if (c > 0x7f || !_tokenChars[c]) return false;
    }
    return true;
  }

  /// Whether [value] can be sent as an HTTP header value: visible ASCII,
  /// space and tab, the same rule `dart:io` enforces.
  static bool isValidHeaderValue(String value) {
    for (var i = 0; i < value.length; i++) {
      var c = value.codeUnitAt(i);
      if (c != 0x09 && (c < 0x20 || c > 0x7e)) return false;
    }
    return true;
  }

  /// Throws a 500 [AngelHttpException] naming any of [headers] that cannot
  /// be sent, after removing them so that the error response can be.
  ///
  /// Called before headers are sent, so an invalid header set by the app
  /// fails the same clear way on every transport. Headers set with `[]=`
  /// were checked already, so this checks them only if a map method that
  /// bypasses `[]=` was used since.
  void validateHeaders() {
    var headers = this.headers;
    if (headers is _ValidatingHeaders && !headers._mayBeInvalid) return;
    var invalid = [
      for (var name in headers.keys)
        if (!isValidHeaderName(name) || !isValidHeaderValue(headers[name]!))
          name,
    ];
    if (headers is _ValidatingHeaders) headers._checked();
    if (invalid.isEmpty) return;
    invalid.forEach(headers.remove);
    throw AngelHttpException(
      message:
          'Invalid response header ${invalid.map((n) => '"$n"').join(', ')}: '
          'names must be tokens and values visible ASCII.',
    );
  }

  bool _finalizersStarted = false;

  /// Whether [Angel.responseFinalizers] have yet to run for this response.
  bool get hasPendingFinalizers =>
      !_finalizersStarted &&
      correspondingRequest != null &&
      (app?.responseFinalizers.isNotEmpty ?? false);

  /// Runs [Angel.responseFinalizers] for this response, at most once.
  ///
  /// Buffered responses run them once the handler is done, so they can read
  /// and rewrite [buffer]. Unbuffered responses run them just before headers
  /// are sent: finalizers can still change [headers], [statusCode] and
  /// [cookies], but no body has been written yet. Finalizers that need the
  /// body should check [isBuffered]. They must not call [close]. They do not
  /// run on a [detach]ed response.
  Future<void> runFinalizers([RequestContext? request]) async {
    var req = request ?? correspondingRequest;
    var finalizers = app?.responseFinalizers;
    if (_finalizersStarted ||
        req == null ||
        finalizers == null ||
        finalizers.isEmpty) {
      return;
    }
    _finalizersStarted = true;
    for (var finalizer in List.of(finalizers)) {
      await finalizer(req, this);
    }
  }

  ({String name, Converter<List<int>, List<int>> encoder})? _selectedEncoder;
  bool _encoderSelected = false;

  /// The encoder from [encoders] to apply to this response, chosen by the
  /// request's `Accept-Encoding` header, or `null` for none.
  ///
  /// Chosen once, on first access (normally when output starts), so handlers
  /// can still change [encoders] before writing. A body that is already
  /// encoded (a `content-encoding` header is set, e.g. for a precompressed
  /// file), a 204 or 304 response, which has no body, or a 206, whose
  /// `Content-Range` gives offsets of the unencoded bytes, is not encoded.
  ///
  /// When [encoders] is not empty, choosing also adds `Vary: Accept-Encoding`
  /// to [headers], so shared caches keep encoded and plain responses apart.
  ({String name, Converter<List<int>, List<int>> encoder})?
  get selectedEncoder {
    if (!_encoderSelected) {
      _encoderSelected = true;
      if (encoders.isNotEmpty) _varyByAcceptEncoding();
      if (!headers.containsKey('content-encoding') &&
          statusCode != 204 &&
          statusCode != 206 &&
          statusCode != 304) {
        _selectedEncoder = selectEncoder(
          encoders,
          correspondingRequest?.headers?.value('accept-encoding'),
        );
      }
    }
    return _selectedEncoder;
  }

  void _varyByAcceptEncoding() {
    var vary = headers['vary'];
    if (vary == null || vary.trim().isEmpty) {
      headers['vary'] = 'Accept-Encoding';
    } else if (vary.trim() != '*' &&
        !vary
            .split(',')
            .any((v) => v.trim().toLowerCase() == 'accept-encoding')) {
      headers['vary'] = '$vary, Accept-Encoding';
    }
  }

  /// Picks the first encoder in [encoders] named by [acceptEncoding], in the
  /// client's order, ignoring case. `*` picks any encoder not rejected with
  /// `q=0`; entries with `q=0` are skipped.
  static ({String name, Converter<List<int>, List<int>> encoder})?
  selectEncoder(
    Map<String, Converter<List<int>, List<int>>> encoders,
    String? acceptEncoding,
  ) {
    if (encoders.isEmpty || acceptEncoding == null) return null;

    var (:accepted, :rejected) = parseQualityList(acceptEncoding);

    for (var name in accepted) {
      var key = name == '*'
          ? encoders.keys.firstWhereOrNull(
              (k) => !rejected.contains(k.toLowerCase()),
            )
          : encoders.keys.firstWhereOrNull((k) => k.toLowerCase() == name);
      if (key != null) return (name: key, encoder: encoders[key]!);
    }

    return null;
  }

  /// A [Map] of data to inject when `res.render` is called.
  ///
  /// This can be used to reduce boilerplate when using templating engines.
  final Map<String, dynamic> renderParams = {};

  /// Points to the [RequestContext] corresponding to this response.
  RequestContext? get correspondingRequest;

  /// Completes once the response is closed (see [close]), or with the first
  /// error passed to [addError]. Never completes for a [detach]ed response.
  @override
  Future get done {
    var done = _done;
    if (done != null) return done.future;
    if (_doneCompleted) {
      var error = _doneError;
      return error == null
          ? Future.value()
          : Future.error(error, _doneStackTrace);
    }
    return (_done = Completer<void>()).future;
  }

  /// Completes [done], once.
  void _completeDone([Object? error, StackTrace? stackTrace]) {
    if (_doneCompleted) return;
    _doneCompleted = true;
    _doneError = error;
    _doneStackTrace = stackTrace;
    var done = _done;
    if (done == null) return;
    if (error == null) {
      done.complete();
    } else {
      done.completeError(error, stackTrace);
    }
  }

  /// Headers that will be sent to the user.
  ///
  /// Note that if you have already started writing to the underlying stream, headers will not persist.
  CaseInsensitiveMap<String> get headers => _headers;

  /// Serializes response data into a String.
  ///
  /// The default is conversion into JSON via `json.encode`.
  ///
  /// If you are 100% sure that your response handlers will only
  /// be JSON-encodable objects (i.e. primitives, `List`s and `Map`s),
  /// then consider setting [serializer] to `JSON.encode`.
  ///
  /// To set it globally for the whole [app], use the following helper:
  /// ```dart
  /// app.injectSerializer(JSON.encode);
  /// ```
  FutureOr<String> Function(dynamic) serializer = c.json.encode;

  /// This response's status code.
  int get statusCode => _statusCode;

  set statusCode(int value) {
    if (!isOpen) {
      throw closed();
    } else {
      _statusCode = value; // ?? 200;
    }
  }

  /// Returns `true` if the response is still available for processing by Angel.
  ///
  /// If it is `false`, then Angel will stop executing handlers.
  bool get isOpen;

  /// Returns `true` if response data is being written to a buffer, rather than to the underlying stream.
  bool get isBuffered;

  /// Whether the status and headers have been sent, as by an unbuffered
  /// response that has started its body. After that, an error can no longer
  /// be answered with an error response: the response is [abort]ed instead.
  bool get headersSent => false;

  /// Ends a response whose [headersSent] after a failure, so that the client
  /// sees it fail rather than a complete response: the connection (HTTP/1)
  /// or stream (HTTP/2) is closed abruptly. By default, [close]s it.
  Future<void> abort(Object error, [StackTrace? stackTrace]) => close();

  /// A set of UTF-8 encoded bytes that will be written to the response.
  BytesBuilder? get buffer;

  /// How many bytes were written to the body, but not sent yet: those in the
  /// [buffer], or, if unbuffered, those that wait for the
  /// [Angel.responseFinalizers] to run.
  int get unsentLength => buffer?.length ?? 0;

  /// Drops what was written to the body, but not sent yet, as after a failure,
  /// but for the first [keep] bytes: an [unsentLength] from before. It leaves
  /// the status, headers and cookies, and a response that was closed.
  ///
  /// With [reopen], a [close] that still waits for the finalizers is not carried
  /// out, so that another answer can be given, as an error: close it again
  /// then. A finalizer that only drops the body leaves it `false`.
  void discardUnsent({int keep = 0, bool reopen = false}) {
    RangeError.checkNotNegative(keep, 'keep');
    var written = buffer;
    if (!isOpen || written == null || written.length <= keep) return;
    var bytes = written.takeBytes();
    written.add(Uint8List.sublistView(bytes, 0, keep));
  }

  /// The underlying [RawResponse] under this instance.
  RawResponse get rawResponse;

  /// Signals Angel that the response is being held alive deliberately, and that the framework should not automatically close it.
  ///
  /// This is mostly used in situations like WebSocket handlers, where the connection should remain
  /// open indefinitely.
  ///
  /// The [correspondingRequest] is not closed either, once the handlers have
  /// run: it keeps its headers, cookies, IP address and `params`, and its
  /// `shutdownHooks` do not run, as the handler that detached it may still
  /// use them. Call its `close` once done with it, to run them. If the
  /// handler fails after it detaches, the request is closed then.
  ///
  /// A value that the handler returns is not sent either, but ignored, also
  /// `true`: no handler runs after it.
  ///
  /// Nothing more is sent on it: the [Angel.responseFinalizers] do not run,
  /// and the headers, status and [buffer], of a buffered response, are not
  /// written to it, as the handler writes to it itself. But if the handler
  /// fails, as it will not finish it, the driver ends it as far as it can:
  /// `AngelHttp` answers one with nothing sent with a `500`, and aborts one
  /// partly sent, and `AngelHttp2` resets the stream (see
  /// `Driver.endFailedDetachedResponse`). An uncaught error in the request's
  /// zone, of what the handler left running, as a WebSocket's actions, is
  /// only logged, even before the handlers have finished: the request stays
  /// open, and the response as it is.
  FutureOr<RawResponse> detach();

  /// Whether [detach] has been called, after which the framework closes
  /// neither this response nor its request. `false` of a response that
  /// cannot be detached so.
  bool get isDetached => false;

  /// Gets or sets the content length to send back to a client.
  ///
  /// Returns `null` if the header is invalidly formatted.
  int? get contentLength {
    return int.tryParse(headers['content-length'] ?? '-1');
  }

  /// Gets or sets the content length to send back to a client.
  ///
  /// If [value] is `null`, then the header will be removed.
  set contentLength(int? value) {
    if (value == null || value == -1) {
      headers.remove('content-length');
    } else {
      headers['content-length'] = value.toString();
    }
  }

  /// Gets or sets the content type to send back to a client.
  ///
  /// It is the `content-type` header, parsed; `text/plain` if there is none,
  /// or it does not parse.
  MediaType get contentType {
    var header = headers['content-type'];
    if (header == null) return _textPlain;
    return _parsedContentTypes[header] ?? _parseContentType(header);
  }

  /// The fallback [contentType].
  static final MediaType _textPlain = MediaType('text', 'plain');

  /// [contentType]s already parsed, by header. Parsing is regex-based and
  /// runs for every response (headers are sent from [contentType]), and an
  /// app sends few distinct content types, so they are kept; [MediaType] is
  /// immutable, so they can be shared. Cleared when [_maxParsedContentTypes]
  /// is reached, so headers that vary without end cannot grow it.
  static final Map<String, MediaType> _parsedContentTypes = {};
  static const int _maxParsedContentTypes = 256;

  static MediaType _parseContentType(String header) {
    MediaType parsed;
    try {
      parsed = MediaType.parse(header);
    } on FormatException {
      parsed = _textPlain;
    }
    if (_parsedContentTypes.length >= _maxParsedContentTypes) {
      _parsedContentTypes.clear();
    }
    return _parsedContentTypes[header] = parsed;
  }

  /// Gets or sets the content type to send back to a client.
  set contentType(MediaType value) {
    headers['content-type'] = value.toString();
  }

  static StateError closed() => StateError('Cannot modify a closed response.');

  /// Sends a download as a response.
  ///
  /// The client sees [filename], or else the file's base name; never its
  /// path on the server. A missing file is a 404. `HEAD` requests get the
  /// headers only.
  Future<void> download(File file, {String? filename}) async {
    if (!isOpen) throw closed();
    if (!await file.exists()) throw AngelHttpException.notFound();

    headers['content-disposition'] = attachmentDisposition(
      filename ?? file.basename,
    );
    contentType = _fileContentType(file);
    contentLength = await file.length();

    if (correspondingRequest?.method != 'HEAD') {
      if (!isBuffered) {
        await addStream(file.openRead());
      } else {
        buffer!.add(await file.readAsBytes());
      }
    }
    await close();
  }

  /// Builds an `attachment` Content-Disposition header value for [filename]
  /// (RFC 6266), safe for any name: a quoted ASCII fallback, plus a
  /// UTF-8 `filename*` parameter when the name needs one.
  static String attachmentDisposition(String filename) {
    var fallback = StringBuffer();
    for (var c in filename.runes) {
      var printable = c >= 0x20 && c < 0x7f && c != 0x22 && c != 0x5c;
      fallback.write(printable ? String.fromCharCode(c) : '_');
    }

    var header = 'attachment; filename="$fallback"';
    if (fallback.toString() != filename) {
      // RFC 8187 attr-chars: encodeComponent also leaves ' ( ) * as-is.
      var encoded = Uri.encodeComponent(filename)
          .replaceAll("'", '%27')
          .replaceAll('(', '%28')
          .replaceAll(')', '%29')
          .replaceAll('*', '%2A');
      header += "; filename*=UTF-8''$encoded";
    }
    return header;
  }

  MediaType _fileContentType(File file) {
    var mimeType =
        app?.mimeTypeResolver.lookup(file.path) ?? lookupMimeType(file.path);
    return mimeType == null
        ? MediaType('application', 'octet-stream')
        : MediaType.parse(mimeType);
  }

  /// Prevents more data from being written to the response, and locks it entire from further editing.
  @override
  Future<void> close() {
    if (buffer is LockableBytesBuilder) {
      (buffer as LockableBytesBuilder).lock();
    }

    _completeDone();
    return completed();
  }

  /// Serializes JSON to the response.
  Future<bool> json(Object? value) =>
      serialize(value, contentType: _applicationJson);

  /// Returns a JSONP response.
  ///
  /// You can override the [contentType] sent; by default it is `application/javascript`.
  Future<void> jsonp(
    Object value, {
    String callbackName = 'callback',
    MediaType? contentType,
  }) {
    if (!isOpen) throw closed();
    // The name is written into a script and is often taken from the query
    // string (`?callback=`), so only a plain, optionally dotted, identifier
    // is allowed.
    if (!_jsIdentifierPath.hasMatch(callbackName)) {
      throw AngelHttpException.badRequest(
        message: 'Invalid JSONP callback name.',
      );
    }
    this.contentType = contentType ?? MediaType('application', 'javascript');
    return Future.sync(() => serializer(value)).then((json) {
      write('$callbackName($json)');
      return close();
    });
  }

  static final RegExp _jsIdentifierPath = RegExp(
    r'^[A-Za-z_$][\w$]*(\.[A-Za-z_$][\w$]*)*$',
  );

  /// Renders a view to the response stream, and closes the response.
  Future<void> render(String view, [Map<String, dynamic>? data]) {
    if (!isOpen) throw closed();
    contentType = MediaType('text', 'html', {'charset': 'utf-8'});
    return Future<String>.sync(
      () => app!.viewGenerator!(
        view,
        Map<String, dynamic>.from(renderParams)
          ..addAll(data ?? <String, dynamic>{}),
      ),
    ).then((content) {
      write(content);
      return close();
    });
  }

  /// Redirects to user to the given URL.
  ///
  /// [url] can be a `String`, or a `List`.
  /// If it is a `List`, a URI will be constructed
  /// based on the provided params.
  ///
  /// See [Router]#navigate for more. :)
  Future<void> redirect(Object? url, {bool absolute = true, int? code}) {
    if (!isOpen) throw closed();
    var location = (url is String || url is Uri)
        ? url.toString()
        : app!.navigate(url as Iterable, absolute: absolute);
    headers
      ..['content-type'] = 'text/html'
      ..['location'] = location;
    statusCode = code ?? 302;

    // The fallback page below is HTML, so the URL must be escaped for each
    // context it appears in, and script-capable schemes must never be emitted.
    var bodyUrl = _isScriptUrl(location) ? '' : location;
    var attrUrl = const HtmlEscape(HtmlEscapeMode.attribute).convert(bodyUrl);
    var jsUrl = c.json.encode(bodyUrl).replaceAll('<', r'\u003c');
    write('''
    <!DOCTYPE html>
    <html>
      <head>
        <title>Redirecting...</title>
        <meta http-equiv="refresh" content="0; url=$attrUrl">
      </head>
      <body>
        <h1>Currently redirecting you...</h1>
        <br />
        Click <a href="$attrUrl">here</a> if you are not automatically redirected...
        <script>
          window.location = $jsUrl;
        </script>
      </body>
    </html>
    ''');
    return close();
  }

  /// Returns `true` if [url] uses a scheme that executes script when navigated to.
  ///
  /// Browsers ignore whitespace and control characters inside a scheme
  /// (e.g. `java\tscript:`), so those are stripped before comparing.
  static bool _isScriptUrl(String url) {
    var normalized = url.replaceAll(RegExp(r'[\x00-\x20]'), '').toLowerCase();
    return normalized.startsWith('javascript:') ||
        normalized.startsWith('vbscript:') ||
        normalized.startsWith('data:');
  }

  /// Redirects to the given named [Route].
  Future<void> redirectTo(String name, [Map? params, int? code]) async {
    if (!isOpen) throw closed();
    Route? findRoute(Router r) {
      for (var route in r.routes) {
        if (route is SymlinkRoute) {
          final m = findRoute(route.router);

          if (m != null) return m;
        } else if (route.name == name) {
          return route;
        }
      }

      return null;
    }

    var matched = findRoute(app!);

    if (matched != null) {
      await redirect(
        matched.makeUri({
          for (var MapEntry(:key, :value) in (params ?? const {}).entries)
            key.toString(): value,
        }),
        code: code,
      );
      return;
    }

    throw ArgumentError.notNull('Route to redirect to ($name)');
  }

  /// Redirects to the given [Controller] action.
  Future<void> redirectToAction(String action, [Map? params, int? code]) {
    if (!isOpen) throw closed();
    // UserController@show
    var split = action.split('@');

    if (split.length < 2) {
      throw Exception(
        "Controller redirects must take the form of 'Controller@action'. You gave: $action",
      );
    }

    var controller = app!.controllers[split[0].replaceAll(_straySlashes, '')];

    if (controller == null) {
      throw Exception("Could not find a controller named '${split[0]}'");
    }

    var matched = controller.routeMappings[split[1]];

    if (matched == null) {
      throw Exception(
        "Controller '${split[0]}' does not contain any action named '${split[1]}'",
      );
    }

    final head = controller
        .findExpose(app!.container.reflector)!
        .path
        .toString()
        .replaceAll(_straySlashes, '');
    var tail = '';
    if (params != null) {
      tail = matched
          .makeUri(
            params.keys.fold<Map<String, dynamic>>({}, (out, k) {
              return out..[k.toString()] = params[k];
            }),
          )
          .replaceAll(_straySlashes, '');
    }
    return redirect('$head/$tail'.replaceAll(_straySlashes, ''), code: code);
  }

  /// Serializes data to the response.
  Future<bool> serialize(Object? value, {MediaType? contentType}) async {
    if (!isOpen) {
      throw closed();
    }
    this.contentType = contentType ?? _applicationJson;
    // The default serializer encodes straight to UTF-8, without building the
    // JSON as a String and then encoding that (about 1.3–1.8x faster).
    // A tear-off is `==`, not always `identical`, to another of it.
    if (serializer == c.json.encode) {
      var bytes = _jsonUtf8.convert(value);
      // As `await serializer(value)` did, so code that runs after an
      // unawaited call, as setting the status, still runs before the body
      // is written.
      await Future<void>.value();
      _addBytes(bytes);
      await close();
      return false;
    }
    var text = await serializer(value);
    if (text.isEmpty) return true;
    write(text);
    await close();
    return false;
  }

  static final MediaType _applicationJson = MediaType('application', 'json');
  static final JsonUtf8Encoder _jsonUtf8 = JsonUtf8Encoder();

  /// Streams a file to this response.
  ///
  /// `HEAD` responses will not actually write data.
  Future streamFile(File file) async {
    if (!isOpen) {
      throw closed();
    }
    // A 404 rather than a file system error, whose message names the path.
    if (!await file.exists()) throw AngelHttpException.notFound();
    contentLength = await file.length();
    contentType = _fileContentType(file);

    if (correspondingRequest!.method != 'HEAD') {
      return addStream(file.openRead().cast<List<int>>()).then((_) => close());
    }
  }

  /// Configure the response to write to an intermediate response buffer, rather than to the stream directly.
  void useBuffer();

  /// Adds a stream directly the underlying response.
  ///
  /// If this instance has access to a [correspondingRequest], then it will attempt to transform
  /// the content using at most one of the response [encoders].
  @override
  Future addStream(Stream<List<int>> stream);

  /// Fails [done] with [error]. Unless something listens to [done], the
  /// error is also reported to the current zone (the request's error zone),
  /// as nothing else would see it.
  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    var handled = _done != null && !_doneCompleted;
    _completeDone(error, stackTrace);
    if (handled) return;
    if (stackTrace != null) {
      Zone.current.handleUncaughtError(error, stackTrace);
    } else {
      app?.logger.warning('[ResponseContext] stackTrace is null');
    }
  }

  /// Writes data to the response.
  @override
  void write(value, {Encoding? encoding}) {
    encoding ??= utf8;
    if (!isOpen && isBuffered) throw closed();
    _addBytes(encoding.encode(value.toString()));
  }

  /// Writes [bytes] as [write] writes its encoded value.
  void _addBytes(List<int> bytes) {
    if (!isOpen && isBuffered) {
      throw closed();
    } else if (!isBuffered) {
      add(bytes);
    } else {
      buffer!.add(bytes);
    }
  }

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  void writeln([Object? obj = '']) {
    write(obj.toString());
    write('\r\n');
  }

  @override
  void writeAll(Iterable objects, [String separator = '']) {
    write(objects.join(separator));
  }
}

abstract class LockableBytesBuilder implements BytesBuilder {
  factory LockableBytesBuilder() {
    return _LockableBytesBuilderImpl();
  }

  void lock();
}

class _LockableBytesBuilderImpl implements LockableBytesBuilder {
  final BytesBuilder _buf = BytesBuilder(copy: false);
  bool _closed = false;

  StateError _deny() =>
      StateError('Cannot modified a closed response\'s buffer.');

  @override
  void lock() {
    _closed = true;
  }

  @override
  void add(List<int> bytes) {
    if (_closed) {
      throw _deny();
    } else {
      _buf.add(bytes);
    }
  }

  @override
  void addByte(int byte) {
    if (_closed) {
      throw _deny();
    } else {
      _buf.addByte(byte);
    }
  }

  @override
  void clear() {
    _buf.clear();
  }

  @override
  bool get isEmpty => _buf.isEmpty;

  @override
  bool get isNotEmpty => _buf.isNotEmpty;

  @override
  int get length => _buf.length;

  @override
  Uint8List takeBytes() {
    return _buf.takeBytes();
  }

  @override
  Uint8List toBytes() {
    return _buf.toBytes();
  }
}

/// Response headers that reject a name or value which cannot be sent, at the
/// point the app sets it, so the error surfaces in the handler rather than
/// once output starts. [ResponseContext.validateHeaders] backs this up for
/// map methods that bypass `[]=`, which it notes the use of.
class _ValidatingHeaders extends CaseInsensitiveMap<String> {
  /// The headers every response starts with, which need no check.
  _ValidatingHeaders.defaults() {
    super['content-type'] = 'text/plain';
    super['server'] = 'Angel3';
  }

  /// Whether a method that bypasses `[]=` added or changed a header since
  /// the last [ResponseContext.validateHeaders].
  bool _unchecked = false;

  /// Whether [cast] gave a view, through which headers may change unseen.
  bool _viewed = false;

  bool get _mayBeInvalid => _unchecked || _viewed;

  void _checked() => _unchecked = false;

  @override
  String putIfAbsent(String key, String Function() ifAbsent) {
    _unchecked = true;
    return super.putIfAbsent(key, ifAbsent);
  }

  @override
  String update(
    String key,
    String Function(String) update, {
    String Function()? ifAbsent,
  }) {
    _unchecked = true;
    return super.update(key, update, ifAbsent: ifAbsent);
  }

  @override
  void updateAll(String Function(String key, String value) update) {
    _unchecked = true;
    super.updateAll(update);
  }

  @override
  void addEntries(Iterable<MapEntry<String, String>> entries) {
    _unchecked = true;
    super.addEntries(entries);
  }

  @override
  Map<K2, V2> cast<K2, V2>() {
    _viewed = true;
    return super.cast<K2, V2>();
  }

  @override
  void operator []=(String key, String value) {
    if (!ResponseContext.isValidHeaderName(key) ||
        !ResponseContext.isValidHeaderValue(value)) {
      throw AngelHttpException(
        message:
            'Invalid response header "$key": names must be tokens and '
            'values visible ASCII.',
      );
    }
    super[key] = value;
  }
}

/// The error with which a response is closed abruptly, of an [error] that
/// `abortErrorOf` cannot mark.
class ResponseAborted implements Exception {
  final Object error;

  const ResponseAborted(this.error);

  @override
  String toString() => 'The response was aborted: $error';
}
