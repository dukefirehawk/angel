# Issue 232

I ran into this while checking upload handling in [the Dart web-framework benchmark](https://github.com/the-benchmarker/web-frameworks/pull/11042). In a `multipart/form-data` request, changing a part's disposition from `form-data` to `attachment` still puts it in `req.uploadedFiles`.

## Reproduction

Tested with Dart 3.14.3, `angel3_framework` 10.5.0, `angel3_mock_request` 10.1.0 and `belatuk_http_server` 5.0.0.

```dart
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_mock_request/angel3_mock_request.dart';

Future<void> main() async {
  final app = Angel();
  for (final kind in ['form-data', 'attachment']) {
    final request = MockHttpRequest('POST', Uri(path: '/upload'))
      ..headers.set('content-type', 'multipart/form-data; boundary=X')
      ..write('--X\r\n'
          'Content-Disposition: $kind; name="file"; filename="payload.bin"\r\n'
          'Content-Type: application/octet-stream\r\n\r\n'
          'abc\r\n--X--\r\n');
    await request.close();
    final context = await HttpRequestContext.from(request, app, '/upload');
    await context.parseBody();
    print('$kind: ${context.uploadedFiles!.length} file(s)');
    await context.close();
  }
}
```

Both iterations report one file. I also observed this through AngelHttp on Linux with Content-Length and chunked requests.

## Expected behavior

[RFC 7578 §4.2](https://www.rfc-editor.org/rfc/rfc7578.html#section-4.2) requires each part to have a `form-data` disposition and a `name` parameter. Could `parseBody()` reject the attachment like other malformed multipart input, before exposing it as an uploaded form file?

The current [file classification](https://github.com/dart-backend/angel/blob/master/packages/framework/lib/src/core/request_context.dart#L563-L570) checks for a filename. The original disposition is still available through `file.formData.contentDisposition.value`, so a handler can check this for file parts today.
