@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:angel3_client/angel3_client.dart';
import 'package:angel3_websocket/browser.dart';
import 'package:test/test.dart';

/// The browser client, of a page and its popups.
void main() {
  test('takes a URL that is relative to the page', () {
    var page = Uri.base;
    Uri uriOf(String url) => WebSockets(url).websocketUri;
    var scheme = page.scheme == 'https' ? 'wss' : 'ws';
    var origin = '$scheme://${page.host}:${page.port}';
    expect('${uriOf('/ws')}', '$origin/ws');
    expect('${uriOf('/ws?a=b')}', '$origin/ws?a=b');
    expect('${uriOf('//example.com/ws')}', '$scheme://example.com/ws');
    expect('${uriOf('ws')}', '${page.resolve('ws').replace(scheme: scheme)}');
    expect('${uriOf('http://example.com/ws')}', 'ws://example.com/ws');
    expect('${uriOf('https://example.com/ws')}', 'wss://example.com/ws');
    expect('${uriOf('wss://example.com/ws')}', 'wss://example.com/ws');
  });

  test('a popup that the browser blocks is a 401', () async {
    var open = globalContext['open'];
    addTearDown(() => globalContext['open'] = open);
    globalContext['open'] = ((JSAny? url, JSAny? name) => null).toJS;
    for (var message in [null, 'Allow popups.']) {
      var client = WebSockets('http://localhost/ws');
      addTearDown(client.close);
      var tokens = client.authenticateViaPopup('/auth', errorMessage: message);
      await expectLater(
        tokens.timeout(const Duration(seconds: 3)),
        emitsInOrder([
          emitsError(
            isA<AngelHttpException>()
                .having((e) => e.statusCode, 'statusCode', 401)
                .having(
                  (e) => e.message,
                  'message',
                  message ?? contains('popup'),
                ),
          ),
          emitsDone,
        ]),
      );
    }
  });
}
