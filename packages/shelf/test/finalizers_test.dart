import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_shelf/angel3_shelf.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';

/// The [Angel.responseFinalizers] of an [AngelShelf].
void main() {
  late Angel app;
  late int runs;

  setUp(() {
    app = Angel(logger: Logger.detached('shelf'));
    runs = 0;
  });

  Future<(shelf.Response, String)> get({
    bool isMiddleware = false,
    Map<String, String> headers = const {},
  }) async {
    var driver = AngelShelf(app);
    var handler = isMiddleware
        ? driver.middleware((_) => shelf.Response.ok('inner'))
        : driver.handler;
    const limit = Duration(seconds: 5);
    var rs = await Future.sync(
      () => handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost/'),
          headers: {'accept': 'application/json', ...headers},
        ),
      ),
    ).timeout(limit);
    return (rs, await rs.readAsString().timeout(limit));
  }

  void addFinalizer([Duration? delay]) {
    app.responseFinalizers.add((req, res) async {
      if (delay != null) await Future<void>.delayed(delay);
      runs++;
      res.headers['x-finalized'] = 'yes';
      res.cookies.add(Cookie('a', '1'));
    });
  }

  const slow = Duration(milliseconds: 20);

  for (var (name, handler, body) in <(String, RequestHandler, String)>[
    ('a value', (req, res) => 'ok', '"ok"'),
    ('writes', (req, res) => res.write('text'), 'text'),
    (
      'a response that the handler closes',
      (req, res) async {
        res.write('text');
        await res.close();
      },
      'text',
    ),
    (
      'one that it closes, and does not wait for',
      (req, res) {
        res
          ..write('text')
          ..close();
      },
      'text',
    ),
    (
      'streams',
      (req, res) async {
        res.write('a');
        await res.addStream(Stream.value(utf8.encode('b')));
        await res.addStream(Stream.value(utf8.encode('c')));
        res.write('d');
      },
      'abcd',
    ),
  ]) {
    for (var isMiddleware in [false, true]) {
      for (var delay in [null, slow]) {
        test('run once, before $name is sent'
            '${delay == null ? '' : ', also if slow'}'
            '${isMiddleware ? ', as a middleware' : ''}', () async {
          addFinalizer(delay);
          app.get('/', handler);
          var (rs, got) = await get(isMiddleware: isMiddleware);
          expect((rs.statusCode, got), (200, body));
          expect(rs.headers['x-finalized'], 'yes');
          expect(rs.headers['set-cookie'], startsWith('a=1'));
          expect(runs, 1);
        });
      }
    }
  }

  test('run for an error', () async {
    addFinalizer();
    app.get('/', (req, res) => throw AngelHttpException.forbidden());
    var (rs, _) = await get();
    expect((rs.statusCode, rs.headers['x-finalized'], runs), (403, 'yes', 1));
  });

  test('run for a request that is not well-formed', () async {
    addFinalizer();
    var (rs, _) = await get(headers: {'content-length': 'x'});
    expect((rs.statusCode, rs.headers['x-finalized'], runs), (400, 'yes', 1));
  });

  test('can change the status, and see no body', () async {
    bool? isBuffered;
    app
      ..responseFinalizers.add((req, res) {
        isBuffered = res.isBuffered;
        res.statusCode = 202;
      })
      ..get('/', (req, res) => 'ok');
    var (rs, _) = await get();
    expect((rs.statusCode, isBuffered), (202, false));
  });

  for (var (name, handler) in <(String, RequestHandler)>[
    ('a value', (req, res) => 'secret'),
    (
      'a response that the handler closes, and does not wait for',
      (req, res) {
        res
          ..write('secret')
          ..close();
      },
    ),
    (
      'a stream',
      (req, res) => res.addStream(Stream.value(utf8.encode('secret'))),
    ),
  ]) {
    for (var delay in [null, slow]) {
      test('that fail give an error in place of $name'
          '${delay == null ? '' : ', also if slow'}', () async {
        app
          ..responseFinalizers.add((req, res) {
            Never fail() => throw AngelHttpException.forbidden();
            return delay == null ? fail() : Future.delayed(delay, fail);
          })
          ..get('/', handler);
        var (rs, body) = await get();
        expect(rs.statusCode, 403);
        expect((json.decode(body) as Map)['status_code'], 403);
      });
    }
  }

  for (var isMiddleware in [false, true]) {
    test('leave the answer to a handler that continues after it'
        '${isMiddleware ? ', as a middleware' : ''}', () async {
      addFinalizer(slow);
      app.get('/', (req, res) {
        res
          ..write('text')
          ..close();
        return true;
      });
      var (rs, body) = await get(isMiddleware: isMiddleware);
      expect((rs.statusCode, body, runs), (200, 'text', 1));
    });
  }

  test('do not run for a detached response', () async {
    addFinalizer();
    app.get('/', (req, res) async {
      await res.detach();
      res.write('text');
      await res.close();
      await req.close();
    });
    var (rs, body) = await get();
    expect((rs.statusCode, body, runs), (200, 'text', 0));
  });

  test('do not run for a request that Angel does not answer', () async {
    addFinalizer();
    var (rs, body) = await get(isMiddleware: true);
    expect((rs.statusCode, body, runs), (200, 'inner', 0));
    (rs, _) = await get();
    expect((rs.statusCode, runs), (404, 0));
  });

  for (var delay in [null, slow]) {
    test('that are running let a response be reopened'
        '${delay == null ? '' : ', also if slow'}', () async {
      addFinalizer(delay);
      app.get('/', (req, res) {
        res
          ..write('secret')
          ..close()
          ..discardUnsent(reopen: true);
        throw AngelHttpException.forbidden();
      });
      var (rs, body) = await get();
      expect(rs.statusCode, 403);
      expect((json.decode(body) as Map)['status_code'], 403);
    });
  }

  test('may drop the body', () async {
    app
      ..responseFinalizers.add((req, res) => res.discardUnsent())
      ..get('/', (req, res) => res.write('secret'));
    var (rs, body) = await get();
    expect((rs.statusCode, body), (200, ''));
  });

  test('that are running let a stream be dropped', () async {
    var isCanceled = Completer<void>();
    var source = StreamController<List<int>>(onCancel: isCanceled.complete)
      ..add(utf8.encode('secret'));
    addFinalizer(slow);
    app.get('/', (req, res) {
      res.write('secret');
      unawaited(res.addStream(source.stream));
      res.discardUnsent();
      throw AngelHttpException.forbidden();
    });
    var (rs, body) = await get();
    expect(rs.statusCode, 403);
    expect(body, isNot(contains('secret')));
    await isCanceled.future.timeout(const Duration(seconds: 5));
  });
}
