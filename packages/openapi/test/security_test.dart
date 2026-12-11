import 'package:angel3_auth/angel3_auth.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_openapi/angel3_openapi.dart';
import 'package:test/test.dart';

/// A scheme of an API key, of a middleware of its own.
const apiKey = SecurityScheme('apiKey', {
  'type': 'apiKey',
  'in': 'header',
  'name': 'X-API-Key',
});

void main() {
  late OpenApi openApi;
  late Angel app;

  Map<String, dynamic> document() => openApi.documentOf(app);

  Map operationOf(String method, String path) =>
      ((document()['paths'] as Map)[path] as Map)[method] as Map;

  setUp(() {
    openApi = OpenApi(title: 'T');
    app = Angel();
  });

  test('a route of requireAuthentication needs a bearer JWT, or a 401', () {
    app.get(
      '/me',
      (req, res) => {},
      middleware: [requireAuthentication<Map>()],
    );
    app.get('/public', (req, res) => {});
    var me = operationOf('get', '/me');
    expect(me['security'], [
      {'bearer': <String>[]},
    ]);
    expect((me['responses'] as Map).keys, ['200', '401']);
    expect(
      ((document()['components'] as Map)['securitySchemes'] as Map)['bearer'],
      SecurityScheme.bearer.definition,
    );
    expect(operationOf('get', '/public'), isNot(contains('security')));
  });

  test('of a handler of chain, as the README of angel3_auth protects one', () {
    app.get(
      '/me',
      chain([requireAuthentication<Map>(), (req, res) => <String, String>{}]),
    );
    expect(operationOf('get', '/me')['security'], [
      {'bearer': <String>[]},
    ]);
  });

  test('of forceBasicAuth, a bearer JWT or Basic, or a 401', () {
    app.chain([forceBasicAuth<Map>()]).get('/admin', (req, res) => {});
    var admin = operationOf('get', '/admin');
    expect(admin['security'], [
      {'bearer': <String>[]},
      {'basic': <String>[]},
    ]);
    expect((admin['responses'] as Map).keys, ['200', '401']);
    expect(((document()['components'] as Map)['securitySchemes'] as Map).keys, {
      'bearer',
      'basic',
    });
  });

  test('of the services of an app chained behind it', () {
    var api = Angel()..use('/todos', MapService());
    app.chain([requireAuthentication<Map>()]).mount('/api', api);
    app.use('/open', MapService());
    for (var (method, path) in [
      ('get', '/api/todos'),
      ('post', '/api/todos'),
      ('get', '/api/todos/{id}'),
      ('delete', '/api/todos/{id}'),
    ]) {
      var operation = operationOf(method, path);
      expect(operation['security'], [
        {'bearer': <String>[]},
      ], reason: '$method $path');
      expect(operation['responses'] as Map, contains('401'));
      // Documented as the service's operation.
      expect(operation['tags'], ['api/todos']);
    }
    expect(operationOf('get', '/open'), isNot(contains('security')));
  });

  test('of every requirement of its handlers, one scheme of each', () {
    var key = SecurityRequirement([apiKey])
        .tag((RequestContext req, ResponseContext res) => true);
    app.get(
      '/both',
      (req, res) => {},
      middleware: [forceBasicAuth<Map>(), key],
    );
    expect(operationOf('get', '/both')['security'], [
      {'bearer': <String>[], 'apiKey': <String>[]},
      {'basic': <String>[], 'apiKey': <String>[]},
    ]);
  });

  test('an operation described with its own security keeps it', () {
    app.get(
      '/me',
      (req, res) => {},
      middleware: [requireAuthentication<Map>()],
    );
    openApi.describe(
      'GET',
      '/me',
      OpenApiOperation(
        extra: {
          'security': [
            {'oauth': <String>[]},
          ],
        },
      ),
    );
    expect(operationOf('get', '/me')['security'], [
      {'oauth': <String>[]},
    ]);
  });

  test('the security schemes of extra join those of the handlers', () {
    openApi = OpenApi(
      title: 'T',
      schemas: {
        'User': {'type': 'object'},
      },
      extra: {
        'components': {
          'securitySchemes': {
            'oauth': {'type': 'oauth2', 'flows': <String, dynamic>{}},
          },
        },
      },
    );
    app.get(
      '/me',
      (req, res) => {},
      middleware: [requireAuthentication<Map>()],
    );
    var components = document()['components'] as Map;
    expect((components['securitySchemes'] as Map).keys, {'bearer', 'oauth'});
    expect(components['schemas'], contains('User'));
  });

  group('roles', () {
    RequestHandler tagged(SecurityRequirement requirement) =>
        requirement.tag((RequestContext req, ResponseContext res) => true);

    const bearer = [SecurityScheme.bearer];

    test('of one role, listed by scheme, with a 401 and a 403', () {
      app.get(
        '/admin',
        (req, res) => {},
        middleware: [
          tagged(
            const SecurityRequirement(
              bearer,
              roles: [
                ['admin'],
              ],
              forbiddenStatus: 403,
            ),
          ),
        ],
      );
      var admin = operationOf('get', '/admin');
      expect(admin['security'], [
        {
          'bearer': ['admin'],
        },
      ]);
      expect((admin['responses'] as Map).keys, ['200', '401', '403']);
    });

    test('of an empty list of roles, as of none', () {
      app.get(
        '/open',
        (req, res) => {},
        middleware: [tagged(const SecurityRequirement(bearer, roles: []))],
      );
      app.get(
        '/default',
        (req, res) => {},
        middleware: [tagged(const SecurityRequirement(bearer))],
      );
      expect(operationOf('get', '/open')['security'], [
        {'bearer': <String>[]},
      ]);
      expect(
        operationOf('get', '/open')['security'],
        operationOf('get', '/default')['security'],
      );
    });

    test('of any of several roles, one alternative each', () {
      app.get(
        '/reports',
        (req, res) => {},
        middleware: [
          tagged(
            const SecurityRequirement(
              bearer,
              roles: [
                ['analyst'],
                ['admin'],
              ],
              forbiddenStatus: 403,
            ),
          ),
        ],
      );
      expect(operationOf('get', '/reports')['security'], [
        {
          'bearer': ['analyst'],
        },
        {
          'bearer': ['admin'],
        },
      ]);
    });

    test('of two requirements of one scheme, joined', () {
      app.get(
        '/both',
        (req, res) => {},
        middleware: [
          tagged(
            const SecurityRequirement(
              bearer,
              roles: [
                ['editor'],
              ],
            ),
          ),
          tagged(
            const SecurityRequirement(
              bearer,
              roles: [
                ['a'],
                ['b'],
              ],
            ),
          ),
        ],
      );
      expect(operationOf('get', '/both')['security'], [
        {
          'bearer': ['editor', 'a'],
        },
        {
          'bearer': ['editor', 'b'],
        },
      ]);
    });

    test('a requirement without roles adds none', () {
      app.get(
        '/mixed',
        (req, res) => {},
        middleware: [
          tagged(const SecurityRequirement(bearer)),
          tagged(
            const SecurityRequirement(
              bearer,
              roles: [
                ['admin'],
              ],
            ),
          ),
        ],
      );
      expect(operationOf('get', '/mixed')['security'], [
        {
          'bearer': ['admin'],
        },
      ]);
    });

    test('a description is added to the operation\'s', () {
      app.get(
        '/night',
        (req, res) => {},
        middleware: [
          tagged(
            const SecurityRequirement(
              bearer,
              forbiddenStatus: 403,
              description: 'outside office hours',
            ),
          ),
        ],
      );
      var night = operationOf('get', '/night');
      expect(night['description'], 'Requires: outside office hours.');
      expect(night['security'], [
        {'bearer': <String>[]},
      ]);
    });
  });

  test('of angel3_auth\'s role checks', () {
    app.get(
      '/reports',
      (req, res) => {},
      middleware: [
        requireAnyRole(['analyst', 'admin']),
      ],
    );
    var reports = operationOf('get', '/reports');
    expect(reports['security'], [
      {
        'bearer': ['analyst'],
      },
      {
        'bearer': ['admin'],
      },
    ]);
    expect((reports['responses'] as Map).keys, ['200', '401', '403']);
  });
}
