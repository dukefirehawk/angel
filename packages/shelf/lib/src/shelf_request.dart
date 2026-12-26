import 'dart:async';
import 'dart:io';

import 'package:angel3_container/angel3_container.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_mock_request/angel3_mock_request.dart';
import 'package:meta/meta.dart';
import 'package:shelf/shelf.dart' as shelf;

import 'parsed_body.dart';
import 'shelf_session.dart';

class ShelfRequestContext extends RequestContext {
  final Angel angelApp;

  @override
  final Container container;
  @override
  final shelf.Request rawRequest;
  @override
  final String path;

  /// Why the request's framing headers were invalid (see
  /// [checkRequestFraming]), or `null` when they were valid.
  ///
  /// When this is set, `Content-Length` and `Transfer-Encoding` were removed
  /// from [rawRequest] and [headers] (shelf sets `Content-Length` again for a
  /// body of known length), and the request should be rejected with this
  /// error; `AngelShelf` does so before the request is handled. The
  /// constructor never throws for invalid framing.
  final AngelHttpException? framingError;

  List<Cookie>? _cookies;

  @override
  final MockHttpHeaders headers = MockHttpHeaders();

  ShelfRequestContext(
    Angel angelApp,
    Container container,
    shelf.Request request,
    String path,
  ) : this._(angelApp, container, path, _checkOrStrip(request));

  ShelfRequestContext._(
    this.angelApp,
    this.container,
    this.path,
    (shelf.Request, AngelHttpException?) framing,
  ) : rawRequest = framing.$1,
      framingError = framing.$2 {
    app = angelApp;
    rawRequest.headers.forEach(headers.add);
  }

  static (shelf.Request, AngelHttpException?) _checkOrStrip(
    shelf.Request request,
  ) {
    try {
      return (checkRequestFraming(request), null);
    } on AngelHttpException catch (e) {
      var stripped = request.change(
        headers: {
          HttpHeaders.contentLengthHeader: null,
          HttpHeaders.transferEncodingHeader: null,
        },
      );
      return (stripped, e);
    }
  }

  @override
  late final Stream<List<int>> body = _readBody();

  bool _hasReadBody = false;

  // Which a shelf request gives only once.
  Stream<List<int>> _readBody() {
    _hasReadBody = true;
    return rawRequest.read();
  }

  /// [request], which this was made of, for the next shelf handler, with its
  /// body, also if a handler of Angel has read or parsed it.
  @internal
  shelf.Request forNextHandler(shelf.Request request) {
    if (!_hasReadBody) return request;
    var (body, headers) = bodyOf(this);
    return request.change(body: body, headers: headers);
  }

  @override
  List<Cookie> get cookies {
    if (_cookies == null) {
      // Parse cookies
      _cookies = [];
      var value = headers.value('cookie');
      if (value != null) {
        var cookieStrings = value.split(';').map((s) => s.trim());

        for (var cookieString in cookieStrings) {
          try {
            _cookies!.add(Cookie.fromSetCookieValue(cookieString));
          } catch (_) {
            // Ignore malformed cookies, and just don't add them to the container.
          }
        }
      }
    }
    return _cookies!;
  }

  @override
  String get hostname {
    if (rawRequest.headers['host'] case var host?) return host;
    var authority = rawRequest.requestedUri.authority;
    return authority.isEmpty ? 'localhost' : authority;
  }

  @override
  String get method {
    if (!angelApp.allowMethodOverrides) {
      return originalMethod;
    } else {
      return headers.value('x-http-method-override')?.toUpperCase() ??
          originalMethod;
    }
  }

  @override
  String get originalMethod => rawRequest.method;

  /// The address of the client, as `shelf_io` gives it, or as the request has
  /// it that [embedShelf] made this one of.
  ///
  /// Other shelf adapters may not tell: it is `127.0.0.1` then, of every client,
  /// so a check of it, as `enforceIp` of `angel3_auth`, lets all pass. That is
  /// logged, once for each app.
  @override
  InternetAddress get remoteAddress {
    if (rawRequest.context['shelf.io.connection_info']
        case HttpConnectionInfo info) {
      return info.remoteAddress;
    }
    if (rawRequest.context['angel3_shelf.request'] case RequestContext outer) {
      return outer.remoteAddress;
    }
    if (_isWarned[angelApp] != true) {
      _isWarned[angelApp] = true;
      angelApp.logger.warning(
        'The shelf adapter does not tell the address of the client: req.ip is '
        '127.0.0.1 for every client, so checks of it, as enforceIp of '
        'angel3_auth, do nothing.',
      );
    }
    return InternetAddress.loopbackIPv4;
  }

