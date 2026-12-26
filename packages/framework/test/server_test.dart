import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_mock_request/angel3_mock_request.dart';

import 'package:test/test.dart';

final Uri $foo = Uri.parse('http://localhost:3000/foo');

/// Additional tests to improve coverage of server.dart
void main() {
  group('scoping', () {
    var parent = Angel()..configuration['two'] = 2;
    var child = Angel();
    parent.mount('/child', child);

    test('sets children', () {
      expect(parent.children, contains(child));
    });

    test('sets parent', () {
      expect(child.parent, parent);
    });

    test('properties can climb up hierarchy', () {
      expect(child.findProperty('two'), 2);
    });
  });

  test('subclasses of Angel can be constructed', () {
    var app = _MyApp();
    expect(app.container.make<_MyApp>(), same(app));
    expect(app.container.make<Angel>(), same(app));
  });

  test('shutdown hooks run on close, before services close', () async {
    var app = Angel();
    var events = <String>[];
    app.use('/todos', _ClosingService(events));
    app.shutdownHooks.add((app) => events.add('hook'));
    var http = AngelHttp(app);
    await http.startServer();
    await http.close();
    expect(events, ['hook', 'service closed']);
  });

  test('close lets requests in progress finish, before the hooks', () async {
    var app = Angel();
    var events = <String>[];
    var arrived = Completer<void>();
    app.shutdownHooks.add((app) => events.add('hook'));
    app.get('/slow', (req, res) async {
      arrived.complete();
      await Future.delayed(const Duration(milliseconds: 300));
      events.add('responded');
      return 'done';
    });
    var http = AngelHttp(app);
    await http.startServer('127.0.0.1', 0);
    var client = HttpClient();
    addTearDown(() => client.close(force: true));
    var response = client
        .getUrl(http.uri.replace(path: '/slow'))
        .then((rq) => rq.close())
        .then((rs) => rs.transform(utf8.decoder).join());
    await arrived.future;
    await http.close();
    expect(await response, '"done"');
    expect(events, ['responded', 'hook']);
  });

  test('close does not wait past closeTimeout', () async {
    var app = Angel();
    var arrived = Completer<void>();
    var hung = Completer<void>();
    app.get('/hang', (req, res) {
      arrived.complete();
      return hung.future;
    });
    var http = AngelHttp(app)..closeTimeout = const Duration(milliseconds: 200);
    await http.startServer('127.0.0.1', 0);
    var client = HttpClient();
    addTearDown(() => client.close(force: true));
    var response = client
        .getUrl(http.uri.replace(path: '/hang'))
        .then((rq) => rq.close())
        .then((rs) => rs.drain<void>())
        .then<Object?>((_) => null, onError: (Object e) => e);
    await arrived.future;
    await http.close().timeout(const Duration(seconds: 5));
    // Its connection was closed, rather than kept open.
    expect(await response.timeout(const Duration(seconds: 5)), isNotNull);
  });

  test('uri is https for a secure server', () async {
    var ctx = SecurityContext()
      ..useCertificateChain('dev.pem')
      ..usePrivateKey('dev.key', password: 'dartdart');
    var http = AngelHttp.fromSecurityContext(Angel(), ctx);
    await http.startServer('127.0.0.1', 0);
    addTearDown(http.close);
    expect(http.uri.scheme, 'https');
  });

  test('services still close when a shutdown hook fails', () async {
    var app = Angel();
    var events = <String>[];
    app.use('/todos', _ClosingService(events));
    app.shutdownHooks.add((app) => throw StateError('hook failed'));
    var http = AngelHttp(app);
    await http.startServer();
    await expectLater(http.close(), throwsStateError);
    expect(events, ['service closed']);
  });

  test('custom server generator', () {
    var app = Angel();
    var http = AngelHttp.custom(app, HttpServer.bind);
    expect(http.serverGenerator, HttpServer.bind);
  });

  test('default error handler', () async {
    var app = Angel();
    var http = AngelHttp(app);
    var rq = MockHttpRequest('GET', $foo);
    await (rq.close());
    var rs = rq.response;
    var req = await http.createRequestContext(rq, rs);
    var res = await http.createResponseContext(rq, rs);
    var e = AngelHttpException(
      statusCode: 321,
      message: 'Hello',
      errors: ['foo', 'bar'],
    );
    await app.errorHandler(e, req, res);
    await http.sendResponse(rq, rs, req, res);
    expect(
      ContentType.parse(rs.headers.value('content-type')!).mimeType,
      'text/html',
    );
    expect(rs.statusCode, e.statusCode);
    var body = await rs.transform(utf8.decoder).join();
    expect(body, contains('<title>${e.message}</title>'));
    expect(body, contains('<li>foo</li>'));
    expect(body, contains('<li>bar</li>'));
  });

  test('default error handler escapes HTML', () async {
    var app = Angel();
    var http = AngelHttp(app);
    var rq = MockHttpRequest('GET', $foo);
    await (rq.close());
    var rs = rq.response;
    var req = await http.createRequestContext(rq, rs);
    var res = await http.createResponseContext(rq, rs);
    var e = AngelHttpException(
      message: '<script>alert(1)</script>',
      errors: ['<img src=x onerror=alert(2)>'],
    );
    await app.errorHandler(e, req, res);
    await http.sendResponse(rq, rs, req, res);
    var body = await rs.transform(utf8.decoder).join();
    expect(body, isNot(contains('<script>')));
    expect(body, isNot(contains('<img')));
    expect(body, contains('&lt;script&gt;'));
  });

  group('redirect', () {
    Future<(MockHttpResponse, String)> redirect(String url) async {
      var app = Angel()..get('/', (req, res) => res.redirect(url));
      var rq = MockHttpRequest('GET', Uri(path: '/'));
      await rq.close();
      await AngelHttp(app).handleRequest(rq);
      var body = await rq.response.transform(utf8.decoder).join();
      return (rq.response, body);
    }

    test('sets location header and status', () async {
      var (rs, body) = await redirect('/next?a=1&b=2');
      expect(rs.statusCode, 302);
      expect(rs.headers.value('location'), '/next?a=1&b=2');
      expect(body, contains('href="/next?a=1&amp;b=2"'));
    });

    test('escapes URL in HTML body', () async {
      var (rs, body) = await redirect('/x"><script>alert(1)</script>');
      expect(rs.headers.value('location'), '/x"><script>alert(1)</script>');
      expect(body, isNot(contains('"><script>')));
      expect(body, isNot(contains('</script>"')));
    });

    test('does not emit script URLs in HTML body', () async {
      for (var url in ['javascript:alert(1)', ' JaVa\tScRiPt:alert(1)']) {
        var (_, body) = await redirect(url);
        expect(body.toLowerCase(), isNot(contains('script:')));
      }
    });
  });

  test('plug-ins run on startup', () async {
    var app = Angel();
    app.startupHooks.add((app) => app.configuration['two'] = 2);

    var http = AngelHttp(app);
    await http.startServer();
    expect(app.configuration['two'], 2);
    await app.close();
    await http.close();
  });

  test('warning when adding routes to flattened router', () {
    var app = Angel()..optimizeForProduction(force: true);
    app.dumpTree();
    app.get('/', (req, res) => 2);
    app.mount('/foo', Router()..get('/', (req, res) => 3));
  });

  test('services close on close call', () async {
    var app = Angel();
    var svc = CustomCloseService();
    expect(svc.value, 2);
    app.use('/', svc);
    await app.close();
    expect(svc.value, 3);
  });

  test('global injection added to injection map', () async {
    var app = Angel()..configuration['a'] = 'b';
    var http = AngelHttp(app);
    app.get(
      '/',
      ioc(
        (String a) => a,
        injection: InjectionRequest.constant(
          required: [
            ['a', String],
          ],
        ),
      ),
    );
    var rq = MockHttpRequest('GET', Uri.parse('/'));
    await (rq.close());
    await http.handleRequest(rq);
    var body = await rq.response.transform(utf8.decoder).join();
    expect(body, json.encode('b'));
  });

  test('global injected serializer', () async {
    var app = Angel()..serializer = (_) => 'x';
    var http = AngelHttp(app);
    app.get($foo.path, (req, ResponseContext res) => res.serialize(null));
    var rq = MockHttpRequest('GET', $foo);
    await (rq.close());
    await http.handleRequest(rq);
    var body = await rq.response.transform(utf8.decoder).join();
    expect(body, 'x');
  });

  group('handler results', () {
    var app = Angel();
    var http = AngelHttp(app);
    app.responseFinalizers.add(
      (req, res) => throw AngelHttpException.forbidden(),
    );
    late RequestContext req;
    late ResponseContext res;

    setUp(() async {
      var rq = MockHttpRequest('GET', $foo);
      await (rq.close());
      req = await http.createRequestContext(rq, rq.response);
      res = await http.createResponseContext(rq, rq.response);
    });

    group('getHandlerResult', () {
      test('return request handler', () async {
        handler(req, res) => (req, res) async {
          return 2;
        };
        var r = await app.getHandlerResult(handler, req, res);
        expect(r, 2);
      });

      test('return future', () async {
        var handler = Future.value(2);
        expect(await app.getHandlerResult(handler, req, res), 2);
      });
    });

    group('executeHandler', () {
      test('return Stream', () async {
        handler(req, res) => Stream.fromIterable([2, 3]);
        expect(await app.executeHandler(handler, req, res), isFalse);
      });

      test('end response', () async {
        handler(req, ResponseContext res) => res.close();
        expect(await app.executeHandler(handler, req, res), isFalse);
      });
    });
  });

  group('handleAngelHttpException', () {
    late Angel app;
    late AngelHttp http;

    setUp(() async {
      app = Angel();
      app.get('/wtf', (req, res) => throw AngelHttpException.forbidden());
      app.get('/wtf2', (req, res) => throw AngelHttpException.forbidden());
      http = AngelHttp(app);
      await http.startServer('127.0.0.1', 0);

      var oldHandler = app.errorHandler;
      app.errorHandler = (e, req, res) {
        print('FATAL: ${e.error ?? e}');
        print(e.stackTrace);
        return oldHandler(e, req, res);
      };
    });

    tearDown(() => app.close());

    test('can send json', () async {
      var rq = MockHttpRequest('GET', Uri(path: 'wtf'))
        ..headers.set('accept', 'application/json');
      await rq.close();
      http.handleRequest(rq);
      await rq.response.toList();
      expect(rq.response.statusCode, 403);
      expect(rq.response.headers.contentType!.mimeType, 'application/json');
    });

    test('can throw in finalizer', () async {
      var rq = MockHttpRequest('GET', Uri(path: 'wtf'))
        ..headers.set('accept', 'application/json');
      await rq.close();
      http.handleRequest(rq);
      await rq.response.toList();
      expect(rq.response.statusCode, 403);
      expect(rq.response.headers.contentType!.mimeType, 'application/json');
    });

    test('can send html', () async {
      var rq = MockHttpRequest('GET', Uri(path: 'wtf2'));
      //rq.headers.set('accept', 'text/html');
      await rq.close();
      http.handleRequest(rq);
      await rq.response.toList();
      expect(rq.response.statusCode, 403);
      expect(rq.response.headers.contentType?.mimeType, 'text/html');
      // A charset name dart:io knows; 'utf8' is not one.
      var charset = rq.response.headers.contentType?.charset;
      expect(Encoding.getByName(charset), utf8);
    });
  });
}

class CustomCloseService extends Service {
  int value = 2;

  @override
  void close() {
    value = 3;
    super.close();
  }
}

class _MyApp extends Angel {
  _MyApp() : super();
}

class _ClosingService extends Service {
  final List<String> events;
  _ClosingService(this.events);

  @override
  Future<void> close() async => events.add('service closed');
}

@Expose('/foo')
class FooController extends Controller {
  @Expose('/bar')
  Future<String> bar() async => 'baz';
}
