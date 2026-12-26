@TestOn('browser')
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:angel3_client/browser.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' show CustomEvent, CustomEventInit, window;

/// Of `dart test -p chrome`.
void main() {
  late Rest client;

  setUp(() {
    window.localStorage.clear();
    client = Rest('http://127.0.0.1:1');
  });

  test('reviveJwt sends its JWT, also if none is stored', () async {
    var isThrown = false;
    try {
      await client.reviveJwt('<jwt>');
    } catch (e) {
      isThrown = true;
      // There is no server: it tried to send it.
      expect('$e', contains('/auth/token'));
    }
    expect(isThrown, isTrue);
  });

  test('authenticate fails without a stored JWT', () {
    expect(client.authenticate(), throwsA(isA<Exception>()));
  });

  test('a sign-in is stored, and logout removes all of it', () async {
    client.signedIn(AngelAuthResult(token: '<jwt>', data: {'email': 'a@b.c'}));
    expect(client.authToken, '<jwt>');
    expect(json.decode(window.localStorage.getItem('token')!), '<jwt>');
    expect(json.decode(window.localStorage.getItem('user')!), {
      'email': 'a@b.c',
    });
    await client.logout();
    expect(client.authToken, isNull);
    expect(window.localStorage.length, 0);
  });

  group('authenticateViaPopup', () {
    late JSAny? open;
    late JSObject popup;

    setUp(() {
      open = globalContext['open'];
      popup = JSObject()..['closed'] = false.toJS;
    });

    tearDown(() => globalContext['open'] = open);

    void openAs(JSObject? popup) =>
        globalContext['open'] = ((JSAny? url, JSAny? name) => popup).toJS;

    void sendToken(String token) => window.dispatchEvent(
      CustomEvent('token', CustomEventInit(detail: token.toJS)),
    );

    test('fails if the browser blocks the popup', () async {
      openAs(null);
      await expectLater(
        client.authenticateViaPopup('/auth/google'),
        emitsInOrder([emitsError(isA<AngelHttpException>()), emitsDone]),
      );
    });

    test('gives the token', () async {
      openAs(popup);
      var tokens = client.authenticateViaPopup('/auth/google').toList();
      sendToken('<jwt>');
      expect(await tokens, ['<jwt>']);
    });

    test('fails once the popup is closed', () async {
      openAs(popup);
      var tokens = client.authenticateViaPopup('/auth/google');
      popup['closed'] = true.toJS;
      await expectLater(
        tokens,
        emitsInOrder([emitsError(isA<AngelHttpException>()), emitsDone]),
      );
    });

    test('can be cancelled', () async {
      openAs(popup);
      var tokens = <String>[];
      var sub = client.authenticateViaPopup('/').listen(tokens.add);
      await sub.cancel();
      sendToken('<jwt>');
      await pumpEventQueue();
      expect(tokens, isEmpty);
    });
  });
}