  static final Expando<bool> _isWarned = Expando('isWarned');

  /// The user's session, created once it is first read, if the client did not
  /// send the id of one.
  ///
  /// The client gets its id in a `DARTSESSID` cookie: read this before the
  /// response is streamed, or the session is lost.
  ///
  /// In an app that [embedShelf] serves, it is that of the outer request. It is
  /// `null` if this was not made by an `AngelShelf`.
  @override
  HttpSession? get session {
    if (rawRequest.context['angel3_shelf.request'] case RequestContext outer) {
      return outer.session;
    }
    var sessions = _sessions;
    if (sessions == null) return null;
    if (_session case var session? when !session.isDestroyed) return session;

    var id = cookies
        .where((cookie) => cookie.name == ShelfSessions.cookieName)
        .firstOrNull
        ?.value;
    if (id == null) return _session = _createSession(sessions);
    return _session = sessions.find(id) ?? _createSession(sessions);
  }

  ShelfSession _createSession(ShelfSessions sessions) {
    var isSent = _isResponseSent();
    if (isSent) {
      angelApp.logger.warning(
        'A session was created after the response headers were sent, so the '
        'client will not get its DARTSESSID cookie. Read req.session before '
        'streaming the response body.',
      );
    }
    return sessions.create(store: !isSent);
  }

  ShelfSessions? _sessions;
  ShelfSession? _session;
  bool Function() _isResponseSent = () => false;

  /// Has [session] be one of [sessions], unless [isResponseSent].
  @internal
  void useSessions(ShelfSessions sessions, bool Function() isResponseSent) {
    _sessions = sessions;
    _isResponseSent = isResponseSent;
  }

  /// The cookie of the [session], if it was read.
  @internal
  Cookie? get sessionCookie => switch (_session) {
    var session? when !session.isDestroyed => session.cookie(
      secure: rawRequest.requestedUri.scheme == 'https',
    ),
    _ => null,
  };

  /// Discards a session that was created for this request, whose client does not
  /// get its cookie.
  @internal
  void discardNewSession() {
    if (_session case var session? when session.isNew) session.destroy();
  }

  /// The URL that is requested, without a host. As with the other drivers, its
  /// path starts with a slash.
  @override
  late final Uri uri = rawRequest.url.replace(
    path: '/${rawRequest.url.path.replaceFirst(RegExp('^/+'), '')}',
  );
}

/// Checks [request]'s message framing headers, as RFC 9112 §6 asks of a
/// server, and returns it with repeated identical `Content-Length` values
/// collapsed into one.
///
/// Throws [AngelHttpException.badRequest] when `Content-Length` is malformed
/// or has differing values, when `Transfer-Encoding` does not end in a single
/// `chunked`, or when both are sent. Two hops that read such a request's
/// length differently can be used to smuggle requests, so it is rejected
/// rather than guessed at.
///
/// A request this returned is not checked again, so `AngelShelf` and
/// [ShelfRequestContext] can both call it.
shelf.Request checkRequestFraming(shelf.Request request) {
  if (_framingChecked[request] == true) return request;
  var checked = _checkFraming(request);
  _framingChecked[checked] = true;
  return checked;
}

final Expando<bool> _framingChecked = Expando('framingChecked');

shelf.Request _checkFraming(shelf.Request request) {
  var contentLength = request.headers[HttpHeaders.contentLengthHeader];
  var transferEncoding = request.headers[HttpHeaders.transferEncodingHeader];

  if (transferEncoding != null) {
    if (contentLength != null) {
      throw AngelHttpException.badRequest(
        message: 'Content-Length and Transfer-Encoding cannot both be sent.',
      );
    }
    // shelf joins repeated headers with ','. chunked must come last, once.
    var codings = transferEncoding
        .split(',')
        .map((c) => c.trim().toLowerCase())
        .where((c) => c.isNotEmpty)
        .toList();
    if (codings.isEmpty ||
        codings.last != 'chunked' ||
        codings.indexOf('chunked') != codings.length - 1) {
      throw AngelHttpException.badRequest(
        message: 'Invalid Transfer-Encoding: $transferEncoding',
      );
    }
    return request;
  }

  if (contentLength == null) return request;

  var lengths = contentLength
      .split(',')
      .map((v) => MockHttpHeaders.tryParseContentLength(v.trim()))
      .toSet();
  if (lengths.length != 1 || lengths.first == null) {
    throw AngelHttpException.badRequest(
      message: 'Invalid Content-Length: $contentLength',
    );
  }

  var length = '${lengths.first}';
  if (length == contentLength) return request;
  return request.change(headers: {HttpHeaders.contentLengthHeader: length});
}
