import 'dart:convert';

import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_client/base_angel_client.dart';
import 'package:angel3_client/io.dart' as c;
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

class _Client extends BaseAngelClient {
  _Client(super.client, super.baseUrl);

  @override
  Stream<String> authenticateViaPopup(
    String url, {
    String eventName = 'token',
  }) => throw UnsupportedError('popup');
}

void main() {
  group('a relative URL', () {
    late List<String> sent;

    _Client connect(String baseUrl) => _Client(
      MockClient((rq) async {
        sent.add('${rq.method} ${rq.url}');
        return http.Response('{"data":{},"token":"<jwt>"}', 200);
      }),
      baseUrl,
    );

    setUp(() => sent = []);

    for (var (url, expected) in [
      ('foo', 'http://h:3000/api/foo'),
      ('foo?x=1', 'http://h:3000/api/foo?x=1'),
      ('/foo', 'http://h:3000/foo'),
      ('http://other/foo', 'http://other/foo'),
    ]) {
      test('is of the host of the base URL: $url', () async {
        var client = connect('http://h:3000/api');
        var uri = Uri.parse(url);
        await client.get(uri);
        await client.head(uri);
        await client.post(uri);
        await client.put(uri);
        await client.patch(uri);
        await client.delete(uri);
        expect(sent, [
          for (var method in ['GET', 'HEAD', 'POST', 'PUT', 'PATCH', 'DELETE'])
            '$method $expected',
        ]);
      });
    }

    test('keeps the query of the base URL', () async {
      var client = connect('http://h/api?key=x');
      await client.get(Uri.parse('foo'));
      await client.get(Uri.parse('foo?a=1'));
      await client.authenticate(type: 'local', credentials: {});
      expect(sent, [
        'GET http://h/api/foo?key=x',
        'GET http://h/api/foo?key=x&a=1',
        'POST http://h/auth/local?key=x',
      ]);
    });

    test('of the sign-in is under the path, without a slash', () async {
      var client = connect('http://h/api');
      await client.authenticate(type: 'local', authEndpoint: 'auth');
      expect(sent, ['POST http://h/api/auth/local']);
    });
  });

  group('signing in', () {
    late AngelHttp driver;
    late c.Rest client;
    late List<String> logged;

    setUp(() async {
      var app = Angel(logger: Logger.detached('auth'));
      var auth = AngelAuth<Map<String, dynamic>>(
        serializer: (user) => user['id'] as String,
        deserializer: (id) => {'id': id},
      );
      auth.strategies['local'] = LocalAuthStrategy(
        (username, password) => {'id': username},
      );
      await app.configure(auth.configureServer);
      app.post(
        '/auth/local',
        auth.authenticate('local', AngelAuthOptions(canRespondWithJson: true)),
      );
      app
          .chain([requireAuthentication<Map<String, dynamic>>()])
          .get(
            '/me',
            (req, res) => req.container!.make<Map<String, dynamic>>(),
          );
      driver = AngelHttp(app);
      await driver.startServer('127.0.0.1', 0);
      addTearDown(driver.close);
      client = c.Rest('${driver.uri}');
      addTearDown(client.close);
      logged = [];
      var sub = Logger.root.onRecord.listen((r) => logged.add(r.message));
      addTearDown(sub.cancel);
    });

    Future<c.AngelAuthResult> signIn(String user) => client.authenticate(
      type: 'local',
      credentials: {'username': user, 'password': 'x'},
    );

    Future<Object?> me() async =>
        (json.decode((await client.get(Uri.parse('/me'))).body) as Map)['id'];

    test('signs the later requests in', () async {
      expect((await client.get(Uri.parse('/me'))).statusCode, 401);
      var result = await signIn('a');
      expect(client.authToken, result.token);
      expect(await me(), 'a');
      await client.logout();
      expect((await client.get(Uri.parse('/me'))).statusCode, 401);
    });

    test('has the token once onAuthenticated tells it', () async {
      var token = client.onAuthenticated.first.then((_) => client.authToken);
      var result = await signIn('a');
      expect(await token, result.token);
    });

    test('is as the new user, not that of an earlier token', () async {
      var first = await signIn('a');
      expect((await signIn('b')).data, {'id': 'b'});
      expect(await me(), 'b');
      expect((await client.reviveJwt(first.token!)).data, {'id': 'a'});
      expect(await me(), 'a');
    });

    test('keeps the token if it fails', () async {
      var token = (await signIn('a')).token;
      await expectLater(
        client.reviveJwt('invalid'),
        throwsA(isA<c.AngelHttpException>()),
      );
      expect(client.authToken, token);
    });

    test('without credentials revives the authToken', () async {
      client.authToken = (await signIn('a')).token;
      expect((await client.authenticate()).data, {'id': 'a'});
    });

    test('does not log the token', () async {
      var token = (await signIn('a')).token!;
      expect(logged.where((message) => message.contains(token)), isEmpty);
    });
  });
}
