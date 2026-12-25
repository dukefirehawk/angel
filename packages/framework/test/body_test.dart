import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_mock_request/angel3_mock_request.dart';
import 'package:test/test.dart';

void main() {
  var app = Angel();
  var http = AngelHttp(app);

  Future<RequestContext> request({
    bool asJson = true,
    bool parse = true,
    Map<String, dynamic>? bodyFields,
    List? bodyList,
  }) async {
    var rq = MockHttpRequest(
      'POST',
      Uri(path: '/'),
      persistentConnection: false,
    );

    if (bodyFields != null) {
      if (asJson) {
        rq
          ..headers.contentType = ContentType('application', 'json')
          ..write(json.encode(bodyFields));
      } else {
        var b = StringBuffer();
        var i = 0;
        for (var entry in bodyFields.entries) {
          if (i++ > 0) b.write('&');
          b.write(entry.key);
          b.write('=');
          b.write(Uri.encodeComponent(entry.value.toString()));
        }

        rq
          ..headers.contentType = ContentType(
            'application',
            'x-www-form-urlencoded',
          )
          ..write(json.encode(b.toString()));
      }
    } else if (bodyList != null) {
      rq
        ..headers.contentType = ContentType('application', 'json')
        ..write(json.encode(bodyList));
    }

    await rq.close();
    var req = await http.createRequestContext(rq, rq.response);
    if (parse) await req.parseBody();
    return req;
  }

  test('parses json maps', () async {
    var req = await request(bodyFields: {'hello': 'world'});
    expect(req.bodyAsObject, TypeMatcher<Map<String, dynamic>>());
    expect(req.bodyAsMap, {'hello': 'world'});
  });

  test('parses json lists', () async {
    var req = await request(bodyList: ['foo', 'bar']);
    expect(req.bodyAsObject, TypeMatcher<List>());
    expect(req.bodyAsList, ['foo', 'bar']);
  });

  test('parses empty json lists', () async {
    var req = await request(bodyList: []);
    expect(req.bodyAsList, isEmpty);
  });

  test('bodyAsList throws when body is not a list', () async {
    var req = await request(bodyFields: {'hello': 'world'});
    expect(() => req.bodyAsList, throwsStateError);
  });

  test('deserializeBody', () async {
    var req = await request(
      asJson: true,
      bodyFields: {'text': 'Hey', 'complete': false},
    );
    var todo = await req.deserializeBody(Todo.fromMap);
    expect(todo.text, 'Hey');
    expect(todo.completed, false);
  });

  test('decodeBody', () async {
    var req = await request(
      asJson: true,
      bodyFields: {'text': 'Hey', 'complete': false},
    );
    var todo = await req.decodeBody(TodoCodec());
    expect(todo.text, 'Hey');
    expect(todo.completed, false);
  });

  Future<RequestContext> rawRequest(String contentType, String body) async {
    var rq = MockHttpRequest('POST', Uri(path: '/'))
      ..headers.set('content-type', contentType)
      ..write(body);
    await rq.close();
    return http.createRequestContext(rq, rq.response);
  }

  test('a parseBody call made during another waits for it', () async {
    var req = await request(parse: false, bodyFields: {'a': 1});
    var first = req.parseBody();
    await req.parseBody();
    expect(req.bodyAsMap, {'a': 1});
    await first;
  });

  test('a failed parse fails later parseBody calls too', () async {
    var req = await rawRequest('application/json', '{bad');
    await expectLater(req.parseBody(), throwsFormatException);
    await expectLater(req.parseBody(), throwsFormatException);
    expect(req.hasParsedBody, isFalse);
  });

  test('a body that does not parse fails as a 400, which is a '
      'FormatException too', () async {
    var req = await rawRequest('application/json', '{bad');
    var matcher = throwsA(
      isA<AngelHttpException>()
          .having((e) => e.statusCode, 'statusCode', 400)
          .having((e) => e, 'error', isFormatException),
    );
    await expectLater(req.parseBody(), matcher);
    await expectLater(req.parseBody(), matcher);
  });

  test('a query that cannot be decoded fails as a 400, which is a '
      'FormatException too', () async {
    var rq = MockHttpRequest('GET', Uri.parse('/?x=%C3'));
    await rq.close();
    var req = await http.createRequestContext(rq, rq.response);
    expect(
      () => req.queryParameters,
      throwsA(
        isA<FormatException>().having(
          (e) => (e as AngelHttpException).statusCode,
          'statusCode',
          400,
        ),
      ),
    );
  });

  test('uploads with a text Content-Type are files', () async {
    var req = await rawRequest(
      'multipart/form-data; boundary=XYZ',
      '--XYZ\r\n'
          'Content-Disposition: form-data; name="file"; filename="data.csv"\r\n'
          'Content-Type: text/csv\r\n\r\n'
          'a,b\r\n'
          '--XYZ\r\n'
          'Content-Disposition: form-data; name="field"\r\n\r\n'
          'value\r\n'
          '--XYZ--\r\n',
    );
    await req.parseBody();
    expect(req.bodyAsMap, {'field': 'value'});
    var file = req.uploadedFiles!.single;
    expect(file.filename, 'data.csv');
    expect(file.contentType.mimeType, 'text/csv');
    expect(utf8.decode(await file.readAsBytes()), 'a,b');
  });

  test('throws when body has not been parsed', () async {
    var req = await request(parse: false);
    expect(() => req.bodyAsObject, throwsStateError);
    expect(() => req.bodyAsMap, throwsStateError);
    expect(() => req.bodyAsList, throwsStateError);
    expect(() => req.bodyFieldsAll, throwsStateError);
  });

  group('bodyFieldsAll', () {
    test('keeps every value of a urlencoded field, in order', () async {
      var req = await rawRequest(
        'application/x-www-form-urlencoded',
        'a=1&b=x+y&a=2&flag&=skipped&&a=%33',
      );
      await req.parseBody();
      expect(req.bodyFieldsAll, {
        'a': ['1', '2', '3'],
        'b': ['x y'],
        'flag': [''],
      });
      // bodyAsMap is as before: the last value of each.
      expect(req.bodyAsMap, {'a': '3', 'b': 'x y', 'flag': ''});
      expect(
        req.bodyAsMap,
        Uri.splitQueryString('a=1&b=x+y&a=2&flag&=skipped&&a=%33'),
      );
      expect(() => req.bodyFieldsAll['a']!.add('4'), throwsUnsupportedError);
      expect(() => req.bodyFieldsAll['c'] = [], throwsUnsupportedError);
    });

    test('keeps every value of a multipart text field, not files', () async {
      var req = await rawRequest(
        'multipart/form-data; boundary=XYZ',
        '--XYZ\r\n'
            'Content-Disposition: form-data; name="tag"\r\n\r\n'
            'one\r\n'
            '--XYZ\r\n'
            'Content-Disposition: form-data; name="file"; filename="f.txt"\r\n'
            'Content-Type: text/plain\r\n\r\n'
            'data\r\n'
            '--XYZ\r\n'
            'Content-Disposition: form-data; name="tag"\r\n\r\n'
            'two\r\n'
            '--XYZ--\r\n',
      );
      await req.parseBody();
      expect(req.bodyFieldsAll, {
        'tag': ['one', 'two'],
      });
      expect(req.bodyAsMap, {'tag': 'two'});
    });

    test('is empty of a JSON body, or of a failed parse', () async {
      var req = await request(bodyFields: {'a': 1});
      expect(req.bodyFieldsAll, isEmpty);
      var bad = await rawRequest(
        'application/x-www-form-urlencoded',
        'a=1&a=%zz',
      );
      await expectLater(bad.parseBody(), throwsA(isA<AngelHttpException>()));
      expect(bad.bodyFieldsAll, isEmpty);
    });
  });

  test('can set body object exactly once', () async {
    var req = await request(parse: false);
    req.bodyAsObject = 23;
    expect(req.bodyAsObject, 23);
    expect(() => req.bodyAsObject = {45.6: '34'}, throwsStateError);
  });

  test('can set body map exactly once', () async {
    var req = await request(parse: false);
    req.bodyAsMap = {'hey': 'yes'};
    expect(req.bodyAsMap, {'hey': 'yes'});
    expect(() => req.bodyAsMap = {'hm': 'ok'}, throwsStateError);
  });

  test('can set body list exactly once', () async {
    var req = await request(parse: false);
    req.bodyAsList = [
      {'hey': 'yes'},
    ];
    expect(req.bodyAsList, [
      {'hey': 'yes'},
    ]);
    expect(
      () => req.bodyAsList = [
        {'hm': 'ok'},
      ],
      throwsStateError,
    );
  });

  test('a malformed form body is a 400', () async {
    var req = await rawRequest('application/x-www-form-urlencoded', 'a=%zz');
    await expectLater(
      req.parseBody(),
      throwsA(
        isA<AngelHttpException>().having((e) => e.statusCode, 'status', 400),
      ),
    );
  });

  for (var (name, body) in [
    (
      'a malformed Content-Disposition',
      '--XYZ\r\n'
          'Content-Disposition: form-data; name="a\r\n\r\n'
          'value\r\n'
          '--XYZ--\r\n',
    ),
    (
      'a body cut off before its closing boundary',
      '--XYZ\r\n'
          'Content-Disposition: form-data; name="a"\r\n\r\n'
          'value',
    ),
    ('a part header of no colon', '--XYZ\r\nfoo\r\n\r\nvalue\r\n--XYZ--\r\n'),
    ('a part header cut off', '--XYZ\r\nfoo\r\n'),
    ('a malformed boundary', '--XYZfoo\r\n'),
    (
      'a malformed header of a later part',
      '--XYZ\r\n'
          'Content-Disposition: form-data; name="a"\r\n\r\n'
          'value\r\n'
          '--XYZ\r\nfoo\r\n\r\nvalue\r\n--XYZ--\r\n',
    ),
  ]) {
    test('a multipart body with $name is a 400', () async {
      var req = await rawRequest('multipart/form-data; boundary=XYZ', body);
      await expectLater(
        req.parseBody(),
        throwsA(
          isA<AngelHttpException>().having((e) => e.statusCode, 'status', 400),
        ),
      );
    });
  }

  test(
    'multipart fields that fail to decode leave no error unhandled',
    () async {
      List<int> field(String name) => [
        ...utf8.encode(
          '--XYZ\r\nContent-Disposition: form-data; name="$name"\r\n\r\n',
        ),
        0xff, 0xfe, // Not UTF-8.
        ...utf8.encode('\r\n'),
      ];
      var rq = MockHttpRequest('POST', Uri(path: '/'))
        ..headers.set('content-type', 'multipart/form-data; boundary=XYZ')
        ..add([...field('a'), ...field('b'), ...utf8.encode('--XYZ--\r\n')]);
      await rq.close();
      var req = await http.createRequestContext(rq, rq.response);
      // The first failure ends parsing; the second must not escape as an
      // uncaught error, which would fail this test.
      await expectLater(req.parseBody(), throwsA(anything));
      await pumpEventQueue();
    },
  );

  test('a file part with a malformed Content-Type is still a file', () async {
    var req = await rawRequest(
      'multipart/form-data; boundary=XYZ',
      '--XYZ\r\n'
          'Content-Disposition: form-data; name="f"; filename="a.bin"\r\n'
          'Content-Type: application/x; foo="unterminated\r\n\r\n'
          'data\r\n'
          '--XYZ--\r\n',
    );
    await req.parseBody();
    expect(req.uploadedFiles, hasLength(1));
    expect(await req.uploadedFiles!.single.readAsBytes(), utf8.encode('data'));
  });

  test('a multipart part without Content-Disposition is a 400', () async {
    var req = await rawRequest(
      'multipart/form-data; boundary=XYZ',
      '--XYZ\r\n'
          'Content-Type: text/plain\r\n\r\n'
          'value\r\n'
          '--XYZ--\r\n',
    );
    await expectLater(
      req.parseBody(),
      throwsA(
        isA<AngelHttpException>().having((e) => e.statusCode, 'status', 400),
      ),
    );
  });

  // RFC 7578, section 4.2: the disposition of each part is form-data.
  for (var (name, disposition) in [
    ('an attachment of a file', 'attachment; name="f"; filename="a.bin"'),
    ('an inline file', 'inline; name="f"; filename="a.bin"'),
    ('an attachment of no filename', 'attachment; name="f"'),
    ('an inline part of no filename', 'inline; name="f"'),
    ('an attachment of no name', 'attachment'),
    ('a disposition that starts as form-data', 'form-data-x; name="f"'),
  ]) {
    for (var isLater in [false, true]) {
      test('a multipart body with $name is a 400'
          '${isLater ? ', also after a valid part' : ''}', () async {
        var req = await rawRequest(
          'multipart/form-data; boundary=XYZ',
          '${isLater ? '--XYZ\r\n'
                        'Content-Disposition: form-data; name="a"\r\n\r\n'
                        'value\r\n' : ''}'
              '--XYZ\r\n'
              'Content-Disposition: $disposition\r\n\r\n'
              'data\r\n'
              '--XYZ--\r\n',
        );
        await expectLater(
          req.parseBody(),
          throwsA(
            isA<AngelHttpException>()
                .having((e) => e.statusCode, 'status', 400)
                .having(
                  (e) => e.message,
                  'message',
                  startsWith('Invalid multipart body: '),
                ),
          ),
        );
      });
    }
  }

  test('the case of a form-data disposition does not matter', () async {
    var req = await rawRequest(
      'multipart/form-data; boundary=XYZ',
      '--XYZ\r\n'
          'Content-Disposition: FORM-DATA; name="a"\r\n\r\n'
          'value\r\n'
          '--XYZ\r\n'
          'Content-Disposition: Form-Data; name="f"; filename="a.bin"\r\n\r\n'
          'data\r\n'
          '--XYZ--\r\n',
    );
    await req.parseBody();
    expect(req.bodyAsMap, {'a': 'value'});
    expect(req.uploadedFiles!.single.filename, 'a.bin');
    expect(await req.uploadedFiles!.single.readAsBytes(), utf8.encode('data'));
  });

  // RFC 7578, section 4.2: each part has a name.
  for (var (name, headers) in [
    ('a field', 'Content-Disposition: form-data'),
    ('a file', 'Content-Disposition: form-data; filename="a.bin"'),
    (
      'a binary part of no filename',
      'Content-Disposition: form-data\r\n'
          'Content-Type: application/octet-stream',
    ),
    ('a part whose name has no value', 'Content-Disposition: form-data; name'),
  ]) {
    for (var isLater in [false, true]) {
      test('a multipart body with a nameless part is a 400: $name'
          '${isLater ? ', also after a valid part' : ''}', () async {
        var valid =
            '--XYZ\r\n'
            'Content-Disposition: form-data; name="a"\r\n\r\n'
            'value\r\n';
        var req = await rawRequest(
          'multipart/form-data; boundary=XYZ',
          '${isLater ? valid : ''}--XYZ\r\n$headers\r\n\r\ndata\r\n--XYZ--\r\n',
        );
        await expectLater(
          req.parseBody(),
          throwsA(
            isA<AngelHttpException>()
                .having((e) => e.statusCode, 'status', 400)
                .having(
                  (e) => e.message,
                  'message',
                  startsWith('Invalid multipart body: '),
                ),
          ),
        );
      });
    }
  }

  // As a browser sends for FormData.append('', ...): there is a name.
  test('a multipart part of an empty name is not a 400', () async {
    var req = await rawRequest(
      'multipart/form-data; boundary=XYZ',
      '--XYZ\r\n'
          'Content-Disposition: form-data; name=""\r\n\r\n'
          'value\r\n'
          '--XYZ\r\n'
          'Content-Disposition: form-data; name=""; filename="a.bin"\r\n\r\n'
          'data\r\n'
          '--XYZ--\r\n',
    );
    await req.parseBody();
    expect(req.bodyAsMap, {'': 'value'});
    expect(req.uploadedFiles!.single.name, '');
  });
}

class Todo {
  String? text;
  bool? completed;

  Todo({this.text, this.completed});

  static Todo fromMap(Map? m) =>
      Todo(text: m!['text'] as String?, completed: m['complete'] as bool?);
}

class TodoCodec extends Codec<Todo, Map?> {
  @override
  Converter<Map, Todo> get decoder => TodoDecoder();

  @override
  Converter<Todo, Map> get encoder => throw UnsupportedError('no encoder');
}

class TodoDecoder extends Converter<Map, Todo> {
  @override
  Todo convert(Map input) => Todo.fromMap(input);
}
