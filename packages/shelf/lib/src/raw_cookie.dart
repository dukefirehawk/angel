import 'dart:io';

/// A cookie of a `Set-Cookie` header that another handler wrote, which is sent
/// as it was, also what `dart:io` does not know of it, as `Partitioned`.
///
/// A change to it is sent too, without that; but none to one that `dart:io`
/// cannot read, which has only a [name] and a [value].
class RawCookie implements Cookie {
  final String _raw;
  final String _name, _value;
  final Cookie? _cookie;

  /// What the attributes are kept in of one that cannot be read.
  late final Cookie _attributes = _cookie ?? Cookie('unread', '');
  late final String? _before = _cookie?.toString();

  RawCookie(this._raw)
    : _name = _pairOf(_raw).$1,
      _value = _pairOf(_raw).$2,
      _cookie = _read(_raw) {
    // Before any change.
    _before;
  }

  static (String, String) _pairOf(String raw) {
    var pair = raw.split(';').first, i = pair.indexOf('=');
    return i < 0
        ? (pair.trim(), '')
        : (pair.substring(0, i).trim(), pair.substring(i + 1).trim());
  }

  static Cookie? _read(String raw) {
    try {
      return Cookie.fromSetCookieValue(raw);
    } on Exception {
      return null;
    }
  }

  @override
  String get name => _cookie?.name ?? _name;
  @override
  set name(String value) => _attributes.name = value;

  @override
  String get value => _cookie?.value ?? _value;
  @override
  set value(String value) => _attributes.value = value;

  @override
  DateTime? get expires => _attributes.expires;
  @override
  set expires(DateTime? value) => _attributes.expires = value;

  @override
  int? get maxAge => _attributes.maxAge;
  @override
  set maxAge(int? value) => _attributes.maxAge = value;

  @override
  String? get domain => _attributes.domain;
  @override
  set domain(String? value) => _attributes.domain = value;

  @override
  String? get path => _attributes.path;
  @override
  set path(String? value) => _attributes.path = value;

  @override
  bool get secure => _attributes.secure;
  @override
  set secure(bool value) => _attributes.secure = value;

  @override
  bool get httpOnly => _attributes.httpOnly;
  @override
  set httpOnly(bool value) => _attributes.httpOnly = value;

  @override
  SameSite? get sameSite => _attributes.sameSite;
  @override
  set sameSite(SameSite? value) => _attributes.sameSite = value;

  @override
  String toString() {
    var now = _cookie?.toString();
    return now == null || now == _before ? _raw : now;
  }
}
