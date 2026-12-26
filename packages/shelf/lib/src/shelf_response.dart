import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:shelf/shelf.dart' as shelf;

import 'shelf_request.dart';

class ShelfResponseContext extends ResponseContext<ShelfResponseContext> {
  final Angel angelApp;

  /// The body, once it is handed to shelf, or a stream is added to it.
  StreamController<List<int>> _ctrl = StreamController();

  /// What was written before that, which [discardUnsent] can drop.
  final List<List<int>> _written = [];
  bool _isStreaming = false;

  bool _isOpen = true;
  bool _isDetached = false;
  final bool _wasClosedByHandler = false;
  bool _handlersAreDone = false;
  bool _failed = false;

  ShelfResponseContext(this.angelApp) {
    app = angelApp;
  }

  ShelfRequestContext? _correspondingRequest;

  bool get wasClosedByHandler => _wasClosedByHandler;

  void closeSilently() => _handlersAreDone = true;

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
  /// What the handler left running may still write to this response, which is
  /// discarded.
  void failDetached() {
    if (_ctrl.isClosed) return;
    _failed = true;
    _isOpen = false;
    _cancelBody();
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
  int get unsentLength =>
      _written.fold(0, (length, data) => length + data.length);

  /// Drops what was written, but for the first [keep] bytes, and any stream
  /// that was added: shelf gets the body once the handlers are done.
  @override
  void discardUnsent({int keep = 0}) {
    RangeError.checkNotNegative(keep, 'keep');
    if (!isOpen || _ctrl.isClosed) return;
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

  shelf.Response get shelfResponse {
    if (_failed) {
      return shelf.Response.internalServerError(
        body: '500 Internal Server Error',
        headers: {
          'content-type': 'text/plain; charset=utf-8',
          'cache-control': 'no-store',
        },
      );
    }
    _startStreaming();
    return shelf.Response(statusCode, body: _ctrl.stream, headers: headers);
  }

  @override
  Future<void> close() {
    if (!_handlersAreDone) {
      _isOpen = false;
    }
    if (!_ctrl.isClosed) _startStreaming();
    _ctrl.close();
    return super.close();
  }

  Iterable<String>? __allowedEncodings;

  Iterable<String>? get _allowedEncodings {
    return __allowedEncodings ??= correspondingRequest!.headers
        .value('accept-encoding')
        ?.split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .map((str) {
          // Ignore quality specifications in accept-encoding
          // ex. gzip;q=0.8
          if (!str.contains(';')) return str;
          return str.split(';')[0];
        });
  }

  @override
  Future addStream(Stream<List<int>> stream) {
    if (!isOpen && isBuffered) throw ResponseContext.closed();
    var output = stream;

    if (encoders.isNotEmpty && correspondingRequest != null) {
      if (_allowedEncodings != null) {
        for (var encodingName in _allowedEncodings!) {
          Converter<List<int>, List<int>>? encoder;
          var key = encodingName;

          if (encoders.containsKey(encodingName)) {
            encoder = encoders[encodingName];
          } else if (encodingName == '*') {
            encoder = encoders[key = encoders.keys.first];
          }

          if (encoder != null) {
            output = encoders[key]!.bind(output);
            break;
          }
        }
      }
    }

    _startStreaming();
    return _ctrl.addStream(output);
  }

  @override
  void add(List<int> data) {
    if (!isOpen && isBuffered) {
      throw ResponseContext.closed();
    } else if (_isOpen) {
      if (encoders.isNotEmpty && correspondingRequest != null) {
        if (_allowedEncodings != null) {
          for (var encodingName in _allowedEncodings!) {
            Converter<List<int>, List<int>>? encoder;
            var key = encodingName;

            if (encoders.containsKey(encodingName)) {
              encoder = encoders[encodingName];
            } else if (encodingName == '*') {
              encoder = encoders[key = encoders.keys.first];
            }

            if (encoder != null) {
              data = encoders[key]!.convert(data);
              break;
            }
          }
        }
      }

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
