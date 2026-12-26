import 'dart:async';
import 'dart:convert';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_shelf/angel3_shelf.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';

/// [ResponseContext.discardUnsent], as `angel3_auth` calls it to keep the JWT
/// of a refused login out of the response.
void main() {
  late AngelShelf driver;

  Future<(int, String)> run(
    FutureOr<Object?> Function(ResponseContext res) handler,
  ) async {
    var app = Angel()..get('/', (req, res) => handler(res));
    driver = AngelShelf(app);
    await driver.startServer();
    addTearDown(driver.close);
    var rs = await driver.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost/'),
        headers: {'accept': 'application/json'},
      ),
    );
    return (rs.statusCode, await rs.readAsString());
  }

  test('leaves only the error page of a handler that fails', () async {
    var (status, body) = await run((res) {
      res
        ..write('secret')
        ..discardUnsent();
      throw AngelHttpException.forbidden();
    });
    expect(status, 403);
    expect(body, isNot(contains('secret')));
    expect((json.decode(body) as Map)['status_code'], 403);
  });

  test('keeps the first bytes, and what is written after', () async {
    var lengths = <int>[];
    var got = await run((res) async {
      lengths.add(res.unsentLength);
      res.write('kept ');
      var length = res.unsentLength;
      lengths.add(length);
      res
        ..write('se')
        ..write('cret')
        ..discardUnsent(keep: 100);
      lengths.add(res.unsentLength);
      res.discardUnsent(keep: length);
      lengths.add(res.unsentLength);
      res.write('text');
      await res.close();
      return false;
    });
    expect(got, (200, 'kept text'));
    expect(lengths, [0, 5, 11, 5]);
  });

  test('keeps a part of a write', () async {
    var got = await run((res) async {
      res
        ..write('ab')
        ..write('cdef')
        ..discardUnsent(keep: 3);
      await res.close();
      return false;
    });
    expect(got, (200, 'abc'));
  });

  test('drops a stream too', () async {
    var isCanceled = false;
    var source = StreamController<List<int>>(onCancel: () => isCanceled = true)
      ..add(utf8.encode('secret'));
    var got = await run((res) async {
      res.write('kept ');
      var length = res.unsentLength;
      // Waits for shelf to send it.
      unawaited(res.addStream(source.stream));
      await pumpEventQueue();
      res
        ..discardUnsent(keep: length)
        ..write('text');
      await res.close();
      return false;
    });
    expect(got, (200, 'kept text'));
    expect(isCanceled, isTrue);
  });

  test('writes and streams are sent in order without it', () async {
    var got = await run((res) async {
      res.write('a');
      var added = res.addStream(Stream.value(utf8.encode('b')));
      unawaited(
        added.then((_) {
          res.write('c');
          return res.close();
        }),
      );
      await res.detach();
      return false;
    });
    expect(got, (200, 'abc'));
  });

  test('leaves a closed response as it is', () async {
    var got = await run((res) async {
      res.write('done');
      await res.close();
      res.discardUnsent();
      return false;
    });
    expect(got, (200, 'done'));
  });

  test('takes only a keep that is not negative', () async {
    await run((res) async {
      expect(() => res.discardUnsent(keep: -1), throwsRangeError);
      await res.close();
      return false;
    });
  });
}
