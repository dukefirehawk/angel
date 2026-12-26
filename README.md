# Angel3 Framework

[![Angel3 Framework](assets/branding/angel3_logo.png)](https://github.com/dart-backend/angel)

![Pub Version (including pre-releases)](https://img.shields.io/pub/v/angel3_framework?include_prereleases)
[![Discord](https://img.shields.io/discord/1060322353214660698)](https://discord.gg/3X6bxTUdCM)
[![License](https://img.shields.io/github/license/dart-backend/angel)](https://github.com/dart-backend/angel/blob/master/LICENSE)
[![melos](https://img.shields.io/badge/maintained%20with-melos-f700ff.svg?style=flat-square)](https://github.com/invertase/melos)

**A production-ready dart backend framework.**

-----

## About

Angel3 originated from a fork of the archived Angel framework in support of Dart SDK 2.13.x or later. It is a full-stack backend framework in Dart that aims to streamline development by providing many common features out-of-the-box in a consistent manner. The codebase has been completely migrated and refactored to support null safety. One of the main goals is to enable developers to build both frontend and backend in dart language. Angel3 is designed as a collection of plugins that enable developers to pick and choose the parts needed for their projects. A series of starter templates are also provided for quick start and trial run with Angel3. Visit our [website](<https://angel3-framework.web.app/>) to learn more.

The available features in Angel3 include:

* OAuth2 Authentication, as a client and as an OAuth 2.0 / 2.1 authorization server
* OpenID Connect Provider
* SAML 2.0 single sign-on, as a service provider
* Role and permission based access control, for routes, controllers and services
* Mutual TLS (mTLS) client certificates, and certificate-bound OAuth2 tokens (RFC 8705)
* WebSocket
* HTTP/2
* HTTP Streaming
* GraphQL, with [graphql_dart](https://github.com/dart-backend/graphql_dart)
* Server-Side HTML Rendering with JAEL, Markdown, Mustache and Jinja
* SPA with [Kelicap](https://github.com/dukefirehawk/kelicap)
* ORM support for PostgreSQL, MySQL, MariaDB and SQLite
* Multi-tenant support with a database for each tenant
* MongoDB, Sembast and RethinkDB as storage
* Cache with Redis
* Dependency injection with or without `dart:mirrors`
* Compiled into executable binary with `dart compile exe`
* Support rootless container deployment via `podman` and `podman compose`
* Prometheus metrics, for Grafana dashboards
* OpenAPI 3.1 documents and a Swagger UI page, of the routes, services and controllers, with the schemas of `@serializable` models

## The Core Framework

The `packages` directory contains specialized sub-packages that act as individual plugins or modules. Depending on the needs of a project, a developer can plug in specific packages. The [Available Packages](packages/framework/README.md#available-packages) table of the framework's README describes each of them.

They can broadly be categorized as follows:

1. Core Framework & Request Handling
   * framework: The foundational package (angel3_framework). It provides the base HTTP and HTTP/2 server, request/response contexts, services, controllers and middleware pipelines, including `around` middleware that wraps the handlers after it.
   * route: The routing engine handling URL matching and route parameters.
   * container: Dependency Injection (DI) system for resolving services, without `dart:mirrors`. `container_mirrors` provides the opt-in `MirrorsReflector` for the Dart VM, and `container_generator` generates reflection data for `@injectable` classes, so apps can be compiled with `dart compile exe`.
   * configuration: Utilities for loading YAML configuration files and `.env` files.
2. Data Modeling & Persistence (ORM)
   The framework provides an extensive ORM (angel3_orm) ecosystem with generators and database drivers:

   * orm: Houses the ORM runtime, its code generator (angel3_orm_generator), the migration DSL and runner, the executors for PostgreSQL, MySQL/MariaDB and SQLite, and a service adapter (angel3_orm_service).
   * model: Base model abstractions for data entities.
   * serialize: Libraries to serialize/deserialize data to and from JSON using code generation (angel3_serialize_generator).
   * mongo, rethinkdb, sembast: Specialized services for MongoDB, RethinkDB, and Sembast (a NoSQL local database).
   * file_service: A service that persists data to a JSON file, for development.
3. Authentication & Security
   * auth: Core authentication abstractions and strategies (local, token-based), with roles and permissions.
   * auth_client & auth_server: Out-of-the-box support for OAuth2 authentication flows, as a client and as a server. The server follows OAuth 2.1 (PKCE by default, no implicit grant), with token introspection, revocation, dynamic client registration and mutual TLS.
   * oidc_server: An OpenID Connect Provider built on auth_server: ID tokens, a JWKS endpoint, discovery, UserInfo and logout.
   * auth_twitter: Authentication with Twitter OAuth 1.0a.
   * auth_saml2: SAML 2.0 single sign-on, as a service provider, with Okta, Microsoft Entra ID, ADFS, Keycloak and other identity providers.
   * security: Security middleware: CSRF protection, signed cookies and rate limiting.
   * cors: Middleware to handle Cross-Origin Resource Sharing effortlessly.
4. Frontend & Template Rendering
   Support for processing and returning HTML views to the client:
   * jael: The Jael template engine specifically built for Angel. It is split into the parser and renderer (jael3), template inheritance (jael3_preprocessor), the Angel3 integration (angel3_jael) and an experimental virtual DOM (jael3_web).
   * mustache, jinja, markdown: Wrappers/integrations for rendering Mustache templates, Jinja templates, or parsing Markdown into HTML.
   * html & seo: Utilities for building out HTML responses and optimizing for search engines.
5. Additional Utilities and APIs
   * websocket: Integration for real-time bidirectional communication, and sync to scale it across instances.
   * client: A client-side library designed to interface seamlessly with Angel3 backends directly from Dart/Flutter.
   * cache & redis: Caching interfaces with Redis integration to improve response times.
   * hot & production: Tooling for hot-reloading the server during development, and managing clustering/multi-threading under production loads, over HTTP, HTTPS or HTTP/2, with optional client certificates.
   * prometheus: Prometheus metrics of the requests (rate, status, response time, requests in progress) and of the process, served for each instance.
   * openapi: OpenAPI 3.1 documents built from the routes, services and controllers, with the JSON Schemas that serialize_generator generates of the models, served with a Swagger UI page.
   * test & mock_request: Testing utilities for mocking HTTP requests without spinning up a real server.
   * static: For serving static assets (images, CSS, JS) efficiently.
   * shelf, proxy, paginate, validate, user_agent, http_exception: Shelf interop, request forwarding, pagination, validation, user agent parsing and HTTP errors.

## Important Notes

Angel3 packages are published under `angel3_` prefix on pub.dev. Each package has its own test suite. The development work is currently focused on:

* Keeping the packages with `angel3_` prefix in sync with Dart SDK releases
  * Remove and replace deprecated classes and methods while keeping them backward compatible
  * Refactor the code to use new language features
* Fix and resolve reported issues
* Performance optimization
* Improve on existing features, unit test, user guide and examples
* Add new features

## Status

Branch: `master`

* Version      : 10.x (each package's `CHANGELOG.md` gives its own version)
* Dart version : 3.14.0 or later.
* Publish      : Refer to all packages with `angel3_` prefix on [pub.dev](https://pub.dev/publishers/dukefirehawk.com/packages).
* Status       : Production
* Notes        : Use this branch for all PR submission

### Release Notes (version: 10.0.0)

* New packages: `angel3_oidc_server`, an OpenID Connect Provider on top of `angel3_auth_server`
* Framework: graceful shutdown, in which requests in progress finish before the shutdown hooks run; malformed requests are a 400 instead of a 500
* ORM: `@HasMany` and `@ManyToMany` are loaded with a query each instead of joins, nested transactions use savepoints on PostgreSQL.
* ORM: MySQL and MariaDB switch to using the `mysql_dart` driver
* ORM: Requires PostgreSQL 14 or later, MySQL 8 or later, or MariaDB 10.2 or later
* Security: Added CSRF protection (`CsrfFilter`) to `angel3_security`
* Security: JWTs expire after a day by default and expired ones are no longer revived (`angel3_auth`)
* Security: Added PKCE verifier to OAuth2 login
* Security: Fixed SQL injection in `like` (`angel3_orm`) and `$sort` (`angel3_orm_service`)
* Templates: Markdown values are HTML-escaped, and views outside the views directory are not read (`angel3_jinja`, `angel3_markdown`, `angel3_mustache`)
* Renamed `angel3_auth_oauth2` to `angel3_auth_client`
* Renamed `angel3_oauth2` to `angel3_auth_server`
* Removed the use of `dart:mirrors`, so apps can be compiled with `dart compile exe`. `MirrorsReflector` moved to the new `angel3_container_mirrors` package, and `angel3_container_generator` generates reflection data for `@injectable` classes, used through `StaticReflector`. `angel3_websocket`, `jael3` and `angel3_markdown` no longer use `dart:mirrors`

### Release Notes (since 10.0.0)

Releases of single packages, listed in full in each package's `CHANGELOG.md`:

* New package `angel3_orm_sqlite`: SQLite support for the ORM
* New package `angel3_openapi`: OpenAPI 3.1 documents of the routes and services, with a Swagger UI page
* New package `angel3_prometheus`: Prometheus metrics of the requests and the process, with a port for each instance of `angel3_production`
* New package `angel3_auth_saml2`: SAML 2.0 single sign-on, as a service provider
* Mutual TLS, with client certificates and certificate-bound OAuth2 tokens (RFC 8705)
* Performance improvements for `angel3_framework:10.3.0` and `angel3_route:10.2.0`
* ORM: Requires PostgreSQL 16 or later
* ORM: UUID primary keys, JSON columns of `@serializable` classes, SQLite migrations, and a database for each tenant
* Roles and permissions in `angel3_auth` 10.3.0, as with `requireRole`, `@RequireRole` and `restrictToOwner`
* Framework 10.5.0: mounted apps start and close with the app they are mounted on, and annotations of your own can add a middleware to a controller. It has breaking changes: read its [change log](packages/framework/CHANGELOG.md) before upgrading
* Security: in production, the text of unexpected errors is not sent to the client, and the fields that `validate` removes no longer reach a service (`angel3_framework` 10.5.0)
* WebSocket: sockets are signed in with the JWT of their upgrade request, and closed once it expires. `angel3_websocket` 10.2.0 has breaking changes: read its [change log](packages/websocket/CHANGELOG.md) before upgrading

### Coming in the next release

These changes are in this repository, but not on pub.dev yet. `angel3_auth` 10.4.0, `angel3_container` 10.3.0 and `angel3_framework` 10.6.0 have breaking changes: read the change logs of [auth](packages/security/auth/CHANGELOG.md), of the [container](packages/container/container/CHANGELOG.md) and of the [framework](packages/framework/CHANGELOG.md) before upgrading.

* `angel3_auth` 10.4.0: `OPTIONS` requests no longer pass the login and role checks, except that CORS preflights are answered, and `logout` leaves the request without a user
* `angel3_container` 10.3.0: the singletons and factories of a container can be replaced
* `angel3_framework` 10.6.0: a multipart body with a part that is not `form-data`, or has no `name`, is a 400. `angel3_auth` 10.4.0 requires it
* `angel3_shelf` 10.1.2: the JWT of a login that a callback refuses is not sent, and `AngelShelf` sends cookies and streams, and runs the response finalizers. With it, `req.ip` is the address of the client, so users with a JWT of `enforceIp` must sign in again
* `angel3_websocket` 10.2.1: a socket is closed when the JWT it is signed in with now expires, and can sign in again after a logout

### What is in the pipeline?

* Performance optimization
* Expand ORM to support
  * SQL Server
  * Oracle DB
  * SQL schema reverse engineering
* ORM caching with Redis

## Installation and Setup

### (Option 1) Create a new project by cloning from boilerplate templates

1. Download and install [Dart](https://dart.dev/get-dart). Minimum 3.14.0.

2. Clone one of the following starter projects:
   * [Angel3 Basic Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic)
   * [Angel3 PostgreSQL ORM Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_postgres_orm)
   * [Angel3 MySQL ORM Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_mysql_orm)
   * [Angel3 GraphQL Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_graphql)
   * [Angel3 MongoDB Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_mongo)
   * [Angel3 RethinkDB Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_rethinkdb)
   * [Angel3 Sembast Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_sembast)
   * [Angel3 Kelicap Template](https://github.com/dart-backend/boilerplates/tree/master/templates/basic_kelicap): a full-stack application with a [Kelicap](https://github.com/dukefirehawk/kelicap) web client, which calls the server with `angel3_client`. In development, also serve the client, as its `README.md` describes

3. Run the project in development mode (hot reload is enabled on file changes).

   ```bash
   dart --observe bin/dev.dart
   ```

4. Run the project in production mode (hot reload is disabled).

   ```bash
   dart bin/prod.dart
   ```

5. Run it in a container with [Podman](https://podman.io/): build and run the provided `Containerfile`, or use Podman Compose with `contrib/deployment/compose.yaml`, as the project's `README.md` describes.

6. Next, refer to the [User Guide](https://angel3-docs.dukefirehawk.com/) to learn more about Angel3 framework.

### (Option 2) Create a new project with Angel3 CLI

1. Download and install [Dart](https://dart.dev/get-dart). Minimum 3.14.0.

2. Install the [Angel3 CLI](https://pub.dev/packages/angel3_cli):

   ```bash
   dart pub global activate angel3_cli
   ```

3. On terminal, create a new project:

   ```bash
   angel3 init hello
   ```

   Use `angel3_cli` 10.1.0 or later, whose templates use the 10.x packages. `angel3 init` asks which template to start from.

4. Run the project in development mode (hot reload is enabled on file changes).

   ```bash
   dart --observe bin/dev.dart
   ```

5. Run the project in production mode (hot reload is disabled).

   ```bash
   dart bin/prod.dart
   ```

6. Run it in a container with [Podman](https://podman.io/): build and run the provided `Containerfile`, or use Podman Compose with `contrib/deployment/compose.yaml`, as the project's `README.md` describes.

7. Next, refer to the [User Guide](https://angel3-docs.dukefirehawk.com/) to learn more about Angel3 framework.

## Performance Testing

Refer to [Angel3 Performance Test Suite](https://github.com/dart-backend/angel3-perf-test) for more information. It is still in early stage, but eventually will contain test cases for running load testing with [Locust](https://locust.io/) on various key features of Angel3 framework. These test cases can serve as a foundation for building performance tests for any applications developed with Angel3 framework.

## Performance Benchmark

An official performance benchmark can be found at [TechEmpower Framework Benchmarks](https://www.techempower.com/benchmarks/#section=data-r23)

The test cases are built using the standard `Angel3 ORM` template for PostgreSQL and MySQL databases. The results are used for improving Angel3 framework with respect to other frameworks. The following test cases will be added in the subsequent update to this benchmark.

1. Cache with Redis
2. Angel3 with MongoDB

## Documentation

Refer to [User Guide](https://angel3-docs.dukefirehawk.com/) for more detailed information on the available features of Angel3 framework.

## Examples

Take various applications at [Examples](https://github.com/dart-backend/belatuk-examples) for a spin to get a feel of what Angel3 framework can do.

## Products Built with Angel3

| Product | What it is |
| --- | --- |
| [PariBase](https://github.com/dukefirehawk/paribase) | Self-hosted, real-time storage on RethinkDB, with Firebase-compatible Realtime Database and Auth APIs. Its Dart client is [paribase](https://pub.dev/packages/paribase) |

## Community

Join us on [Discord](https://discord.gg/3X6bxTUdCM).

## Contributing

If you are interested in contributing to Angel3 framework please check out the [Contribution Guide](CONTRIBUTING.md).

### Development Setup

1. Fork [angel](https://github.com/dart-backend/angel) repository

2. Clone the project to local and create a new branch

   ```bash
   git clone https://github.com/<your_repo_name>/angel.git
   git checkout -b feature/<your_branch_name>
   ```

3. Download and install [Dart](https://dart.dev/get-dart). Minimum 3.14.0.

4. Install `melos` 8.11 or later

   ```bash
   dart pub global activate melos
   ```

5. Run `dart pub get` at the repository root to resolve all the packages in the workspace, or `melos exec "dart pub upgrade"` to upgrade them

6. Contribute changes to the desired packages. After changing a model or a code generator, regenerate the code in the affected packages:

   ```bash
   dart run build_runner build --delete-conflicting-outputs
   ```

7. Run `dart format`, `dart analyze` and `dart test` in each package you changed, from its directory. The tests of some packages need a running server, which their test setup describes: PostgreSQL (`orm_postgres`), MySQL or MariaDB (`orm_mysql`), MongoDB (`mongo`), RethinkDB (`rethinkdb`) and Redis (`redis`). Run the ORM tests with `dart test -j1`, as their test files share tables

8. Add an entry for each user-facing change to the `CHANGELOG.md` of its package, under `### Breaking changes in X.Y.Z`, `### New in X.Y.Z` or `### Fixes in X.Y.Z`, and use [Conventional Commits](https://www.conventionalcommits.org/) for commit messages

## Donation & Support

If you like this project and are interested in supporting its development work, you are welcome to make a donation via the following links.

* [![GitHub Sponsor](https://img.shields.io/static/v1?label=Sponsor&message=%E2%9D%A4&logo=GitHub&color=%23fe8e86)](https://github.com/sponsors/dukefirehawk)
* [Paypal Donation](https://paypal.me/dukefirehawk?country.x=MY&locale.x=en_US)

### Paid Support

We offer professional paid support for teams and developers using `Angel3` framework. Our support services are designed to help you build faster, deploy with confidence, and scale reliably, whether you’re just getting started or running the framework in production. The fund collected will go into continued improvements of the framework.

#### What we can help with

* Architecture and best-practice guidance
* Framework setup, configuration, and upgrades
* Debugging runtime, performance, or build issues
* Production readiness (scaling, monitoring, deployment)
* Code reviews and design feedback
* Custom feature guidance and extensions

#### Who this is for

* Teams using or planning to use `Angel3` in production
* Developers who want expert guidance from people who maintain the framework
* Migration from other Dart or non-Dart frameworks

#### Support options

We offer flexible plans depending on your needs:

* Hourly support for one-off issues
* Monthly retainers for ongoing help
* Consulting sessions for architecture and planning

Support is available via email, chat, and scheduled calls.

#### Why paid support?

Paid support ensures you get reliable, professional assistance when it matters most.

#### Get in touch

If you’re interested in paid support, contact us at <dukefirehawk.apps@gmail.com> with your contact and use cases. We will get back within 24 hours.
