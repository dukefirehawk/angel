import 'dart:convert';

import 'package:angel3_container_mirrors/angel3_container_mirrors.dart';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_mock_request/angel3_mock_request.dart';
import 'package:test/test.dart';

/// Writes [name] to the response, so a test sees which handlers ran, in
/// which order.
class Trace extends HandlerAnnotation {
  final String name;
  const Trace(this.name);

  @override
  RequestHandler get handler => (req, res) {
    res.write('$name,');
    return true;
  };
}

/// Stops the request, as a check that refuses it would.
class Refuse extends HandlerAnnotation {
  const Refuse();

  @override
  RequestHandler get handler =>
      (req, res) => throw AngelHttpException.forbidden();
}

bool exposed(RequestContext req, ResponseContext res) {
  res.write('class-expose,');
  return true;
}

bool methodExposed(RequestContext req, ResponseContext res) {
  res.write('method-expose,');
  return true;
}

@Expose('/traced', middleware: [exposed])
@Trace('class')
class TracedController extends Controller {
  TracedController() {
    middleware.add((req, res) {
      res.write('field,');
      return true;
    });
  }

  @Expose('/both', middleware: [methodExposed])
  @Trace('method')
  @Trace('method2')
  String both() => 'done';

  @Expose('/plain')
  String plain() => 'done';

  @Expose('/raw')
  @Trace('raw')
  void raw(RequestContext req, ResponseContext res) => res.write('done');
}

/// Without handlers that write first: a handler that throws once the
/// response has a body leaves the request unfinished, apart from this test.
@Expose('/guarded')
class GuardedController extends Controller {
  @Expose('/refused')
  @Refuse()
  String refused() => 'done';

  @Expose('/open')
  String open() => 'open';
}

/// Refuses every route, of its methods and of [configureRoutes].
@Expose('/locked')
@Refuse()
class LockedController extends Controller {
  @override
  void configureRoutes(Routable routable) {
    routable.get('/manual', (req, res) => 'manual');
  }

  @Expose('/method')
  String method() => 'method';
}

/// Traces the routes of [configureRoutes], before those of its methods.
@Expose('/configured')
@Trace('class')
class ConfiguredController extends Controller {
  @override
  void configureRoutes(Routable routable) {
    routable.get('/manual', (req, res) => 'manual');
  }

  @Expose('/method')
  String method() => 'method';
}

@Trace('base')
abstract class BaseController extends Controller {}

@Refuse()
abstract class RefusingBaseController extends Controller {}

/// Has the annotations of its superclass, before its own, once.
@Expose('/child')
@Trace('base')
@Trace('child')
class ChildController extends BaseController {
  @Expose('/method')
  String method() => 'method';
}

@Expose('/refused-child')
class RefusedChildController extends RefusingBaseController {
  @Expose('/method')
  String method() => 'method';
}

void main() {
  late Angel app;

  setUp(() async {
    app = Angel(reflector: MirrorsReflector());
    await app.mountController<TracedController>();
    await app.mountController<GuardedController>();
    await app.mountController<LockedController>();
    await app.mountController<ConfiguredController>();
    await app.mountController<ChildController>();
    await app.mountController<RefusedChildController>();
  });

  Future<(int, String)> get(String path) async {
    var rq = MockHttpRequest('GET', Uri(path: path));
    await AngelHttp(app).handleRequest(rq);
    var body = await utf8.decoder.bind(rq.response).join();
    return (rq.response.statusCode, body);
  }

  test('runs the class\'s and the method\'s annotations, in order', () async {
    var (status, body) = await get('/traced/both');
    expect(status, 200);
    expect(
      body,
      'class-expose,class,field,method-expose,method,method2,"done"',
    );
  });

  test('a method without annotations has its class\'s', () async {
    var (_, body) = await get('/traced/plain');
    expect(body, 'class-expose,class,field,"done"');
  });

  test('an annotation that throws stops the request', () async {
    var (status, body) = await get('/guarded/refused');
    expect(status, 403);
    expect(body, isNot(contains('done')));
    expect((await get('/guarded/open')).$2, '"open"');
  });

  test('applies to a method that takes the request and response', () async {
    var (_, body) = await get('/traced/raw');
    expect(body, 'class-expose,class,field,raw,done');
  });

  group('of a class', () {
    test('guards the routes of configureRoutes', () async {
      expect((await get('/locked/manual')).$1, 403);
      expect((await get('/locked/method')).$1, 403);
    });

    test('runs before the handlers of configureRoutes', () async {
      expect(await get('/configured/manual'), (200, 'class,"manual"'));
      expect(await get('/configured/method'), (200, 'class,"method"'));
    });

    test('of a superclass applies, before the class\'s, once', () async {
      expect(await get('/child/method'), (200, 'base,child,"method"'));
      expect((await get('/refused-child/method')).$1, 403);
    });
  });
}
