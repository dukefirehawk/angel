import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:stream_channel/stream_channel.dart';

import 'shelf_request.dart';

class ShelfResponseContext extends ResponseContext<ShelfResponseContext> {
  final Angel angelApp;

  /// The body, once it is handed to shelf, or a stream is added to it.
  StreamController<List<int>> _ctrl = StreamController();

  /// What was written before that, which [discardUnsent] can drop.
  final List<List<int>> _written = [];
  bool _isStreaming = false;

  /// What shelf reads: the [_ctrl], compressed by the [_encoder], if any, until
  /// [abort] fails it.
  late final StreamController<List<int>> _body = _bodyOf(
    _complete != null
        ? Stream.value(_complete!)
        : _encoder?.bind(_ctrl.stream) ?? _ctrl.stream,
  );

  /// The whole body, if it was closed before any of it was streamed.
  List<int>? _complete;
  Converter<List<int>, List<int>>? _encoder;
  StreamSubscription<List<int>>? _source;

  final Completer<shelf.Response> _handedOver = Completer();

  /// The response of a handler that streams its body, which shelf has to read
  /// before the handler is done, as that waits for it. It never completes for
  /// one that does not.
  Future<shelf.Response> get handedOver => _handedOver.future;

  /// Whether shelf has the response: its status, headers and cookies cannot
  /// change after that.
  bool _isHandedOver = false;

  /// The [Angel.responseFinalizers], while they run.
  Future<void>? _finalizing;

  /// What they failed with, until it is answered: see [clearFailure].
  (Object, StackTrace)? _failure;

  /// How often [discardUnsent] was called, for a stream that waits for the
  /// finalizers.
  int _discards = 0;

  /// How often it was to reopen this, for a [close] that waits for them.
  int _reopens = 0;

  bool _isOpen = true;
  bool _isDetached = false;
  final bool _wasClosedByHandler = false;
  bool _handlersAreDone = false;
  bool _isAnswered = false;
  bool _failed = false;
  bool _isHijacked = false;

  ShelfResponseContext(this.angelApp) {
    app = angelApp;
  }

  ShelfRequestContext? _correspondingRequest;

  bool get wasClosedByHandler => _wasClosedByHandler;

  /// Leaves this open, once every handler has continued, for shelf to answer,
  /// unless one of them has answered, and only waits for the finalizers.
  void closeSilently() {
    if (!_isAnswered) _handlersAreDone = true;
  }

  /// Whether [hijack] has given the connection to a handler, so that shelf gets
  /// no response.
  bool get isHijacked => _isHijacked;

  /// Has the shelf adapter give the connection of the request to [callback], as
  /// `shelf.Request.hijack` does. Returns `false`, and does nothing, if the
  /// adapter cannot.
  bool hijack(void Function(StreamChannel<List<int>> channel) callback) {
    var request = _correspondingRequest?.rawRequest;
    if (request == null || !request.canHijack) return false;
    _isHijacked = _isDetached = true;
    try {
      request.hijack(callback);
    } on shelf.HijackException {
      // Which `AngelShelf` throws, once the handlers are done.
      return true;
    }
  }

  @override
  ShelfRequestContext? get correspondingRequest => _correspondingRequest;

  set correspondingRequest(ShelfRequestContext? value) {
    if (_correspondingRequest == null) {
      _correspondingRequest = value;
    } else {
      throw StateError('The corresponding request has already been assigned.');
    }
  }

  /// Answers with a `500`, for a handler that detached this response, then
  /// failed, instead of what it set and wrote of it: none of that is sent
  /// yet, as shelf gets its response once the handlers are done. One that it
  /// closed is complete, and is kept.
  ///
  /// If shelf has it already, as of a handler that streamed its body, that fails
  /// with [error], so that the client sees that it is not complete.
  ///
  /// What the handler left running may still write to this response, which is
  /// discarded.
  void failDetached([Object error = 'The handler failed']) {
    if (_ctrl.isClosed) return;
    _failed = true;
    _isOpen = false;
    if (_isHandedOver) {
      _failBody(error);
    } else {
      _cancelBody();
    }
  }

  /// Cancels a stream being added, which would otherwise wait for a listener.
  void _cancelBody() =>
      _ctrl.stream.listen((_) {}, onError: (_) {}).cancel().ignore();

  /// Moves what was written to the body: what comes after goes there directly.
  void _startStreaming() {
    if (_isStreaming) return;
    _isStreaming = true;
    _written.forEach(_ctrl.add);
  }

  @override
  int get unsentLength => _isHandedOver
      ? 0
      : _written.fold(0, (length, data) => length + data.length);

