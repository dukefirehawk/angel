import 'dart:async';
import 'dart:io' hide BytesBuilder;
import 'dart:typed_data';

import 'package:angel3_framework/angel3_framework.dart' hide Header;
import 'package:http2/transport.dart';
import 'package:meta/meta.dart';

import '../core/queued_writes.dart';
import 'default_headers.dart';
import 'http2_request_context.dart';

class Http2ResponseContext extends ResponseContext<ServerTransportStream> {
  /// The stream of the response, and of its request: the one it was made
  /// with, but that it notes
  /// when it is ended, by `outgoingMessages.close()` or a message of
  /// `endStream`, whichever way it is reached, so that a driver lets a
  /// detached response that its handler ended, then failed, finish sending.
  final ServerTransportStream stream;

  /// The stream the response was made with, under [stream].
  final ServerTransportStream _raw;

  @override
  ServerTransportStream get rawResponse => stream;

  LockableBytesBuilder? _buffer;

  final Http2RequestContext? _req;

  bool _isDetached = false,
      _isClosed = false,
      _streamInitialized = false,
      _isPush = false;

  Uri? _targetUri;

  /// The method of a pushed request; see [push].
  String? _pushMethod;

  /// The default headers of the driver, which a response sends with its own
  /// headers; set by the driver.
  @internal
  final DefaultResponseHeaders? defaultHeaders;

  Http2ResponseContext(
    Angel? app,
    ServerTransportStream stream,
    this._req, {
    @internal this.defaultHeaders,
  }) : _raw = stream is _EndNotingStream ? stream._stream : stream,
       stream = endNoting(stream) {
    this.app = app;
    _targetUri = _req?.uri;
  }

  final List<Http2ResponseContext> _pushes = [];

  /// Returns `true` if an attempt to [push] a resource will succeed.
  ///
  /// See [ServerTransportStream].`push`.
  bool get canPush => stream.canPush;

  /// Returns a [List] of all resources that have [push]ed to the client.
  List<Http2ResponseContext> get pushes => List.unmodifiable(_pushes);

  /// [stream], to which the handler writes the response itself. Ending it,
  /// through this, [stream] or [rawResponse], which are the same, lets a
  /// driver finish sending it if the handler then fails.
  @override
  ServerTransportStream detach() {
    _isDetached = true;
    return stream;
  }

  /// The streams that were ended through their [endNoting].
  static final Expando<bool> _ended = Expando('ended');

  static final Expando<_EndNotingStream> _endNoting = Expando('endNoting');

  /// [stream], but that it notes when it is ended (see [endedByHandler]): the
  /// same one each time, which a request and its response share.
  @internal
  static ServerTransportStream endNoting(ServerTransportStream stream) =>
      stream is _EndNotingStream
      ? stream
      : _endNoting[stream] ??= _EndNotingStream(stream);

  /// Whether [stream], as the driver made it, was ended through the [stream]
  /// of its response or of its request, as by the handler of a detached
  /// response.
  @internal
  static bool endedByHandler(ServerTransportStream stream) =>
      _ended[stream] ?? false;

  @override
  bool get isDetached => _isDetached;

  @override
  RequestContext? get correspondingRequest => _req;

  Uri? get targetUri => _targetUri;

  @override
  bool get isOpen {
    return !_isClosed && !_isDetached;
  }

  @override
  bool get isBuffered => _buffer != null;

  @override
  BytesBuilder? get buffer => _buffer;

  // @override
  // void addError(Object error, [StackTrace? stackTrace]) {
  //   super.addError(error, stackTrace);
  // }

  @override
  void useBuffer() {
    _buffer = LockableBytesBuilder();
  }

  /// Write headers, status, etc. to the underlying [stream].
  bool _openStream() {
    if (_streamInitialized) return false;
    validateHeaders();

    var headers = <Header>[Header.ascii(':status', statusCode.toString())];

    var encoding = selectedEncoder;
    if (encoding != null) {
      // A Content-Length set beforehand (e.g. by streamFile) describes the
      // uncompressed size, so it must not accompany a compressed body.
      this.headers.remove('content-length');
      this.headers['content-encoding'] = encoding.name;
      // A HEAD response has no body, so it gets no compressed framing.
      if (!_omitBody) {
        _encoderSink = encoding.encoder.startChunkedConversion(
          _StreamDataSink(stream),
        );
      }
    }

    // Add all normal headers
    for (var key in this.headers.keys) {
      headers.add(Header.ascii(key.toLowerCase(), this.headers[key]!));
    }

    // The defaults of the driver that the response has none of, kept out of
    // its own headers and cookies. They go before its cookies, so that one
    // of those, such as its session cookie, comes last and wins.
    headers.addAll(
      defaultHeaders?.headersFor({
            for (var key in this.headers.keys) key.toLowerCase(),
          }) ??
          const [],
    );

    // A pushed response belongs to the request that pushed it.
    if (!_isPush) {
      addSessionCookie();
      _req?.markHeadersSent();
    }

    // Send all cookies
    for (var cookie in cookies) {
      headers.add(Header.ascii('set-cookie', cookie.toString()));
    }

    stream.sendHeaders(headers);
    _sentHeaders[_raw] = true;
    return _streamInitialized = true;
  }

