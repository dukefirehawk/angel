import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_framework/http2.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:test/test.dart';

import 'http2/http2_client.dart';

/// [ResponseContext.discardUnsent], over a real server of each protocol.
void main() {
  for (var isHttp2 in [false, true]) {
    group(isHttp2 ? 'HTTP/2' : 'HTTP/1', () {
      late Angel app;
      late http.BaseClient client;
      late Uri root;

      setUp(() async {
        app = Angel();
        if (isHttp2) {
          var driver = AngelHttp2(
            app,
            SecurityContext()
              ..useCertificateChain('dev.pem')
              ..usePrivateKey('dev.key', password: 'dartdart')
              ..setAlpnProtocols(['h2'], true),
          );
          var server = await driver.startServer();
          root = Uri.parse('https://127.0.0.1:${server.port}');
          client = Http2Client();
          addTearDown(driver.close);
        } else {
          var driver = AngelHttp(app);
          await driver.startServer('127.0.0.1', 0);
          root = driver.uri;
          client = IOClient();
          addTearDown(driver.close);
        }
        addTearDown(() => client.close());
      });

      /// The answer of [handler], with a finalizer that waits for [finalized].
      Future<http.Response> run(
        FutureOr<void> Function(ResponseContext res) handler, {
        Future<void> Function()? finalized,
      }) {
        if (finalized != null) {
          app.responseFinalizers.add((req, res) => finalized());
        }
        app.get('/', (req, res) => handler(res));
        return client.get(root, headers: {'accept': 'application/json'});
      }

      test('drops writes that wait for a finalizer', () async {
        var done = Completer<void>();
        var lengths = <int>[];
        var rs = await run((res) async {
          res
            ..write('kept ')
            ..write('se');
          lengths.add(res.unsentLength);
          res.write('cret');
          lengths.add(res.unsentLength);
          // In the middle of a write.
          res.discardUnsent(keep: 6);
          lengths.add(res.unsentLength);
          res.write('.');
          done.complete();
          await res.close();
        }, finalized: () => done.future);
        expect((rs.statusCode, rs.body), (200, 'kept s.'));
        expect(lengths, [7, 11, 6]);
      });

      test('leaves only the error page of a handler that fails', () async {
        var rs = await run((res) {
          res
            ..write('secret')
            ..discardUnsent();
          throw AngelHttpException.forbidden();
        }, finalized: () => Future.delayed(const Duration(milliseconds: 30)));
        expect(rs.statusCode, 403);
        expect((json.decode(rs.body) as Map)['status_code'], 403);
      });

      test('drops what is in the buffer', () async {
        var rs = await run((res) async {
          res
            ..useBuffer()
            ..write('kept secret');
          expect(res.unsentLength, 11);
          res
            ..discardUnsent(keep: 100)
            ..discardUnsent(keep: 5)
            ..write('text');
          await res.close();
        });
        expect((rs.statusCode, rs.body), (200, 'kept text'));
      });

      test('cannot take back what was sent', () async {
        var rs = await run((res) async {
          res.write('sent');
          expect(res.unsentLength, 0);
          res.discardUnsent();
          await res.close();
        });
        expect(rs.body, 'sent');
      });

      test('leaves a closed response as it is', () async {
        var rs = await run((res) async {
          res
            ..useBuffer()
            ..write('done');
          await res.close();
          res.discardUnsent();
        });
        expect(rs.body, 'done');
      });

      for (var isSlow in [false, true]) {
        Future<void> finalized() =>
            Future.delayed(Duration(milliseconds: isSlow ? 30 : 0));

        group('with ${isSlow ? 'slow' : 'fast'} finalizers', () {
          test('reopens a response whose close waits for them', () async {
            var rs = await run((res) {
              res
                ..write('secret')
                ..close()
                ..discardUnsent(reopen: true);
              throw AngelHttpException.forbidden();
            }, finalized: finalized);
            expect(rs.statusCode, 403);
            expect((json.decode(rs.body) as Map)['status_code'], 403);
          });

          test('keeps what it is told to when it reopens one', () async {
            var rs = await run((res) async {
              res
                ..write('kept ')
                ..write('secret');
              var closing = res.close();
              res
                ..discardUnsent(keep: 5, reopen: true)
                ..statusCode = 201;
              await closing;
              res.write('text');
              await res.close();
            }, finalized: finalized);
            expect((rs.statusCode, rs.body), (201, 'kept text'));
          });

          test('drops a stream that waits for them', () async {
            var isCanceled = Completer<void>();
            var source = StreamController<List<int>>(
              onCancel: isCanceled.complete,
            )..add(utf8.encode('secret'));
            var rs = await run((res) {
              unawaited(res.addStream(source.stream));
              res.discardUnsent(reopen: true);
              throw AngelHttpException.forbidden();
            }, finalized: finalized);
            expect(rs.statusCode, 403);
            expect(rs.body, isNot(contains('secret')));
            await isCanceled.future.timeout(const Duration(seconds: 5));
          });
        });
      }

      test('in a finalizer leaves the response to be closed', () async {
        app.responseFinalizers.add((req, res) async {
          await Future<void>.delayed(Duration.zero);
          res.discardUnsent();
        });
        var rs = await run((res) => res.write('secret'));
        expect((rs.statusCode, rs.body), (200, ''));
      });

      test('takes only a keep that is not negative', () async {
        late Object? error;
        await run((res) async {
          try {
            res.discardUnsent(keep: -1);
          } catch (e) {
            error = e;
          }
          await res.close();
        });
        expect(error, isA<RangeError>());
      });
    });
  }
}
