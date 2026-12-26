import 'package:angel3_framework/angel3_framework.dart';

/// Whether [req] is a CORS preflight: an `OPTIONS` request, whatever a method
/// override makes of it, with one `Access-Control-Request-Method` header. One
/// with several, as no browser sends, is checked as any other request.
bool isPreflight(RequestContext req) =>
    req.originalMethod == 'OPTIONS' &&
    req.headers?['access-control-request-method']?.length == 1;

/// Answers a CORS preflight with an empty `204`, as browsers send it without
/// credentials, and returns `false`, so that no handler after it runs. The
/// headers that `cors()` set before are kept; it sets none of its own.
Future<bool> answerPreflight(ResponseContext res) async {
  if (res.isOpen) {
    res.statusCode = 204;
    res.contentLength = 0;
    await res.close();
  }
  return false;
}