  /// The streams whose headers a context sent itself, not the driver.
  static final Expando<bool> _sentHeaders = Expando('sent headers');

  /// Whether an [Http2ResponseContext] sent the headers of [stream] itself.
  @internal
  static bool sentHeaders(ServerTransportStream stream) =>
      _sentHeaders[stream] ?? false;

  /// Adds the session ID cookie, if the request has a session and it has not
  /// been added yet. HTTP/2 here always runs over TLS, so the cookie is
  /// Secure; HttpOnly keeps it from page scripts.
  @internal
  void addSessionCookie() {
    var req = _req;
    if (req == null || !req.hasSession) return;
    if (cookies.any((c) => c.name == 'DARTSESSID')) return;
    cookies.add(
      Cookie('DARTSESSID', req.session!.id)
        ..secure = true
        ..httpOnly = true,
    );
  }

  /// Compresses unbuffered output as one stream (see `HttpResponseContext`).
  Sink<List<int>>? _encoderSink;

  /// Writes made while response finalizers run, sent once headers go out.
  final List<List<int>> _queued = [];
  Future<void>? _finalizing;

  /// Whether the headers go out once the finalizers are done: not if what
  /// waited for that was dropped by [discardUnsent], to give another answer.
  bool _isWanted = false;

  /// How often [discardUnsent] was called, and how often to reopen this: what
  /// waits for the finalizers stops if it was meanwhile.
  int _discards = 0, _reopens = 0;
  Object? _finalizerError;
  StackTrace? _finalizerStackTrace;

  /// Pushed resources are not finalized; only the main response is.
  bool get _needsFinalizers => !_isPush && hasPendingFinalizers;

  /// Sends status and headers after running response finalizers (if any);
  /// see `HttpResponseContext`. On a finalizer failure nothing is sent.
  Future<void> _commit() {
    if (_streamInitialized) return Future.value();
    _isWanted = true;
    var running = _finalizing;
    if (running != null) return running;
    if (!_needsFinalizers) {
      _openStream();
      _flushQueued();
      return Future.value();
    }

    return _finalizing = runFinalizers().then(
      (_) {
        _finalizing = null;
        if (!_isWanted) return;
        _openStream();
        _flushQueued();
      },
      onError: (Object e, StackTrace st) {
        _finalizing = null;
        _queued.clear();
        Error.throwWithStackTrace(e, st);
      },
    );
  }

  /// Like [_commit], but rethrows a finalizer failure from an earlier [add].
  Future<void> _commitOrThrow() async {
    var error = _finalizerError;
    if (error != null) {
      _finalizerError = null;
      Error.throwWithStackTrace(error, _finalizerStackTrace!);
    }
    try {
      await _commit();
    } catch (_) {
      _finalizerError = null;
      rethrow;
    }
  }

  /// A `HEAD` response carries the headers of the `GET` response but no body
  /// (RFC 9110); unlike dart:io, package:http2 does not drop it for us.
  bool get _omitBody => (_isPush ? _pushMethod : _req?.method) == 'HEAD';

  void _write(List<int> data) {
    if (_omitBody) return;
    var sink = _encoderSink;
    if (sink != null) {
      sink.add(data);
    } else {
      stream.sendData(data);
    }
  }

  @override
  int get unsentLength => _queued.byteLength + super.unsentLength;

  @override
  void discardUnsent({int keep = 0, bool reopen = false}) {
    if (!isOpen) return;
    super.discardUnsent(keep: _queued.discardAfter(keep));
    _discards++;
    if (reopen) {
      _reopens++;
      _isWanted = false;
    }
  }

  void _flushQueued() {
    for (var data in _queued) {
      _write(data);
    }
    _queued.clear();
  }

  @override
  Future addStream(Stream<List<int>> stream) async {
    if (!isOpen && isBuffered) throw ResponseContext.closed();
    // A buffered response is sent as a whole by the driver, so do not send
    // headers now; add() appends to the buffer.
    if (!isBuffered) {
      var discards = _discards;
      await _commitOrThrow();
      if (discards != _discards) return stream.drop();
    }
    await stream.forEach(add);
  }