  /// Drops what was written, but for the first [keep] bytes, and any stream
  /// that was added: shelf gets the body once the handlers are done.
  @override
  void discardUnsent({int keep = 0, bool reopen = false}) {
    RangeError.checkNotNegative(keep, 'keep');
    if (!isOpen || _isHandedOver || _ctrl.isClosed) return;
    _discards++;
    if (reopen) {
      _reopens++;
      _isAnswered = false;
    }
    if (_isStreaming) {
      _cancelBody();
      _ctrl = StreamController();
      _isStreaming = false;
    }
    if (unsentLength <= keep) return;
    var bytes = [for (var data in _written) ...data];
    _written
      ..clear()
      ..add(bytes.sublist(0, keep));
  }

  static shelf.Response _internalServerError() =>
      shelf.Response.internalServerError(
        body: '500 Internal Server Error',
        headers: {
          'content-type': 'text/plain; charset=utf-8',
          'cache-control': 'no-store',
        },
      );

  /// The response for shelf, with the `shelf_context` of [properties], if any, as
  /// its context.
  ///
  /// It is a `500` if shelf refuses it, as of an invalid status code.
  shelf.Response get shelfResponse {
    if (_failed) return _internalServerError();
    _startStreaming();
    if (!_isHandedOver) {
      _isHandedOver = true;
      if (selectedEncoder case (:var name, :var encoder)?) {
        // The length, if any, is of the body before it.
        headers.remove('content-length');
        headers['content-encoding'] = name;
        _encoder = encoder;
      }
      _setLength();
    }
    var cookieHeader = headers.keys
        .where((key) => key.toLowerCase() == 'set-cookie')
        .firstOrNull;
    // Each of its own header, and once, if the app set the header itself.
    var sessionCookie = _correspondingRequest?.sessionCookie;
    var setCookies = {
      ?headers[cookieHeader],
      for (var cookie in cookies) cookie.toString(),
      if (sessionCookie != null &&
          !cookies.any((cookie) => cookie.name == sessionCookie.name))
        sessionCookie.toString(),
    };
    try {
      return shelf.Response(
        statusCode,
        body: _body.stream,
        headers: {
          for (var MapEntry(:key, :value) in headers.entries)
            if (key != cookieHeader) key: value,
          if (setCookies.isNotEmpty) 'set-cookie': [...setCookies],
        },
        context: switch (properties['shelf_context']) {
          Map<String, Object> context => context,
          _ => null,
        },
      );
    } on ArgumentError catch (e, st) {
      angelApp.logger.severe('Shelf refused the response', e, st);
      _failed = true;
      _failBody(e, st);
      return _internalServerError();
    }
  }

  /// Sends the length of a body that is complete, which spares it the chunked
  /// encoding, that HTTP/1.0 clients cannot read.
  void _setLength() {
    if (_complete case var body?) {
      if (_encoder case var encoder?) _complete = body = encoder.convert(body);
      // Those have no body, or none of the length of this one.
      if (statusCode < 200 || statusCode == 204 || statusCode == 304) return;
      if (_correspondingRequest?.method == 'HEAD') return;
      if (headers.keys.any((key) => key.toLowerCase() == 'content-length')) {
        return;
      }
      headers['content-length'] = '${body.length}';
    }
  }

  /// A controller of the events of [source], which others can be added to.
  StreamController<List<int>> _bodyOf(Stream<List<int>> source) {
    var body = StreamController<List<int>>(sync: true);
    body
      ..onListen = () {
        // Failed before shelf read it.
        if (body.isClosed) return;
        _source = source.listen(
          body.add,
          onError: body.addError,
          onDone: body.close,
        );
      }
      ..onPause = (() => _source?.pause())
      ..onResume = (() => _source?.resume())
      ..onCancel = (() => _source?.cancel());
    return body;
  }

  /// Hands the response to shelf, unless its handler has failed, or dropped
  /// what it wrote, or shelf has it already.
  void _handOver(StreamController<List<int>> of) {
    if (_isHandedOver || _failed || !identical(of, _ctrl)) return;
    _handedOver.complete(shelfResponse);
  }

  @override
  bool get headersSent => _isHandedOver;

  /// Fails the body that shelf reads, so that the client sees that it is not
  /// complete.
  @override
  Future<void> abort(Object error, [StackTrace? stackTrace]) {
    if (!_isOpen || _isDetached) return Future.value();
    _isOpen = false;
    _failBody(error, stackTrace);
    return super.close();
  }

