import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:io';
import 'dart:isolate';

import 'package:angel3_framework/angel3_framework.dart';
import 'package:angel3_framework/http.dart';
import 'package:angel3_websocket/server.dart';
import 'package:charcode/ascii.dart';
import 'package:glob/glob.dart';
import 'package:belatuk_html_builder/elements.dart';
import 'package:io/ansi.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:vm_service/vm_service.dart' as vm;
import 'package:vm_service/vm_service_io.dart' as vm;
import 'package:watcher/watcher.dart';

/// A utility class that watches the filesystem for changes, and starts new instances of an Angel server.
///
/// On a change, the Dart VM's sources are reloaded (if the VM service is
/// enabled, and [hotReload]), and a new server is made by [generator]. The
/// old one is closed once the new one serves; requests that come meanwhile
/// wait for it. A server that fails to be made, or a reload that fails, is
/// logged, and the last good server goes on serving.
class HotReloader {
  final StreamController<WatchEvent> _onChange =
      StreamController<WatchEvent>.broadcast();
  final List _paths = [];
  final StringRenderer _renderer = StringRenderer(pretty: false);
  final Queue<HttpRequest> _requestQueue = Queue<HttpRequest>();

  /// The timers of the requests in [_requestQueue].
  final Map<HttpRequest, Timer> _queueTimers = {};

  /// The requests each server is answering.
  final Expando<_InFlight> _inFlight = Expando('requests in flight');

  /// The logger of the server being replaced, during a reload.
  Logger? _reloadLogger;
  final List<StreamSubscription> _subscriptions = [];
  HttpServer? _io;
  AngelHttp? _server;
  late Duration _timeout;
  vm.VmService? _client;
  String? _isolateId;
  bool _started = false, _closed = false;

  /// Whether reloads reload the VM's sources: [hotReload], once the VM
  /// service is reached, as `startServer` finds.
  bool _isHot = false;

  /// Whether the hotkeys put `stdin` out of line and echo modes.
  bool _hotkeysOn = false;

  /// The `startServer` that runs, and the `close` that ran.
  Future<HttpServer>? _starting;
  Future<void>? _closing;

  /// The servers that reloads replaced, being closed.
  final Set<Future<void>> _killing = {};

  /// Of each server in [_killing] until its grace period is over: completed
  /// to end it at once, as the next reload does.
  final Set<Completer<void>> _graceCuts = {};

  /// The reload that runs, and the one asked for meanwhile, which runs after
  /// it, or after `startServer`, as one of all the reloads asked for
  /// meanwhile: hot if one of them was, or, if one left it to the default,
  /// if reloads are.
  Future<void>? _reloading;
  Completer<void>? _followUp;
  bool _reloadAgainHot = false, _reloadAgainByDefault = false;
  Timer? _debounceTimer;

  /// If `true` (default), then developers can `press 'r' to reload` the application on-the-fly.
  ///
  /// This option triggers printing a Flutter-like output to the terminal.
  final bool enableHotkeys;

  /// If `true` (default), and the Dart VM service is enabled
  /// (`--enable-vm-service` or `--observe`), the VM's sources are reloaded
  /// before a new server is made. Otherwise the server is only made again,
  /// of the code already loaded.
  final bool hotReload;

  /// How long file changes are gathered before they trigger one reload, as
  /// an editor's save may change several files, or one more than once.
  final Duration debounce;

  /// How long a server that a reload replaces may go on answering the
  /// requests it is answering, before it is closed anyway.
  final Duration shutdownGracePeriod;

  /// If given, the server is served over HTTPS (HTTP/1.1) with this
  /// context's certificate, as by `HttpServer.bindSecure`.
  final SecurityContext? securityContext;

  /// If `true` (default: `false`), and [securityContext] is given, clients
  /// are asked for a certificate, which a handler reads from
  /// `HttpRequest.certificate`.
  final bool requestClientCertificate;

  /// Invoked to load a new instance of [Angel] on file changes.
  final FutureOr<Angel> Function() generator;

  /// Fires whenever a file change. You might consider using this to trigger
  /// page reloads in a client.
  Stream<WatchEvent> get onChange => _onChange.stream;

  /// The maximum amount of time to queue incoming requests for if there is no [server] available.
  ///
  /// If the timeout expires, then the request will be immediately terminated with a `502 Bad Gateway` error.
  /// Default: `5s`
  Duration get timeout => _timeout;