  @override
  void add(List<int> data) {
    if (!isOpen && isBuffered) {
      throw ResponseContext.closed();
    } else if (!isBuffered) {
      if (_isClosed) return;

      if (_streamInitialized || _isPush) {
        _openStream();
        _write(data);
      } else if (_finalizing != null || _needsFinalizers) {
        // Headers wait for the finalizers; send this data after them.
        _queued.add(data);
        _commit().catchError((Object e, StackTrace st) {
          _finalizerError ??= e;
          _finalizerStackTrace ??= st;
        });
      } else {
        _openStream();
        // Kept by a discardUnsent since.
        _flushQueued();
        _write(data);
      }
    } else {
      buffer!.add(data);
    }
  }

  @override
  Future close() async {
    if (!_isDetached && !_isClosed && !isBuffered) {
      // Finalizer failures propagate, leaving the response open for the
      // error handler.
      var reopens = _reopens;
      await _commitOrThrow();
      if (reopens != _reopens) return;
      _openStream();
      _flushQueued();
      // Flushes the compression trailer, if any.
      _encoderSink?.close();
      await stream.outgoingMessages.close();
    }

    _isClosed = true;
    await super.close();
  }

  @override
  bool get headersSent => _streamInitialized;

  /// Resets the stream, so the client sees it fail.
  @override
  Future<void> abort(Object error, [StackTrace? stackTrace]) async {
    if (_isDetached || _isClosed) return;
    _isClosed = true;
    stream.terminate();
    await super.close();
  }

  /// Pushes a resource to the client.
  Http2ResponseContext push(
    String path, {
    Map<String, String> headers = const {},
    String method = 'GET',
  }) {
    var targetUri = _req!.uri!.replace(path: path);

    var h = <Header>[
      Header.ascii(':authority', targetUri.authority),
      Header.ascii(':method', method),
      Header.ascii(':path', targetUri.path),
      Header.ascii(':scheme', targetUri.scheme),
    ];

    for (var key in headers.keys) {
      var value = headers[key]!;
      if (!ResponseContext.isValidHeaderName(key) ||
          !ResponseContext.isValidHeaderValue(value)) {
        throw ArgumentError.value(key, 'headers', 'Invalid push header');
      }
      h.add(Header.ascii(key.toLowerCase(), value));
    }

    var s = stream.push(h);
    var r = Http2ResponseContext(app, s, _req, defaultHeaders: defaultHeaders)
      .._isPush = true
      .._pushMethod = method
      .._targetUri = targetUri;
    _pushes.add(r);
    return r;
  }
}

/// Writes encoder output to an HTTP/2 stream as DATA frames.
class _StreamDataSink implements Sink<List<int>> {
  final ServerTransportStream stream;

  _StreamDataSink(this.stream);

  @override
  void add(List<int> data) => stream.sendData(data);

  @override
  void close() {}
}

/// The [Http2ResponseContext.stream] of [_stream]: [_stream] itself, but
/// that it notes when it is ended.
class _EndNotingStream extends ServerTransportStream {
  final ServerTransportStream _stream;

  @override
  late final StreamSink<StreamMessage> outgoingMessages = _EndingSink(
    _stream.outgoingMessages,
    () => Http2ResponseContext._ended[_stream] = true,
  );

  _EndNotingStream(this._stream);

  @override
  int get id => _stream.id;

  @override
  Stream<StreamMessage> get incomingMessages => _stream.incomingMessages;

  @override
  set onTerminated(void Function(int?) value) => _stream.onTerminated = value;

  @override
  void terminate() => _stream.terminate();

  @override
  bool get canPush => _stream.canPush;

  @override
  ServerTransportStream push(List<Header> requestHeaders) =>
      _stream.push(requestHeaders);
}

/// [_sink], which calls [_onEnd] once a message of `endStream` is added to
/// it, or it is closed, unless [_sink] refuses that, as while a stream is
/// added. Of a stream added, a message is noted as [_sink] takes it.
class _EndingSink implements StreamSink<StreamMessage> {
  final StreamSink<StreamMessage> _sink;
  final void Function() _onEnd;

  _EndingSink(this._sink, this._onEnd);

  StreamMessage _noted(StreamMessage message) {
    if (message.endStream) _onEnd();
    return message;
  }

  @override
  void add(StreamMessage event) {
    _sink.add(event);
    _noted(event);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _sink.addError(error, stackTrace);

  @override
  Future addStream(Stream<StreamMessage> stream) =>
      _sink.addStream(stream.map(_noted));

  @override
  Future close() {
    var closed = _sink.close();
    _onEnd();
    return closed;
  }

  @override
  Future get done => _sink.done;
}