  void _failBody(Object error, [StackTrace? stackTrace]) {
    if (!_body.isClosed) {
      _body
        ..addError(error, stackTrace)
        ..close();
    }
    // Ends the stream being added, if any.
    if (_source case var source?) {
      source.cancel().ignore();
    } else {
      _cancelBody();
    }
  }

  /// Whether the finalizers have to run, or to end, before shelf gets this: not
  /// if it is not Angel that answers, or a handler detached it.
  bool get _awaitsFinalizers =>
      isOpen &&
      !_isHandedOver &&
      !_handlersAreDone &&
      (_finalizing != null || _failure != null || hasPendingFinalizers);

  /// Runs the finalizers, once. If they fail, so does this, until the failure is
  /// answered, and what was written is dropped, as over HTTP.
  Future<void> _finalize() {
    if (_failure case (var error, var stackTrace)?) {
      return Future.error(error, stackTrace);
    }
    return _finalizing ??= runFinalizers().then(
      (_) => _finalizing = null,
      onError: (Object error, StackTrace stackTrace) {
        _finalizing = null;
        _failure = (error, stackTrace);
        discardUnsent();
        Error.throwWithStackTrace(error, stackTrace);
      },
    );
  }

  /// Lets this be closed after a failure of the finalizers, with the error page
  /// that answers it.
  void clearFailure() => _failure = null;

  @override
  Future<void> close() {
    if (_awaitsFinalizers) {
      _isAnswered = true;
      // A handler may not wait for this: the driver, which closes it too, gets
      // a failure anyway.
      var reopens = _reopens;
      return _finalize().then((_) {
        if (reopens == _reopens) return _close();
      })..ignore();
    }
    return _close();
  }

  Future<void> _close() {
    if (!_handlersAreDone) {
      _isOpen = false;
    }
    if (!_isStreaming && !_ctrl.isClosed) {
      _isStreaming = true;
      _complete = [for (var data in _written) ...data];
    }
    _ctrl.close();
    return super.close();
  }

  /// Adds [stream] to the body. The response is handed to shelf, which reads
  /// it, so its status, headers and cookies can no longer be changed once the
  /// returned future is awaited. That fails if [stream] does, which also fails
  /// the connection of the client.
  @override
  Future addStream(Stream<List<int>> stream) {
    if (!isOpen && isBuffered) throw ResponseContext.closed();
    if (_awaitsFinalizers) {
      _isAnswered = true;
      var discards = _discards;
      void cancel() => stream.listen(null, onError: (_) {}).cancel().ignore();
      // As in [close].
      return _finalize().then(
        (_) {
          // Its handler has failed, or dropped it.
          if (_isOpen && !_failed && discards == _discards) {
            return _addStream(stream);
          }
          cancel();
        },
        onError: (Object error, StackTrace stackTrace) {
          cancel();
          Error.throwWithStackTrace(error, stackTrace);
        },
      )..ignore();
    }
    return _addStream(stream);
  }

  Future<void> _addStream(Stream<List<int>> stream) {
    // An invalid header fails the handler, while an error can be answered.
    if (!_isHandedOver) validateHeaders();
    _startStreaming();
    (Object, StackTrace)? failure;
    var failing = stream.handleError((Object error, StackTrace stackTrace) {
      failure = (error, stackTrace);
      // For shelf, too.
      Error.throwWithStackTrace(error, stackTrace);
    });
    var added = _ctrl.addStream(failing, cancelOnError: true).then((_) {
      if (failure case (var error, var stackTrace)?) {
        Error.throwWithStackTrace(error, stackTrace);
      }
    });
    // Of a handler that does not wait for it, the client sees the failure.
    added.ignore();
    // Not at once: a handler that does not wait for it may fail yet.
    if (!_isHandedOver) {
      var ctrl = _ctrl;
      Timer.run(() => _handOver(ctrl));
    }
    return added;
  }

  @override
  void add(List<int> data) {
    if (!isOpen && isBuffered) {
      throw ResponseContext.closed();
    } else if (_isOpen) {
      if (_isStreaming) {
        _ctrl.add(data);
      } else {
        _written.add(data);
      }
    }
  }

  @override
  BytesBuilder? get buffer => null;

  @override
  FutureOr<ShelfResponseContext> detach() {
    _isDetached = true;
    return this;
  }

  @override
  bool get isBuffered => false;

  @override
  bool get isOpen => _isOpen && !_isDetached;

  @override
  bool get isDetached => _isDetached;

  @override
  void useBuffer() {}

  @override
  ShelfResponseContext get rawResponse => this;
}
