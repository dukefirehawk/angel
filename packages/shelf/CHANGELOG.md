# Change Log

## 10.1.2

### Fixes in 10.1.2

* **Security:** If a `callback` of `angel3_auth` 10.4.0 writes the JWT of a login, then refuses the login by throwing, the client no longer gets that text. The answer had the error, but also a JWT that worked. For this, `ShelfResponseContext` supports `discardUnsent` and `unsentLength`
* **Security:** With `AngelShelf`, `req.ip` is the address of the client, as `shelf_io` gives it. It was `127.0.0.1` for all, so `enforceIp` of `angel3_auth`, which is on by default, accepted a stolen JWT from any address. JWTs issued until now are of `127.0.0.1`: their users must sign in again. Other shelf adapters may not tell the address: it stays `127.0.0.1` then, and a warning is logged
* **Cookies:** `AngelShelf` sends the cookies of a response. They were left out, so a login set no `token` cookie, and a logout did not expire it. `embedShelf` sends several cookies of a shelf response each in a header of its own, as it was written, where browsers got them joined in one
* **Streams:** With `AngelShelf`, a handler can `await` `res.addStream`, as `res.streamFile` and `embedShelf` do. It never ended, so the client got no answer. The response goes to shelf when the stream is added: as over HTTP, its status, headers and cookies cannot change after that, and if the handler then fails, or the stream does, the client sees the connection fail. A stream that fails also makes the `await` throw
* **Response finalizers:** `AngelShelf` runs the `responseFinalizers` of the app, which it skipped, so that the headers they add were missing. They run once, before shelf gets the response, also for errors, but not for a detached response, or a request that no route answers. As over HTTP without a buffer, they do not see the body: `res.buffer` is `null`
* **Compression:** With `AngelShelf`, a response that `res.encoders` compress has a `Content-Encoding` and `Vary`, no `Content-Length` of the body before it, and one compressed body, not one for each write. Clients got bytes they could not read
* **Failed streams:** If a handler of `AngelShelf` detaches its response, streams a body, then fails, the connection of the client fails, where it waited for ever
* **Dependencies:** Requires `angel3_framework` 10.6.0

## 10.1.1

### Fixes in 10.1.1

* **Invalid hosts:** `embedShelf` answers a request whose `Host` header is malformed with a `400`. With `angel3_framework` 10.5.0, it would otherwise be a `500`
* **Detached responses:** The request of a detached response stays open for the handler to close, as with the drivers of `angel3_framework` 10.5.0. It was closed while the handler could still be using it
* **Failed detached responses:** If a handler fails after detaching its response, the client gets a `500`, with `angel3_framework` 10.5.0. It got a `200` with what the handler had written so far
* **Hijacking:** A hijacked request is closed once its connection closes, or the hijack fails, so that its `shutdownHooks` run, and it no longer stays in memory

## 10.1.0

### Changes in 10.1.0

* **SDK:** Requires Dart 3.14 or later, where it required 3.13

## 10.0.0

### Fixes in 10.0.0

* **Security:** A request with malformed or conflicting `Content-Length` or `Transfer-Encoding` headers is a 400 (RFC 9112, against request smuggling), where it was a 500. The new `checkRequestFraming` does the check, and `ShelfRequestContext.framingError` holds its error
* **Hijacking:** An embedded shelf handler can hijack the request, with the socket, as with `shelf_io`; the client used to wait until it timed out
* **Hijacking:** `embedShelf` waits for a handler's hijack to be done, where a fast response could be sent first, and the hijack failed with `Headers already sent`
* **`app`:** `ShelfRequestContext` and `ShelfResponseContext` set `app`, so `ioc` works and `app.maxBodySize` applies to shelf bodies
* **Deprecated:** `throwOnNullResponse` of `embedShelf`, which turned every response into a 500, has no effect
* **Tests:** The tests and example no longer use `MirrorsReflector`
* **Docs:** The README tells how to install and use the package


## 9.1.0-beta-4

* Require Dart >= 3.13

## 9.0.0-beta-4

* Require Dart >= 3.12

## 8.0.0-beta-3

* Require Dart >= 3.8
* Updated `lints` to 6.0.0
* Updated dependencies to the latest release

## 8.0.0-beta.2

* Require Dart >= 3.6
* Updated `lints` to 5.0.0
* Updated dependencies to the latest release

## 8.0.0-beta.1

* Require Dart >= 3.3
* Updated `lints` to 4.0.0
* Fixed linter warnings
* Updated repository link

## 7.0.0-beta.2

* Fixed `BytesBuilder` warnings

## 7.0.0-beta.1

* Require Dart >= 2.17

## 6.0.0-beta.2

* Fixed AngelHttpException error

## 6.0.0-beta.1

* Require Dart >= 2.16

## 5.0.0

* Skipped release

## 4.0.0

* Skipped release

## 3.0.0-dev.3

* Fixed null safety warnings

## 3.0.0-dev.2

* Updated to use `package:belatuk_pretty_logging`

## 3.0.0-dev.1

* Migrated to support Dart >= 2.12 NNBD
* Updated linter to `package:lints`

## 2.1.0

* `pedantic` lints.
* Add the `AngelShelf` driver class, which allows you to embed Angel within shelf.

## 2.0.0

* Removed `supportShelf`.

## 1.2.0

* Upgraded for `>=1.1.0` compatibility.
