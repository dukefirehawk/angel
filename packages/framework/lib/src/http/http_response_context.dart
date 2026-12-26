import 'dart:async';
import 'dart:io' hide BytesBuilder;
import 'dart:typed_data' show BytesBuilder;

import 'package:http_parser/http_parser.dart';

import '../core/abort.dart';
import '../core/core.dart';
import '../core/queued_writes.dart';
import 'http_request_context.dart';

/// An implementation of [ResponseContext] that abstracts over an [HttpResponse].
class HttpResponseContext extends ResponseContext<HttpResponse> {
  /// The underlying [HttpResponse] under this instance.
  @override
  final HttpResponse rawResponse;

  LockableBytesBuilder? _buffer;

  final HttpRequestContext? _correspondingRequest;
  bool _isDetached = false, _isClosed = false, _streamInitialized = false;

  HttpResponseContext(
    this.rawResponse,
    Angel? app, [
    this._correspondingRequest,
  ]) {
    this.app = app;
  }

  @override
  HttpResponse detach() {
    _isDetached = true;
    return rawResponse;
  }

  @override
  bool get isDetached => _isDetached;

  @override
  bool get headersSent => _streamInitialized;

  /// Closes the connection abruptly, which `dart:io` does for an error added
  /// to the [HttpResponse].
  @override
  Future<void> abort(Object error, [StackTrace? stackTrace]) async {
    if (_isDetached || _isClosed) return;
    _isClosed = true;
    rawResponse.addError(abortErrorOf(error), stackTrace);
    await rawResponse.done.then((_) {}, onError: (_) {});
    await super.close();
  }

  @override
  RequestContext? get correspondingRequest {
    return _correspondingRequest;
  }

  @override
  bool get isOpen {
    return !_isClosed && !_isDetached;
  }

  @override
  bool get isBuffered => _buffer != null;

  @override
  BytesBuilder? get buffer => _buffer;

