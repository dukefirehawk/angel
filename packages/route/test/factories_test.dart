import 'package:angel3_route/angel3_route.dart';
import 'package:test/test.dart';

/// A chained router that records the paths mounted on it.
class _RecordingChain extends ChainedRouter<String> {
  final List<String> mounts;

  _RecordingChain(this.mounts, super.root, super.middleware);

  @override
  SymlinkRoute<String> mount(String path, Router<String> router) {
    mounts.add('chain $path');
    return super.mount(path, router);
  }
}

/// A router that makes chains and groups of its own.
class _Recording extends Router<String> {
  final List<String> mounts;

  _Recording(this.mounts);

  @override
  ChainedRouter<String> createChain(Iterable<String> middleware) =>
      _RecordingChain(mounts, this, middleware);

  @override
  Router<String> createGroup() => _RecordingGroup(mounts);
}

/// A group router that records the paths mounted on it.
class _RecordingGroup extends _Recording {
  _RecordingGroup(super.mounts);

  @override
  SymlinkRoute<String> mount(String path, Router<String> router) {
    mounts.add('group $path');
    return super.mount(path, router);
  }
}

void main() {
  test('chain, group and their chains and groups use the factories', () {
    var mounts = <String>[];
    var router = _Recording(mounts);
    router.chain(['a']).mount('/one', Router());
    router.chain(['a']).chain(['b']).mount('/two', Router());
    router.chain(['a']).group('/g', (r) => r.mount('/three', Router()));
    router.group('/v1', (r) {
      r.mount('/four', Router());
      r.chain(['c']).mount('/five', Router());
    });
    expect(
      mounts,
      containsAll([
        'chain /one',
        'chain /two',
        'chain /three',
        'group /four',
        'chain /five',
      ]),
    );
  });

  test('a made chain keeps the middleware of the chains before it', () {
    var router = _Recording([]);
    router.chain(['a']).chain(['b']).get('/x', 'h');
    var result = router.resolveAbsolute('/x').first;
    expect(result.handlers, ['a', 'b', 'h']);
  });
}