  /// The host of the Dart VM service, used if the VM does not tell its URI.
  ///
  /// Default: `localhost`.
  final String vmServiceHost;

  /// The port of the Dart VM service, used if the VM does not tell its URI.
  ///
  /// Default: `8181`.
  final int vmServicePort;

  /// Initializes a hot reloader that proxies the server created by [generator].
  ///
  /// [paths] can contain [FileSystemEntity], [Uri], [String] and [Glob] only.
  /// URI's can be `file:` or `package:` URI's. A relative path, or [Glob], is
  /// of the current working directory, as `dart run` is started in; an
  /// absolute [Glob] is of its own directory.
  HotReloader(
    this.generator,
    Iterable paths, {
    Duration? timeout,
    this.vmServiceHost = 'localhost',
    this.vmServicePort = 8181,
    this.enableHotkeys = true,
    this.hotReload = true,
    this.debounce = const Duration(milliseconds: 200),
    this.securityContext,
    this.requestClientCertificate = false,
    this.shutdownGracePeriod = const Duration(seconds: 10),
  }) {
    _timeout = timeout ?? Duration(seconds: 5);
    for (var path in paths) {
      if (path is! String &&
          path is! Glob &&
          path is! FileSystemEntity &&
          path is! Uri) {
        throw ArgumentError.value(
          path,
          'paths',
          'Hot reload paths must be a FileSystemEntity, a Uri, a String or a Glob',
        );
      }
      if (path is Uri &&
          path.scheme != '' &&
          path.scheme != 'file' &&
          path.scheme != 'package') {
        throw ArgumentError.value(
          path,
          'paths',
          'Hot reload paths of a Uri must be of a file or a package',
        );
      }
      _paths.add(path);
    }
  }

