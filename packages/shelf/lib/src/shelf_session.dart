import 'dart:io';
import 'dart:math';

import 'package:angel3_mock_request/angel3_mock_request.dart';

/// The sessions of an `AngelShelf`, which are in the memory of its isolate.
class ShelfSessions {
  /// The cookie of the session's id, as with `dart:io`.
  static const String cookieName = 'DARTSESSID';

  static const Duration _maxPruneInterval = Duration(minutes: 1);
  static final Random _random = Random.secure();

  /// How long a session may go unused before it is discarded.
  final Duration timeout;

  final Map<String, ShelfSession> _sessions = {};
  DateTime _lastPrune = DateTime.now();

  ShelfSessions(this.timeout);

  /// The session of [id], or `null` if there is none, or it has expired.
  ShelfSession? find(String id) {
    _prune();
    var session = _sessions[id];
    if (session == null) return null;
    if (session._isExpired(DateTime.now())) {
      _expire(session);
      return null;
    }
    return session
      .._isNew = false
      .._lastSeen = DateTime.now();
  }

  /// A new session, of an id of its own: never of one that a client sent, which
  /// would allow session fixation. If not to [store], it is of one request only.
  ShelfSession create({bool store = true}) {
    _prune();
    var id = [
      for (var i = 0; i < 16; i++)
        _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    var session = ShelfSession._(id, this);
    if (store) _sessions[id] = session;
    return session;
  }

  /// Discards the sessions that have expired, so that those of clients that do
  /// not return do not fill the memory.
  void _prune() {
    var now = DateTime.now();
    var interval = timeout < _maxPruneInterval ? timeout : _maxPruneInterval;
    if (now.difference(_lastPrune) < interval) return;
    _lastPrune = now;
    [
      for (var session in _sessions.values)
        if (session._isExpired(now)) session,
    ].forEach(_expire);
  }

  void _expire(ShelfSession session) {
    session.destroy();
    session._onTimeout?.call();
  }
}

/// A session of an `AngelShelf`.
class ShelfSession extends MockHttpSession {
  final ShelfSessions _store;
  DateTime _lastSeen = DateTime.now();
  bool _isNew = true;
  bool _isDestroyed = false;
  void Function()? _onTimeout;

  ShelfSession._(String id, this._store) : super(id: id);

  bool _isExpired(DateTime now) => now.difference(_lastSeen) > _store.timeout;

  /// Whether [destroy] was called, or it has expired.
  bool get isDestroyed => _isDestroyed;

  @override
  bool get isNew => _isNew;

  @override
  void destroy() {
    _isDestroyed = true;
    _store._sessions.remove(id);
  }

  @override
  set onTimeout(void Function() callback) => _onTimeout = callback;

  /// The cookie that gives its id to the client.
  Cookie cookie({required bool secure}) => Cookie(ShelfSessions.cookieName, id)
    ..path = '/'
    ..httpOnly = true
    ..secure = secure;
}
