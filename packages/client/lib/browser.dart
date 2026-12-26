/// Browser client library for the Angel framework.
library;

import 'dart:async' show Future, Stream, StreamController, Timer;
import 'dart:js_interop';

import 'package:web/web.dart';

import 'dart:convert';

import 'package:http/browser_client.dart' as http;

import 'angel3_client.dart';
import 'base_angel_client.dart';
export 'angel3_client.dart';

/// Queries an Angel server via REST.
class Rest extends BaseAngelClient {
  Rest(String basePath) : super(http.BrowserClient(), basePath);

  @override
  Future<AngelAuthResult> authenticate({
    String? type,
    credentials,
    String authEndpoint = '/auth',
  }) async {
    if (credentials == null && (type == null || type == 'token')) {
      var storedToken = window.localStorage.getItem('token');
      if (storedToken == null) {
        throw Exception(
          'Cannot revive token from localStorage - there is none.',
        );
      }

      credentials = {'token': json.decode(storedToken)};
    }

    return super.authenticate(
      type: type,
      credentials: credentials,
      authEndpoint: authEndpoint,
    );
  }

  @override
  void signedIn(AngelAuthResult result) {
    window.localStorage.setItem('token', json.encode(authToken = result.token));
    window.localStorage.setItem('user', json.encode(result.data));
  }

  @override
  Stream<String> authenticateViaPopup(
    String url, {
    String eventName = 'token',
    String? errorMessage,
  }) {
    var ctrl = StreamController<String>();
    var wnd = window.open(url, 'angel_client_auth_popup');
    if (wnd == null) {
      // Blocked by the browser, as one opened by no click of the user.
      ctrl
        ..addError(
          AngelHttpException.notAuthenticated(
            message: errorMessage ?? 'The browser blocked the popup window.',
          ),
        )
        ..close();
      return ctrl.stream;
    }
    Timer? timer;
    late JSFunction listener;

    void done() {
      timer?.cancel();
      window.removeEventListener(eventName, listener);
      ctrl.close();
    }

    // The token, of the event the popup fires on this window.
    // A typed parameter, as a function converted with `toJS` may not take
    // `dynamic`, which dart2js rejects.
    listener = ((Event e) {
      if (ctrl.isClosed) return;
      ctrl.add((e as CustomEvent).detail.toString());
      done();
    }).toJS;
    window.addEventListener(eventName, listener);

    ctrl.onCancel = done;
    timer = Timer.periodic(Duration(milliseconds: 500), (_) {
      if (ctrl.isClosed) return;
      if (wnd.closed) {
        ctrl.addError(
          AngelHttpException.notAuthenticated(
            message: errorMessage ?? 'Authentication via popup window failed.',
          ),
        );
        done();
      }
    });

    return ctrl.stream;
  }

  @override
  Future logout() {
    window.localStorage.removeItem('token');
    window.localStorage.removeItem('user');
    return super.logout();
  }
}
