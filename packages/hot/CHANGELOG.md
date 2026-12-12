# Change Log

## 10.1.1

### Fixes in 10.1.1

* **Mounted apps:** The startup hooks of the apps mounted on the app, at any depth, run with its own, each with its own app, and their shutdown hooks when it closes, as an `angel3_framework` 10.5.0 driver runs them, which this version requires, where only the app's own ran, while its close closed the mounted apps' services. Its startup hooks run all at once, as a driver's do, where they ran one after another. A mounted app another server still serves is not closed with the old one, as `Angel.runShutdownHooks` and `Angel.close` of `angel3_framework` 10.5.0 leave it
* **Logging:** A reload no longer clears the listeners of the old server's logger, which an app often shares, as the root logger: clearing one that is not the root cleared the root's, so the new server's logs and errors were no longer printed. Those of a detached logger, the old app's own, are still cleared, unless the new app has it too. A generator should attach listeners to a shared logger once, outside it, or they add up with each reload
* **`reload()`:** Called without `hot`, it reloads the VM's sources when the reloader does (`hotReload`, with the VM service), where it only made the server again, of the code already loaded
* **Hot reload errors:** A hot reload that fails, as of a compile error, keeps the last good server, where the server was made again of the old code, running its startup and shutdown hooks
* **Reloads:** A reload returns once the new server serves, and the old one is closed after, so that a request it is answering, as a long poll, no longer holds back the reload. The next reload ends the grace period of an old server still answering, even while its WebSockets are being closed, and closes it before making the new one, so that, while their shutdown hooks finish in time, no more than one old server is open beside the current one; the current server answers requests meanwhile. A `reload()` during `startServer`, as of a file saved meanwhile, runs once the server has started, and one before `startServer` does nothing, where either made a server that was never closed
* **Closing old servers:** An old server's WebSockets are closed all at once, and its shutdown hooks run all at once, as a driver runs them, where one ran after another. WebSockets and hooks that are not done after `shutdownGracePeriod` are warned of and left to finish, so that they no longer hold back every later reload and `close()` forever. A hook that fails is logged, and the others and the app's close still run, where they were skipped. An app whose startup hooks fail, in a reload or in `startServer`, is closed, with its shutdown hooks, where what its hooks had opened stayed open; in a reload, the last good server serves meanwhile
* **Paths:** An absolute `Glob` watches its directory and matches the files it names, where it watched the working directory and matched none; one of no directory that exists is warned of. A `Uri` path of neither a file nor a package is refused by the constructor, and one of a package that cannot be found is warned of, where `startServer` threw
* **`close()`:** Called while `startServer` runs, it closes what that made once it is done, and `startServer` throws a `StateError`, where the server was left serving; a `startServer` that fails closes what it made too. It answers the requests in flight, and closes the WebSockets, before it closes their connections, where it dropped them all at once. Requests handed to `handleRequest` once closed are answered with `503` at once, where they waited for `timeout` and got a `502`. `startServer` after `close()` says that it was closed, not started, and gives that error, as its others, of the future it returns

## 10.1.0

### New in 10.1.0

* **SDK:** Requires Dart 3.14 or later, where it required 3.13

## 10.0.0

### Breaking changes in 10.0.0

* **Breaking:** `startServer` throws a `StateError` if called again

### New in 10.0.0

* `reload()` reloads on demand, and `hotReload: false` makes the server again without reloading the VM
* `debounce` (default 200 ms) and `shutdownGracePeriod` (default 10 s)
* HTTPS: `securityContext` serves over HTTP/1.1 with `HttpServer.bindSecure`, and `requestClientCertificate` asks clients for a certificate

### Fixes in 10.0.0

* **Reloads:** The old server is closed once the new one serves, after the requests it is answering (at most `shutdownGracePeriod`); it used to be never closed, leaking every reload's connections and timers
* **Errors:** A failing `createServer` or reload is logged, and the last good server goes on serving, instead of ending the process. A successful hot reload is no longer reported as failed
* **Concurrency:** File changes are debounced, and reloads run one at a time, with changes during one gathered into the next; `reload()` called meanwhile returns once its reload has run. Requests during a reload wait for it
* **Restart:** `R` makes the server again, instead of adding listeners, watchers and VM connections each time
* **VM service:** The isolate reloaded is this one, and `vmServiceHost` and `vmServicePort` are used when the VM does not tell its URI. Without the VM service, a change still makes the server again
* **`close()`:** Closes the server, the app, the VM connection, the watchers and `stdin`, restores the terminal, answers waiting requests with `503`, and may be called before `startServer`
* **Paths:** A `Glob` watches only its leading directory and matches files created later; watchers are ready before `startServer` returns, and paths of another type are refused by the constructor
* **Logging:** A reload logs to the logger of the server it replaces, and `sendError` sends the status it is given
* **Docs:** The README tells how to migrate from 9.x


## 9.1.0

* Require Dart >= 3.13

## 9.0.0

* Require Dart >= 3.12

## 8.5.0

* Require Dart >= 3.8
* Updated `lints` to 6.0.0
* Updated dependencies to the latest release

## 8.4.0

* Updated `vm_service` to 15.0.0

## 8.3.1

* Require Dart >= 3.6
* Updated `lints` to 5.0.0
* Updated dependencies to the latest release

## 8.3.0

* Require Dart >= 3.3
* Updated `lints` to 4.0.0

## 8.2.1

* Updated repository link

## 8.2.0

* Updated `lints` to 3.0.0
* Updated `vm_service` to 14.0.0
* Fixed linter warnings

## 8.1.0

* Updated `vm_service` to 13.0.0
* Updated README

## 8.0.0

* Require Dart >= 3.0
* Updated `vm_service` to 11.6.0

## 7.0.1

* Updated `server` header to `angel3`

## 7.0.0

* Require Dart >= 2.17
* Updated `vm_service` to 9.3.0

## 6.0.0

* Require Dart >= 2.16

## 5.0.0

* Skipped release

## 4.3.0

* Updated to use `vm_service` 8.1.0

## 4.2.2

* Fixed '!' operator warning

## 4.2.1

* Fixed license link

## 4.2.0

* Updated to use `belatuk_html_builder` package
* Upgraded to `lints` linter
  
## 4.1.1

* Fixed NNBD issues
* Updated README
  
## 4.1.0

* Updated `vm_service` to 7.1.x

## 4.0.0

* Migrated to support Dart >= 2.12 NNBD

## 3.0.0

* Migrated to work with Dart >= 2.12 Non NNBD

## 2.0.6

* Support `--observe=*`, `--enable-vm-service=*` (`startsWith`, instead of `==`).

## 2.0.5

* Use `dart:developer` to find the Observatory URI.
* Use the app's logger when necessary.
* Apply `package:pedantic`.

## 2.0.4

* Forcibly close app loggers on shutdown.

## 2.0.3

* Fixed up manual restart.
* Remove stutter on hotkey press.

## 2.0.2

* Fixed for compatibility with `package:angel_websocket@^2.0.0-alpha.5`.

## 2.0.1

* Add import of `package:angel_framework/http.dart`
  * <https://github.com/angel-dart/hot/pull/7>

## 2.0.0

* Update for Dart 2 + Angel 2.

## 1.1.1+1

* Fix a bug that threw when `--observe` was not present.

## 1.1.1

* Disable the observatory from pausing the isolate
on exceptions, because Angel already handles
all exceptions by itself.