  /// Stops watching, closes the server and the current app, and gives the
  /// terminal back its line and echo modes.
  ///
  /// Called while `startServer` runs, it returns once that has stopped and
  /// closed what it made, and `startServer` throws a [StateError].
  Future close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    var starting = _starting;
    if (starting != null) {
      try {
        await starting;
      } catch (_) {
        // It saw that this was closed, or failed, and closed what it made:
        // its error is that of startServer.
        return;
      }
      // It was done before it could see that this was closed.
    }
    await _release();
  }

  /// Closes all that was made: of [close], or of a `startServer` that
  /// failed or was closed.
  Future<void> _release() async {
    _debounceTimer?.cancel();
    for (var sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
    if (_hotkeysOn) {
      _hotkeysOn = false;
      try {
        stdin.echoMode = stdin.lineMode = true;
      } catch (_) {
        // Not a terminal.
      }
    }
    // Answered while their connections are open, and before a reload that
    // runs is done, which they would otherwise wait for.
    while (_requestQueue.isNotEmpty) {
      var request = _requestQueue.removeFirst();
      _queueTimers.remove(request)?.cancel();
      sendError(
        request,
        HttpStatus.serviceUnavailable,
        '503 Service Unavailable',
        'The server is shutting down.',
      );
    }
    await _reloading;
    // Cancelling its subscription, above, stopped it taking connections:
    // those open are answered first, as an old server's are, and closed
    // only after.
    var server = _server;
    _server = null;
    if (server != null) await _killServer(server);
    await Future.wait(_killing.toList());
    await _io?.close(force: true);
    await _client?.dispose();
    await _onChange.close();
  }

  void sendError(HttpRequest request, int status, String title_, e) {
    var doc = html(
      lang: 'en',
      c: [
        head(
          c: [
            meta(
              name: 'viewport',
              content: 'width=device-width, initial-scale=1',
            ),
            title(c: [text(title_)]),
          ],
        ),
        body(
          c: [
            h1(c: [text(title_)]),
            i(c: [text(e.toString())]),
          ],
        ),
      ],
    );

    var response = request.response;
    response.statusCode = status;
    response.headers
      ..contentType = ContentType.html
      ..set(HttpHeaders.serverHeader, 'angel3');

    if (request.headers
            .value(HttpHeaders.acceptEncodingHeader)
            ?.toLowerCase()
            .contains('gzip') ==
        true) {
      response
        ..headers.set(HttpHeaders.contentEncodingHeader, 'gzip')
        ..add(gzip.encode(utf8.encode(_renderer.render(doc))));
    } else {
      response.write(_renderer.render(doc));
    }
    response.close().catchError((Object e) {
      // The client has gone.
      _logWarning('Could not send a $status response: $e');
    });
  }

  /// Handles [request] with the current server, counting it as one of its
  /// requests in flight.
  Future _handle(HttpRequest request) async {
    var server = _server!;
    var inFlight = _inFlight[server] ??= _InFlight();
    inFlight.count++;
    try {
      return await server.handleRequest(request);
    } finally {
      if (--inFlight.count == 0) inFlight.idle?.complete();
    }
  }

  /// Handles [request] with the current server, or, while there is none (as
  /// during a reload), once there is one, for at most [timeout].
  ///
  /// Once closed, it answers [request] with `503`, as no server will come.
  Future handleRequest(HttpRequest request) async {
    if (_closed) {
      sendError(
        request,
        HttpStatus.serviceUnavailable,
        '503 Service Unavailable',
        'The server is shutting down.',
      );
      return;
    }
    if (_server != null) {
      return await _handle(request);
    }
    _requestQueue.add(request);
    _queueTimers[request] = Timer(timeout, () {
      _queueTimers.remove(request);
      if (_requestQueue.remove(request)) {
        sendError(
          request,
          HttpStatus.badGateway,
          '502 Bad Gateway',
          'Request timed out after ${timeout.inMilliseconds}ms.',
        );
      }
    });
  }

  /// Handles the requests queued while there was no server, all at once.
  void _flushQueue() {
    while (_requestQueue.isNotEmpty && _server != null) {
      var request = _requestQueue.removeFirst();
      _queueTimers.remove(request)?.cancel();
      unawaited(_handle(request));
    }
  }

  Logger? get _appLogger => _server?.app.logger ?? _reloadLogger;

  Future<AngelHttp> _generateServer() async {
    var s = await generator();
    try {
      // Of the apps mounted on it too, as a driver runs them.
      await s.runStartupHooks();
      s.optimizeForProduction();
    } catch (_) {
      // What its startup hooks opened, as a database pool, is closed, in
      // the background, as an old server is, so that the last good server
      // serves meanwhile; the next reload and close() wait for it.
      late Future<void> closing;
      closing = _closeApp(s, 'the app that could not be started').whenComplete(
        () {
          _killing.remove(closing);
          _releaseLogger(s);
        },
      );
      _killing.add(closing);
      rethrow;
    }
    return AngelHttp.custom(s, startShared);
  }

  void _logWarning(String msg, [Object? error, StackTrace? stackTrace]) {
    if (_appLogger != null) {
      _appLogger?.warning(msg, error, stackTrace);
    } else {
      print(yellow.wrap('WARNING: $msg${error == null ? '' : '\n$error'}'));
    }
  }

  void _logInfo(String msg) {
    if (_appLogger != null) {
      _appLogger?.info(msg);
    } else {
      print(lightGray.wrap(msg));
    }
  }

  /// Whether the Dart VM was started with its service enabled.
  static bool get _vmServiceEnabled => Platform.executableArguments.any(
    (arg) =>
        arg.startsWith('--observe') || arg.startsWith('--enable-vm-service'),
  );

  /// Starts listening to requests and filesystem events.
  ///
  /// Throws a [StateError] if it has already started, or been closed, or is
  /// closed before it is done; it then closes what it made. If it fails, it
  /// closes what it made too, and the reloader may not be started again.
  Future<HttpServer> startServer([
    String address = '127.0.0.1',
    int port = 3000,
  ]) async {
    // Of the future, as before: async, so that these are not thrown at once.
    if (_closed) {
      throw StateError('The HotReloader has been closed.');
    }
    if (_started) {
      throw StateError('The HotReloader has already been started.');
    }
    _started = true;
    var starting = _starting = _start(address, port);
    try {
      return await starting;
    } finally {
      _starting = null;
      // That of the changes saved while it started; none, if it failed.
      unawaited(_runFollowUp('[changes during the start]'));
    }
  }

  Future<HttpServer> _start(String address, int port) async {
    /// Stops, as one that was closed meanwhile.
    void checkOpen() {
      if (_closed) {
        throw StateError('The HotReloader was closed while it started.');
      }
    }

    try {
      _server = await _generateServer();
      checkOpen();

      if (_paths.isEmpty) {
        _logWarning(
          'You have instantiated a HotReloader without providing any filesystem paths to watch.',
        );
      }

      var isHot = hotReload && _vmServiceEnabled;
      if (hotReload && !isHot) {
        _logWarning(
          'You have instantiated a HotReloader without passing `--enable-vm-service` or `--observe` to the Dart VM. Hot reloading will be disabled: on a change, the server is only made again, of the code already loaded.',
        );
      }
      if (isHot) isHot = await _connectToVm();
      _isHot = isHot;
      checkOpen();

      _subscriptions.add(
        _onChange.stream.listen((e) => _scheduleReload(e.path)),
      );
      await _listenToFilesystem();
      checkOpen();

      var context = securityContext;
      var server = _io = context == null
          ? await HttpServer.bind(address, port)
          : await HttpServer.bindSecure(
              address,
              port,
              context,
              requestClientCertificate: requestClientCertificate,
            );
      checkOpen();
      _subscriptions.add(server.listen(handleRequest));
      _flushQueue();

      if (enableHotkeys) await _listenToHotkeys(server, isHot);
      checkOpen();

      return server;
    } catch (_) {
      // Closed meanwhile, or failed: what was made is closed, once.
      _closed = true;
      await _release();
      rethrow;
    }
  }

  /// Connects to the VM service, of the isolate this runs in; whether it
  /// could.
  Future<bool> _connectToVm() async {
    try {
      var info = await dev.Service.getInfo();
      var uri =
          info.serverUri ??
          Uri(scheme: 'http', host: vmServiceHost, port: vmServicePort);
      uri = uri.replace(
        scheme: uri.scheme == 'https' ? 'wss' : 'ws',
        path: p.url.join(uri.path, 'ws'),
      );
      var client = _client = await vm.vmServiceConnectUri(uri.toString());
      _isolateId = dev.Service.getIsolateId(Isolate.current);
      var isolateId = _isolateId;
      if (isolateId == null) {
        _logWarning('Hot reload disabled: the id of this isolate is unknown.');
        return false;
      }
      await client.setIsolatePauseMode(isolateId, exceptionPauseMode: 'None');
      return true;
    } catch (e, st) {
      _logWarning(
        'Hot reload disabled: the VM service could not be reached.',
        e,
        st,
      );
      return false;
    }
  }

  Future<void> _listenToHotkeys(HttpServer server, bool isHot) async {
    var serverUri = Uri(
      scheme: securityContext == null ? 'http' : 'https',
      host: server.address.address,
      port: server.port,
    );

    Uri? observatoryUri;
    if (isHot) {
      observatoryUri = await dev.Service.getInfo().then((i) => i.serverUri);
    }

    print(
      styleBold.wrap(
        '\n🔥  To hot reload changes while running, press "r". To hot restart (and rebuild state), press "R".',
      ),
    );
    stdout.write('Your server is listening at: ');
    print(wrapWith('$serverUri', [cyan, styleUnderlined]));

    if (isHot) {
      stdout.write(
        'An Observatory debugger and profiler on ${Platform.operatingSystem} is available at: ',
      );

      print(wrapWith('$observatoryUri', [cyan, styleUnderlined]));
    } else {
      stdout.write(
        'The observatory debugger and profiler are not available.\n',
      );
    }
    print('For a more detailed help message, press "h". To quit, press "q".\n');

    if (_paths.isNotEmpty) {
      print(
        darkGray.wrap(
          'Changes to the following path(s) will also trigger a hot reload:',
        ),
      );

      for (var p in _paths) {
        print(darkGray.wrap('  * $p'));
      }

      stdout.writeln();
    }

    // Before, so that close() restores both, even if only one was set.
    _hotkeysOn = true;
    try {
      stdin.lineMode = stdin.echoMode = false;
    } catch (_) {
      // Not a terminal.
    }

    try {
      _subscriptions.add(
        stdin.expand((l) => l).listen((ch) async {
          if (ch == $r) {
            await reload(reason: '[manual-reload]', hot: isHot);
          } else if (ch == $R) {
            _logInfo('Manually restarting server...\n');
            await reload(reason: '[manual-restart]', hot: false);
          } else if (ch == $q) {
            await close();
            exit(0);
          } else if (ch == $h) {
            print(
              'Press "r" to hot reload the Dart VM, and restart the active server.',
            );
            print(
              'Press "R" to restart the server, WITHOUT a hot reload of the VM.',
            );
            print('Press "q" to quit the server.');
            print('Press "h" to display this help information.');
            stdout.writeln();
          }
        }),
      );
    } on StateError {
      // stdin is listened to elsewhere.
    }
  }

  Future<void> _listenToFilesystem() async {
    for (var path in _paths) {
      if (path is String) {
        await _listenToStat(path);
      } else if (path is Glob) {
        await _listenToGlob(path);
      } else if (path is FileSystemEntity) {
        await _listenToStat(path.path);
      } else if (path is Uri) {
        if (path.scheme == 'package') {
          var uri = await Isolate.resolvePackageUri(path);
          if (uri == null || uri.scheme != 'file') {
            _logWarning(
              'Unable to watch "$path": its package could not be found.',
            );
          } else {
            await _listenToStat(uri.toFilePath());
          }
        } else {
          // Of a file, as the constructor allows no other.
          await _listenToStat(path.toFilePath());
        }
      } else {
        throw ArgumentError(
          'Hot reload paths must be a FileSystemEntity, a Uri, a String or a Glob. You provided: $path',
        );
      }
    }
  }

  /// The directory that holds all that [glob] can match: that of its
  /// leading segments without wildcards, of [cwd] if relative, or else [cwd]
  /// itself; `null` for an absolute [glob] of no directory that exists,
  /// whose files would all be watched.
  static String? _globRoot(Glob glob, String cwd) {
    var absolute = p.isAbsolute(glob.pattern);
    var literal = <String>[];
    for (var segment in glob.pattern.split('/')) {
      if (segment.contains(RegExp(r'[*?\[{]'))) break;
      literal.add(segment);
    }
    // The last literal segment may be the name of a file.
    while (literal.isNotEmpty) {
      var path = literal.join('/');
      String dir;
      if (absolute) {
        // Only the root is left, as `` of `/x`, or `C:`: its whole file
        // system is not watched.
        if (!p.isAbsolute(path) || p.normalize(path) == p.rootPrefix(path)) {
          break;
        }
        dir = p.normalize(path);
      } else {
        dir = p.join(cwd, path);
      }
      if (Directory(dir).existsSync()) return dir;
      literal.removeLast();
    }
    return absolute ? null : cwd;
  }

  /// Watches the directory of [glob] for files that it matches, including
  /// files created after the start.
  Future<void> _listenToGlob(Glob glob) async {
    var cwd = Directory.current.path;
    var root = _globRoot(glob, cwd);
    if (root == null) {
      _logWarning(
        'Unable to watch "$glob": no directory of its leading segments exists.',
      );
      return;
    }
    var absolute = p.isAbsolute(glob.pattern);
    var watcher = DirectoryWatcher(root);
    _subscriptions.add(
      watcher.events.listen(
        (e) {
          // As the pattern is: absolute, or of the working directory.
          var path = absolute ? e.path : p.relative(e.path, from: cwd);
          if (glob.matches(path)) _onChange.add(e);
        },
        onError: (Object e) {
          _logWarning('Could not listen to file changes of $glob: $e');
        },
      ),
    );
    await watcher.ready;
  }

  Future<void> _listenToStat(String path) async {
    try {
      var stat = await FileStat.stat(path);
      if (stat.type == FileSystemEntityType.link) {
        return await _listenToStat(await Link(path).resolveSymbolicLinks());
      }
      if (stat.type == FileSystemEntityType.file ||
          stat.type == FileSystemEntityType.directory) {
        var watcher = Watcher(path);
        _subscriptions.add(
          watcher.events.listen(
            _onChange.add,
            onError: (Object e) {
              _logWarning('Could not listen to file changes at $path: $e');
            },
          ),
        );
        // Changes are seen once it is ready.
        await watcher.ready;
        return;
      }
    } on FileSystemException {
      // As one that does not exist.
    }
    _logWarning(
      'Unable to watch path "$path" from working directory "${Directory.current.path}". Please ensure that it exists.',
    );
  }

  /// Closes [server]: its WebSockets, then, once the requests it is
  /// answering are done, its shutdown hooks and its app. Its WebSockets,
  /// requests and hooks are waited for for at most [shutdownGracePeriod]
  /// each, so that reloads and [close], which wait for it, cannot hang.
  ///
  /// [successor] is the app that replaced it, if any: a logger that they
  /// share keeps its listeners.
  Future<void> _killServer(AngelHttp server, {Angel? successor}) async {
    var app = server.app;
    // Registered at once, so that a next reload ends the grace period even
    // while the WebSockets are being closed.
    var cut = Completer<void>();
    _graceCuts.add(cut);
    try {
      if (app.container.has<AngelWebSocket>()) {
        var ws = app.container.make<AngelWebSocket>();
        // All at once, as each may wait for its client.
        await Future.wait(
          ws.clients.map(
            (client) => client.close().then<void>(
              (_) {},
              onError: (Object e) => _logWarning(
                'Couldn\'t close WebSocket from session #${client.request.session?.id}: $e',
              ),
            ),
          ),
        ).timeout(
          shutdownGracePeriod,
          onTimeout: () {
            _logWarning(
              'The old server\'s WebSockets were not closed after '
              '$shutdownGracePeriod; they are left to close.',
            );
            return const [];
          },
        );
      }
      // The requests it is answering are answered first, for at most the
      // grace period.
      // A next reload ends it, so that no more than one old server is
      // open with the current one and the one being made.
      var inFlight = _inFlight[server];
      void warnCut() {
        // Unless they were done first.
        if (inFlight != null && inFlight.count > 0) {
          _logWarning(
            '${inFlight.count} request(s) were still being answered by '
            'the old server at the next reload; it is closed anyway.',
          );
        }
      }

      if (inFlight != null && inFlight.count > 0 && cut.isCompleted) {
        // Ended while its WebSockets were being closed.
        warnCut();
      } else if (inFlight != null && inFlight.count > 0) {
        await Future.any([
          (inFlight.idle ??= Completer<void>()).future,
          cut.future.then((_) => warnCut()),
        ]).timeout(
          shutdownGracePeriod,
          onTimeout: () => _logWarning(
            '${inFlight.count} request(s) were still being answered by the '
            'old server after $shutdownGracePeriod; it is closed anyway.',
          ),
        );
      }
      // Its grace period is over: a next reload has none to end.
      _graceCuts.remove(cut);
      await _closeApp(app, 'the old server');
    } catch (e, st) {
      _logWarning('The old server could not be closed.', e, st);
    } finally {
      _graceCuts.remove(cut);
    }
    _releaseLogger(app, successor: successor);
  }

  /// Closes [app] as a driver does: the shutdown hooks of it and of the
  /// apps mounted on it, all at once, each with its own app, then the app,
  /// even if a hook fails, which is logged. The hooks are waited for for at
  /// most [shutdownGracePeriod]. [what] names it in warnings.
  Future<void> _closeApp(Angel app, String what) async {
    try {
      // The app's close clears its hooks, which have all started by then.
      await Future.wait([
        for (var each in _withMounted(app))
          for (var hook in each.shutdownHooks)
            each
                .configure(hook)
                .then<void>(
                  (_) {},
                  onError: (Object e, StackTrace st) =>
                      _logWarning('A shutdown hook of $what failed.', e, st),
                ),
      ]).timeout(
        shutdownGracePeriod,
        onTimeout: () {
          _logWarning(
            'The shutdown hooks of $what were not done after '
            '$shutdownGracePeriod; it is closed anyway.',
          );
          return const [];
        },
      );
      await app.close();
    } catch (e, st) {
      _logWarning('Could not close $what.', e, st);
    }
  }

  /// [app], and the apps mounted on it, at any depth, each once, as
  /// `Angel.runShutdownHooks` runs the hooks of.
  static List<Angel> _withMounted(Angel app) {
    var apps = <Angel>[];
    var seen = Set<Angel>.identity();
    void walk(Angel each) {
      if (!seen.add(each)) return;
      apps.add(each);
      each.children.forEach(walk);
    }

    walk(app);
    return apps;
  }

  /// Clears the listeners of [app]'s logger, if they are its own: those of
  /// a detached logger, of no parent and not the root, unless an app that
  /// serves, or will, as [successor], has it too. Those of another are not,
  /// as it is shared, and clearing a logger that is not the root clears the
  /// root's, without hierarchical logging.
  void _releaseLogger(Angel app, {Angel? successor}) {
    var logger = app.logger;
    if (logger.parent == null &&
        !identical(logger, Logger.root) &&
        !identical(logger, successor?.logger) &&
        !identical(logger, _server?.app.logger) &&
        !identical(logger, _reloadLogger)) {
      logger.clearListeners();
    }
  }

  /// Reloads after [debounce], as one reload of the changes until then.
  void _scheduleReload(String reason) {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, () => reload(reason: reason));
  }

  /// Reloads the VM's sources, if [hot], and makes a new server of
  /// [generator], which replaces the current one, once made.
  ///
  /// [hot] defaults to whether reloads reload the VM's sources: [hotReload],
  /// with the VM service reached. `false` makes the server again, of the
  /// code already loaded; `true` without the VM service warns and does so.
  ///
  /// Reloads run one at a time: those asked for while one runs, or while
  /// `startServer` runs, run once it is done, as one reload, which their
  /// futures are of. Returns once the new server serves, or, if it failed,
  /// once that is logged; the old one is closed after, once the requests it
  /// is answering are done. Before `startServer`, or after [close], it does
  /// nothing.
  Future<void> reload({String reason = '[reload]', bool? hot}) {
    if (_closed || !_started) return Future.value();
    if (_reloading != null || _starting != null) {
      // Whether reloads are hot is known once startServer is done.
      if (hot == null) {
        _reloadAgainByDefault = true;
      } else {
        _reloadAgainHot = _reloadAgainHot || hot;
      }
      return (_followUp ??= Completer<void>()).future;
    }
    return _runReload(reason, hot ?? _isHot);
  }

  Future<void> _runReload(String reason, bool hot) async {
    var running = _reloading = _reloadNow(reason, hot);
    try {
      await running;
    } finally {
      _reloading = null;
    }
    await _runFollowUp('[changes during the reload]');
  }

  /// Runs the reload asked for while a reload or `startServer` ran, if any.
  Future<void> _runFollowUp(String reason) async {
    var followUp = _followUp;
    if (followUp == null) return;
    _followUp = null;
    var again = _reloadAgainHot || (_reloadAgainByDefault && _isHot);
    _reloadAgainHot = _reloadAgainByDefault = false;
    if (_closed) {
      followUp.complete();
      return;
    }
    try {
      await _runReload(reason, again);
      followUp.complete();
    } catch (e, st) {
      followUp.completeError(e, st);
    }
  }

  Future<void> _reloadNow(String reason, bool hot) async {
    var old = _server;

    // The old servers still answering are closed first, so that no more
    // than one is open beside the current one, which serves meanwhile.
    for (var cut in _graceCuts.toList()) {
      if (!cut.isCompleted) cut.complete();
    }
    await Future.wait(_killing.toList());
    // close() closes the current one, once this is done.
    if (_closed) return;
    _logInfo('$reason changed. Reloading server...\n');

    // Of the server being replaced, while there is none.
    _reloadLogger = old?.app.logger;
    // Requests wait for the new server.
    _server = null;

    AngelHttp next;
    try {
      if (hot) await _reloadSources();
      next = await _generateServer();
    } catch (e, st) {
      _server = old;
      _reloadLogger = null;
      _logWarning(
        'The server could not be reloaded; the last one goes on serving.',
        e,
        st,
      );
      _flushQueue();
      return;
    }

    _server = next;
    _reloadLogger = null;
    _flushQueue();
    // Not awaited, so that a request it is answering, as a long poll, does
    // not hold the next reload back, which ends its grace period; close()
    // waits for it.
    if (old != null) {
      late Future<void> killing;
      killing = _killServer(
        old,
        successor: next.app,
      ).whenComplete(() => _killing.remove(killing));
      _killing.add(killing);
    }
  }

  /// Reloads the VM's sources, or warns that it cannot, without the VM
  /// service. Throws if they could not be reloaded, as of a compile error,
  /// so that the last good server goes on serving.
  Future<void> _reloadSources() async {
    var client = _client, isolateId = _isolateId;
    if (client == null || isolateId == null) {
      _logWarning(
        'Hot reload unavailable - the VM service is not connected; the '
        'server is made again, of the code already loaded.',
      );
      return;
    }
    var report = await client.reloadSources(isolateId);
    if (report.success != true) {
      var notices = report.json?['notices'];
      throw StateError(
        'Hot reload failed - perhaps some sources have not been generated yet.'
        '${notices == null ? '' : '\n$notices'}',
      );
    }
  }
}

/// The requests a server is answering, and, once asked for, when there are
/// none.
class _InFlight {
  int count = 0;
  Completer<void>? idle;
}
