# Change Log

## 10.1.1

### Fixes in 10.1.1

* **WebSockets:** The request of a proxied WebSocket is closed once both its sockets are, so that its `shutdownHooks` run, as `angel3_framework` 10.5.0 no longer closes the request of a detached response, where it was never closed, and stayed in memory
* **WebSockets:** The remote socket of a WebSocket is connected before the response is detached, so that a remote that cannot be reached, or does not answer in `timeout`, lets the next handlers run with `recoverFromDead`, as an HTTP request does, and is otherwise a `502`, or a `504` once timed out. It was connected once the client's socket was upgraded, and a failure left that socket open, unanswered. A socket that fails closes the other

## 10.1.0

### Changes in 10.1.0

* **SDK:** Requires Dart 3.14 or later, where it required 3.13

## 10.0.0

### Fixes in 10.0.0

* **`Content-Length`:** Left out when the upstream length is unknown, instead of sending `-1`, which `dart:io` rejects with an `HttpException` (and which left proxied responses empty)
* **Docs:** The README tells how to install and use the package


## 9.1.0

* Require Dart >= 3.13

## 9.0.0

* Require Dart >= 3.12

## 8.4.0

* Require Dart >= 3.8
* Updated `lints` to 6.0.0
* Updated dependencies to the latest release

## 8.3.0

* Require Dart >= 3.6
* Updated `lints` to 5.0.0
* Updated dependencies to the latest release

## 8.2.0

* Require Dart >= 3.3
* Updated `lints` to 4.0.0

## 8.1.1

* Updated repository link

## 8.1.0

* Updated `lints` to 3.0.0
* Fixed linter warnings

## 8.0.0

* Require Dart >= 3.0

## 7.0.1

* Fixed `BytesBuilder` warnings

## 7.0.0

* Require Dart >= 2.17

## 6.0.1

* Fixed exception errors

## 6.0.0

* Require Dart >= 2.16

## 5.0.0

* Skipped release

## 4.1.0

* Updated linter to `package:lints`

## 4.0.1

* Updated README

## 4.0.0

* Migrated to support Dart >= 2.12 NNBD

## 3.0.0

* Migrated to work with Dart >= 2.12 Non NNBD

## 2.2.0

* Use `http.Client` instead of `http.BaseClient`, and make it an
optional parameter.
* Allow `baseUrl` to accept `Uri` or `String`.
* Add `Proxy.pushState`.

## 2.1.2

* Apply lints.

## 2.1.1

* Update for framework@2.0.0-alpha.15

## 2.1.0

* Use `Uri` instead of archaic `host`, `port`, and `mapTo`. Also cleaner + safer + easier.

* Enable WebSocket proxying.

## 2.0.0

* Updates for Angel 2. Big thanks to @denkuy!
* Use `package:path` for better path resolution.

## 1.1.1

* Removed reference to `io`; now works with HTTP/2. Thanks to @daniel-v!
