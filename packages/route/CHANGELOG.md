# Change Log

## 10.4.0

### New in 10.4.0

* **Router factories:** `Router.createChain` makes the router that `chain` links, and that the `chain` and `group` of a `ChainedRouter` make, and `Router.createGroup` the router that `group` and `groupAsync` pass their callback, so that a subclass gives routers of its own, as `angel3_framework`'s `Angel` does to make an app mounted through them its child. By default they make a `ChainedRouter` and a plain `Router`, as before

## 10.3.0

### Changes in 10.3.0

* **SDK:** Requires Dart 3.14 or later, where it required 3.13
* **Dev dependencies:** `build_web_compilers` 4.10.0 or later, where it was 4.8.0
* **Tests:** The hash and push state routers are tested in Chrome (`dart test -p chrome`). `server_test.dart` runs on the VM only, and the test files run one at a time, as the browser tests share the tab's history

### Fixes in 10.3.0

* **Browser:** An app that imports `package:angel3_route/browser.dart` compiles to JavaScript, where the web compilers failed with `Function converted via 'toJS' contains invalid types in its function signature` (in `prepareAnchors` and the hash router's `listen`)
* **Hash routing:** The hash router listens for `hashchange`, so it resolves the route when the hash changes, where it listened for an event named `hash`, which browsers never fire, and resolved the route only once, when it started
* **Links:** `prepareAnchors` routes the clicks of the links that have an `href` attribute, and no `download` or `target` attribute or `rel="external"`, and goes to their `href` as written, as `/a`. It took over every link that was not `rel="external"`, by checking the JavaScript properties of the link, which every link has, in place of its attributes, and went to the link's absolute URL, which the router did not resolve. A link is prepared once, and marked with a `dynamic` attribute
* **Push state:** The back and forward buttons resolve the route of the history entry, which the push state router saves as a JavaScript object, where it saved a boxed Dart object, which `handleState` did not read, so it resolved no route. `handleState` takes the entry's state as a `JSAny?`
* **Listening:** `BrowserRouter(listen: true)` starts listening, where it threw `Bad state: The router is already listening for page changes`, as it called `listen` twice
* **Push state:** A page without a `<base href>` throws the `StateError` that says so, where it threw a null check error
* **Push state:** Going to a path without a route, as a link's, or back to a history entry whose path has no route, changes the location and resolves nothing, as with the hash router, where it threw `Bad state: No element`
* **Parameters:** Going to the same route with other parameters, as from `/user/1` to `/user/2`, fires `onResolve` and `onRoute`, where the routers ignored it. The push state router saves the path in the history entry, where it saved the route's, as `/user/:id`, so going back restores the entry's parameters
* **Example:** The push state example's `<base href>` is `/push_state/`, so its page loads its script from `push_state/`, where it looked for it at the root of the site

## 10.2.0

### New in 10.2.0

* **Caching:** `LruMap`, a `Map` of at most `maxSize` entries that evicts the least recently used one, in constant time. Reading an entry with `[]` or setting it makes it the most recently used, and its keys are listed least recently used first

### Fixes in 10.2.0

* **Matching:** A route is matched with a single `RegExp`, compiled once, instead of its parser, so a path that is not in the router's cache, such as one with a new parameter value, resolves 2 to 6 times faster. It matches exactly as the parser does: each segment takes the first match of its pattern, without backtracking into an earlier one. A route whose inline pattern has a backreference or a named group, or whose wildcard has a group, escape or `|` beside it, is still matched with its parser
* **Caching:** The cache of `enableCache` is an `LruMap`. Evicting from it took time that grew with the paths evicted before (about 1.9 µs a resolution, once it was full of distinct paths), and now takes constant time; a cached path is also found faster, as it is no longer removed and added again
* **Paths:** `stripStraySlashes` no longer throws a `RangeError` on an empty string, and is about 40 times faster (40 ns, against 1.6 µs for the `RegExp` it replaces, on a path such as `/user/42`). `stripStray` and `stripRegexStraySlashes` strip a needle of more than one character, such as `\/`, which they did not

## 10.1.0

### New in 10.1.0

* **Links:** `Router.links` gives the links to the routers mounted, grouped or chained in a router, with their paths, routers and middleware, as they were added, where `routes` joins their routes and `mounted` has no router of `chain`

### Fixes in 10.1.0

* **Names:** A route keeps its `name` in the routes of a group or a mounted router, and of `flatten`, so `navigate` finds a named route of a group, where the name was dropped
* **Performance:** A route is matched against a path only if the path starts with the constant segments that begin the route, as `users/` of `/users/:id`, so resolving a path no longer parses every route. With 122 routes, resolving `/` takes 13 µs where it took 2.3 ms, which an app pays on every request outside production, where resolutions are not cached

## 10.0.1

### Fixes in 10.0.1

* **Performance:** `Router.routes` keeps the routes of mounted routers, such as those of a `group`, until a route is added to the router or to one mounted in it, where it made new ones, so their path parsers were compiled again, on every resolution. Resolving a request in a router of route groups is about 20 times faster outside production mode, as fast as with the same routes added without a group. The list it returns is unmodifiable

## 10.0.0

### New in 10.0.0

* `SymlinkRoute.middleware`, `enableCache(maxSize: ...)` and `Router.cacheLength`

### Fixes in 10.0.0

* **Security:** Middleware of a mounted router (e.g. `group(path, ..., middleware: [...])`) runs; route groups guarded by middleware (e.g. authentication) were served without it
* **Middleware:** Middleware of `chain(...)` applies to a router mounted on the chain at that mount only, without changing the router
* **Parameters:** A parameter with a RegExp or with text around it (`:id([0-9]+)`, `file-:id`) has the matched text. An optional last parameter (`/x/:id?`) can be left out. Inline RegExps may contain groups, and text around a parameter is matched literally
* **Bad input:** A parameter that cannot be read (malformed percent-encoding, a non-number for an `int`) makes the route not match, instead of throwing
* **Cache:** The resolve cache holds at most `maxSize` results (default 1024), and its key includes the relative path, so results of other paths are not returned
* **Docs:** The README tells how to install and use the package

## 9.1.0

* Require Dart >= 3.13

## 9.0.0

* Require Dart >= 3.12

## 8.5.0

* Require Dart >= 3.8
* Updated `lints` to 6.0.0
* Updated dependencies to the latest release

## 8.4.0

* Remoeved deprecated `dart:html`
* Refactored the code to use `package:web`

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
* Fixed analyser warnings

## 8.0.0

* Require Dart >= 3.0
* Updated `build_web_compilers` to 4.0.0
* Updated `http` to 1.0.0

## 7.0.0

* Require Dart >= 2.17

## 6.0.0

* Updated to 2.16.x

## 5.2.0

* Updated `package:build_runner`
* Updated `package:build_web_compiler`

## 5.1.0

* Updated to use `package:belatuk_combinator`
* Updated linter to `package:lints`

## 5.0.1

* Updated README

## 5.0.0

* Migrated to support Dart >= 2.12 NNBD

## 4.0.0

* Migrated to work with Dart >= 2.12 Non NNBD

## 3.1.0+1

* Accidentally hit `CTRL-C` while uploading `3.1.0`; this version ensures everything is ok.

## 3.1.0

* Add `Router.groupAsync`

## 3.0.6

* Remove static default values for `middleware`.

## 3.0.5

* Add `MiddlewarePipelineIterator`.

## 3.0.4

* Add `RouteResult` class, which allows segments (i.e. wildcard) to
modify the `tail`.
* Add more wildcard tests.

## 3.0.3

* Support trailing text after parameters with custom Regexes.

## 3.0.2

* Support leading and trailing text for both `:parameters` and `*`

## 3.0.1

* Make the callback in `Router.group` generically-typed.

## 3.0.0

* Make `Router` and `Route` single-parameter generic.
* Remove `package:browser` dependency.
* `BrowserRouter.on` now only accepts a `String`.
* `MiddlewarePipeline.routingResults` now accepts
an `Iterable<RoutingResult>`, instead of just a `List`.
* Removed deprecated `Route.as`, as well as `Router.registerMiddleware`.
* Completely removed `Route.requestMiddleware`.

## 2.0.7

* Minor strong mode updates to work with stricter Dart 2.

## 2.0.5

* Patch to work with `combinator@1.0.0`.