  /// Fails the response: `dart:io` closes the connection abruptly for an
  /// error added to the [HttpResponse], so the response is closed, and the
  /// error is reported as [ResponseContext.addError] does.
  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    if (!_isDetached && !_isClosed) {
      _isClosed = true;
      rawResponse.addError(abortErrorOf(error), stackTrace);
      // Its failure is this error, reported below, not another.
      rawResponse.done.then((_) {}, onError: (_) {});
    }
    super.addError(error, stackTrace);
  }

  @override
  void useBuffer() {
    _buffer = LockableBytesBuilder();
  }

  @override
  set contentType(MediaType value) {
    super.contentType = value;
    if (!_streamInitialized) {
      rawResponse.headers.contentType = ContentType(
        value.type,
        value.subtype,
        parameters: value.parameters,
      );
    }
  }

  /// Compresses unbuffered output as one stream, created when output starts.
  ///
  /// A single chunked conversion is used for the whole response: encoding
  /// each write separately would emit several concatenated gzip members,
  /// which many clients do not decode past the first.
  Sink<List<int>>? _encoderSink;

  bool _openStream() {
    if (!_streamInitialized) {
      // If this is the first stream added to this response,
      // then add headers, status code, etc.
      validateHeaders();
      var encoding = selectedEncoder;
      if (encoding != null) {
        // A Content-Length set beforehand (e.g. by streamFile) describes the
        // uncompressed size; sending it with a compressed body makes dart:io
        // fail the response. Send the body chunked instead.
        headers.remove('content-length');
        headers['content-encoding'] = encoding.name;
      }

      rawResponse
        ..statusCode = statusCode
        ..cookies.addAll(cookies);
      headers.forEach(rawResponse.headers.set);

      rawResponse.headers.date = DateTime.now();

      if (encoding != null) {
        rawResponse.contentLength = -1;
        _encoderSink = encoding.encoder.startChunkedConversion(
          _HttpResponseSink(rawResponse),
        );
      } else if (headers.containsKey('content-length')) {
        rawResponse.contentLength =
            int.tryParse(headers['content-length']!) ??
            rawResponse.contentLength;
      }

      rawResponse.headers.contentType = ContentType(
        contentType.type,
        contentType.subtype,
        charset: contentType.parameters['charset'],
        parameters: contentType.parameters,
      );

      return _streamInitialized = true;
    }

    return false;
  }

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

  /// Sends status and headers, first running response finalizers (if any)
  /// so they can still change them. Writes made meanwhile are queued.
  ///
  /// If a finalizer fails, nothing is sent, so the error handler can still
  /// produce a response.
  Future<void> _commit() {
    if (_streamInitialized) return Future.value();
    _isWanted = true;
    var running = _finalizing;
    if (running != null) return running;
    if (!hasPendingFinalizers) {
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

  /// Like [_commit], but rethrows a finalizer failure that happened during
  /// an earlier [add] (which cannot report errors itself), once.
  Future<void> _commitOrThrow() async {
    var error = _finalizerError;
    if (error != null) {
      _finalizerError = null;
      Error.throwWithStackTrace(error, _finalizerStackTrace!);
    }
    try {
      await _commit();
    } catch (_) {
      // Reported here, so do not report it again later.
      _finalizerError = null;
      rethrow;
    }
  }

  void _write(List<int> data) {
    var sink = _encoderSink;
    if (sink != null) {
      sink.add(data);
    } else {
      rawResponse.add(data);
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
    if (_isClosed && isBuffered) throw ResponseContext.closed();
    if (isBuffered) {
      // A buffered response is sent as a whole by the driver; writing the
      // stream to the socket here would leave the buffer empty.
      await stream.forEach(buffer!.add);
      return;
    }
    var discards = _discards;
    await _commitOrThrow();
    if (discards != _discards) return stream.drop();

    var sink = _encoderSink;
    if (sink == null) return rawResponse.addStream(stream);

    // Feed the shared encoder, flushing after each chunk so a slow client
    // applies backpressure instead of the whole stream being buffered.
    await for (var chunk in stream) {
      sink.add(chunk);
      await rawResponse.flush();
    }
  }

  @override
  void add(List<int> data) {
    if (_isClosed && isBuffered) {
      throw ResponseContext.closed();
    } else if (!isBuffered) {
      if (!_isClosed) {
        if (_streamInitialized) {
          _write(data);
        } else if (_finalizing != null || hasPendingFinalizers) {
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
      }
    } else {
      buffer!.add(data);
    }
  }

  @override
  Future close() {
    // Not async, which would cost a Future and a microtask per response; an
    // error still fails the Future returned, as it did.
    try {
      if (_isDetached) return Future.value();
      if (!_isClosed && isBuffered) {
        _buffer!.lock();
        _isClosed = true;
      }
      if (_isClosed) return super.close();
      // Finalizer failures propagate, leaving the response open for the
      // error handler.
      if (_finalizing != null ||
          hasPendingFinalizers ||
          _finalizerError != null) {
        var reopens = _reopens;
        return _commitOrThrow().then((_) {
          if (reopens == _reopens) return _closeStream();
        });
      }
      return _closeStream();
    } catch (e, st) {
      return Future.error(e, st);
    }
  }

  /// Sends what is left of an unbuffered response, and closes it.
  Future<void> _closeStream() {
    // Outside the try below: an invalid header must fail the response
    // (leaving it open for the error handler), not be swallowed with the raw
    // response never closed, which leaves the client waiting.
    if (!_streamInitialized) validateHeaders();
    try {
      _openStream();
      _flushQueued();
      // Flushes the compression trailer, if any.
      _encoderSink?.close();
      // Observe the result: an unhandled failure here (e.g. the connection
      // dropped) would otherwise terminate the server.
      rawResponse.close().catchError((Object e, StackTrace st) {
        app?.logger.warning('Failed to send response', e, st);
      });
    } catch (_) {
      // This only seems to occur on `MockHttpRequest`, but this try/catch
      // prevents a crash.
    }
    _isClosed = true;
    return super.close();
  }
}

/// Writes encoder output straight to an [HttpResponse].
class _HttpResponseSink implements Sink<List<int>> {
  final HttpResponse response;

  _HttpResponseSink(this.response);

  @override
  void add(List<int> data) => response.add(data);

  @override
  void close() {}
}
