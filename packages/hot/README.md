# Angel3 Hot Reloader

![Pub Version (including pre-releases)](https://img.shields.io/pub/v/angel3_hot?include_prereleases)
[![Null Safety](https://img.shields.io/badge/null-safety-brightgreen)](https://dart.dev/null-safety)
[![Discord](https://img.shields.io/discord/1060322353214660698)](https://discord.gg/3X6bxTUdCM)
[![License](https://img.shields.io/github/license/dart-backend/angel)](https://github.com/dart-backend/angel/tree/master/packages/hot/LICENSE)

![Screenshot of terminal](screenshots/angel3-screenshot.png)

Supports *hot reloading* of Angel3 servers on file changes. This is faster and more reliable than merely reactively restarting a `Process`. This package only works with the [Angel3 framework](https://pub.dev/packages/angel3_framework).

**Not recommended to use in production, unless you are specifically intending for a "hot code push" in production.**

## Installation

In your `pubspec.yaml`:

```yaml
dependencies:
  angel3_framework: ^10.0.0
  angel3_hot: ^10.0.0
```

## Usage

This package is dependent on the Dart VM service, so you *must* run Dart with the `--observe` (or `--enable-vm-service`) argument. Usage is fairly simple. Pass a function that creates an `Angel` server, along with a collection of paths to watch, to the `HotReloader` constructor. The recommended pattern is to only use hot-reloading in your application entry point. Create your `Angel` instance within a separate function, conventionally named `createServer`.

You can watch:

* Files
* Directories
* Globs
* URI's
* `package:` URI's
  
```dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_hot/angel3_hot.dart';
import 'package:logging/logging.dart';
import 'src/foo.dart';

main() async {
  var hot = HotReloader(createServer, [
    Directory('src'),
    'main.dart',
    Uri.parse('package:angel3_hot/angel3_hot.dart')
  ]);
  await hot.startServer('127.0.0.1', 3000);
}

Future<Angel> createServer() async {
  var app = Angel()..serializer = json.encode;

  // Edit this line, and then refresh the page in your browser!
  app.get('/', (req, res) => {'hello': 'hot world!'});
  app.get('/foo', (req, res) => Foo(bar: 'baz'));

  app.fallback((req, res) => throw AngelHttpException.notFound());

  app.encoders.addAll({
    'gzip': gzip.encoder,
    'deflate': zlib.encoder,
  });

  // Detached: each app's own, whose listener the reloader clears when it
  // closes the app. A listener added here to a shared logger, as
  // Logger('angel'), would be added again on every reload.
  app.logger = Logger.detached('angel')
    ..onRecord.listen((rec) {
      print(rec);
      if (rec.error != null) {
        print(rec.error);
        print(rec.stackTrace);
      }
    });

  return app;
}
```

## HTTPS

Pass a `SecurityContext` to serve over HTTPS (HTTP/1.1); the app made by `createServer` is unchanged:

```dart
var hot = HotReloader(
  createServer,
  [Directory('lib')],
  securityContext: SecurityContext()
    ..useCertificateChain('dev.pem')
    ..usePrivateKey('dev.key', password: 'dartdart'),
);
await hot.startServer('127.0.0.1', 8443);
```

For a certificate your browser trusts, use e.g. `mkcert localhost 127.0.0.1`. With `requestClientCertificate: true`, clients are asked for a certificate, which handlers read from `HttpRequest.certificate`. Plain HTTP is then not served on that port, and HTTP/2 is not supported.

## How a reload works

* Changes are gathered for `debounce` (default 200 ms), and trigger one reload; reloads run one at a time, and changes during one trigger one more after it.
* The VM's sources are reloaded (with the VM service, and `hotReload: true`), then `createServer` makes a new server. Requests that come meanwhile wait for it, for at most `timeout`. Once it serves, the old one is closed: its WebSockets, then, once the requests it is answering are done (or after `shutdownGracePeriod`, default 10 s), its shutdown hooks, all at once, and its app. The WebSockets and the hooks are given at most `shutdownGracePeriod` each too; any not done by then are warned of and left to finish, and the old app may then stay open beside the new ones. A hook that fails is logged, and the others and the app's close still run.
* If `createServer` throws, or the reload fails, the error is logged, and the last good server goes on serving; the next change tries again. An app whose startup hooks fail is closed, with its shutdown hooks.
* Without the VM service, a change makes the server again, of the code already loaded, as for files it reads (templates, configuration).
* Paths that are relative, and relative `Glob`s, are of the current working directory; an absolute `Glob` is of its own directory. A `Glob` also matches files created after the start. A `Uri` path must be of a file or a package.
* `reload()` reloads on demand, of the VM's sources too when the reloader hot reloads (pass `hot: false` to only make the server again). It returns once the new server serves; the old one closes after, once the requests it is answering are done, or at the next reload, whichever comes first. One called during a reload, or during `startServer`, returns once the reload after it has run; one before `startServer` does nothing. `close()` answers the requests waiting for a reload with `503`, stops watching, closes the server and the app, and gives the terminal back. It closes the current app as a reload closes an old one, so it may take up to three times `shutdownGracePeriod` (WebSockets, requests, hooks): 30 s by default. Pressing "q" waits for it too.
* A `Glob` watches only the directory of its leading segments without wildcards (`lib` of `lib/**.dart`).

## Customising Response Header

The following code snippet removes `X-FRAME-OPTIONS` and adds `X-XSRF-TOKEN` to the response header.

```dart
import 'dart:io';
import 'package:angel3_hot/angel3_hot.dart';
import 'server.dart';

void main() async {
  var hot = HotReloader(createServer, [
    Directory('src'),
    'server.dart',
    // Also allowed: Platform.script,
    Uri.parse('package:angel3_hot/angel3_hot.dart')
  ]);
  var http = await hot.startServer('127.0.0.1', 3000);

  // Remove 'X-FRAME-OPTIONS'
  http.defaultResponseHeaders.remove('X-FRAME-OPTIONS', 'SAMEORIGIN');

  // Add 'X-XSRF-TOKEN'
  http.defaultResponseHeaders.add('X-XSRF-TOKEN',
      'a591a6d40bf420404a011733cfb7b190d62c65bf0bcda32b57b277d9ad9f146e');
}
```

## Migrating from 9.x to 10.0.0

The breaking changes of each release are listed in the [CHANGELOG](CHANGELOG.md). Those of 10.0.0 that may need changes in an app:

* **`startServer`** throws a `StateError` if called again on the same `HotReloader`. Call `reload()` to reload on demand.
