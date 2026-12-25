library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show BytesBuilder;
import 'dart:io'
    show
        Cookie,
        HeaderValue,
        HttpException,
        HttpHeaders,
        HttpSession,
        InternetAddress,
        X509Certificate;

import 'package:angel3_container/angel3_container.dart';
import 'package:angel3_http_exception/angel3_http_exception.dart';
import 'package:http_parser/http_parser.dart';
import 'package:belatuk_http_server/belatuk_http_server.dart';
import 'package:meta/meta.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:collection/collection.dart';
import 'package:logging/logging.dart';

import 'metadata.dart';
import 'response_context.dart';
import 'routable.dart';
import 'server.dart' show Angel;
import 'quality_list.dart';
import '../util.dart';
import 'annotation_handlers.dart';
import 'around.dart' show runHandlers;
import 'bad_request.dart';

part 'injection.dart';

/// A convenience wrapper around an incoming [RawRequest].
abstract class RequestContext<RawRequest> {
  /// Similar to [Angel.shutdownHooks], allows for logic to be executed
  /// when a [RequestContext] is done being processed.
  final _log = Logger('RequestContext');

  final List<FutureOr<void> Function()> shutdownHooks = [];

  String? _extensionCache;
  List<String>? _acceptRanges;
  bool? _acceptsAllCache;
  Map<String, dynamic>? _queryParameters;
  Object? _bodyObject;
  bool _hasParsedBody = false, _closed = false;

  /// Whether [parseBody] failed, after which the body getters return an empty
  /// body (e.g. to an error handler), and [parseBody] fails again.
  bool _bodyParseFailed = false;

  /// Whether the body getters can be read.
  bool get _bodyReadable => _hasParsedBody || _bodyParseFailed;
  Map<String, dynamic> _bodyFields = {};
  Map<String, List<String>> _bodyFieldsAll = const {};
  List _bodyList = [];
  List<UploadedFile> _uploadedFiles = <UploadedFile>[];
  MediaType _contentType = MediaType('text', 'plain');

  /// The underlying [RawRequest] provided by the driver.
  RawRequest get rawRequest;

  /// Additional params to be passed to services.
  final Map<String, dynamic> serviceParams = {};

  /// The [Angel] instance that is responding to this request.
  Angel? app;

  /// The largest request body, in bytes, that [parseBody] will read;
  /// `null` means unlimited. Larger bodies are rejected with a 413 error.
  ///
  /// Defaults to [Angel.maxBodySize]. Middleware can raise it for a single
  /// route (e.g. a file upload) by setting it before the body is parsed.
  late int? maxBodySize = app?.maxBodySize;

  /// Any cookies sent with this request.
  List<Cookie> get cookies => <Cookie>[];

  /// All HTTP headers sent with this request.
  HttpHeaders? get headers;

  /// The requested hostname.
  String get hostname => 'localhost';

  /// The IoC container that can be used to provide functionality to produce
  /// objects of a given type.
  ///
  /// This is a *child* of the container found in `app`.
  Container? get container;

  /// The user's IP.
  String get ip => remoteAddress.address;

  /// This request's HTTP method.
  ///
  /// This may have been processed by an override. See [originalMethod] to get the real method.
  String get method => 'GET';

  /// The original HTTP verb sent to the server.
  String get originalMethod => 'GET';

  /// The content type of an incoming request.
  MediaType get contentType {
    if (headers?.contentType != null) {
      try {
        _contentType = MediaType.parse(headers!.contentType.toString());
      } catch (e) {
        _log.warning(
          'Invalid media type [${headers!.contentType.toString()}]',
          e,
        );
      }
    }
    return _contentType;
  }

  /// The URL parameters extracted from the request URI.
  Map<String, dynamic> params = <String, dynamic>{};

  /// The requested path.
  String get path => '';

  /// Is this an **XMLHttpRequest**?
  bool get isXhr {
    return headers?.value('X-Requested-With')?.trim().toLowerCase() ==
        'xmlhttprequest';
  }

  /// The remote address requesting this resource.
  InternetAddress get remoteAddress;

  /// The certificate that the client presented in the TLS handshake of this
  /// request's connection (mutual TLS), or `null` if it presented none.
  ///
  /// A server only asks for one if it was started with
  /// `requestClientCertificate: true`, as by `AngelHttp.fromSecurityContext`
  /// or `AngelHttp2`. The certificate has been verified against the trusted
  /// certificates of the server's `SecurityContext`, as by
  /// `setClientAuthorities` or `setTrustedCertificates`; a client whose
  /// certificate does not verify fails the handshake, and never reaches the
  /// app. A context that trusts more than the CAs of your clients, such as
  /// one of `withTrustedRoots: true`, accepts any certificate that they
  /// sign, so check the certificate's issuer or subject as well.
  ///
  /// Behind a reverse proxy that terminates TLS, this is `null`: the
  /// certificate, if any, is of the proxy's connection to the client.
  ///
  /// `null` for a request of no TLS connection, as of a test or a driver
  /// that does not know one.
  X509Certificate? get clientCertificate => null;

  /// The user's HTTP session.
  HttpSession? get session;

  /// The [Uri] instance representing the path this request is responding to.
  Uri? get uri;

  /// The [Stream] of incoming binary data sent from the client.
  Stream<List<int>>? get body;

  /// Returns `true` if [parseBody] has been called so far.
  bool get hasParsedBody => _hasParsedBody;

  /// Returns a *mutable* [Map] of the fields parsed from the request [body].
  ///
  /// Of a JSON object, it is the same map as [bodyAsObject], which a service
  /// reads: a change that a middleware makes to it, as to remove a field that
  /// a client may not set, applies to both.
  ///
  /// Note that [parseBody] must be called first.
  Map<String, dynamic> get bodyAsMap {
    if (!_bodyReadable) {
      throw StateError('The request body has not been parsed yet.');
    }
    // else if (_bodyFields == null) {
    //  throw StateError('The request body, $_bodyObject, is not a Map.');
    //}

    return _bodyFields;
  }

  /// Every value of each field of a form body, `x-www-form-urlencoded` or
  /// the text parts of `multipart/form-data`, in the order given, as
  /// [Uri.queryParametersAll] is of the query: where [bodyAsMap] keeps only
  /// the last value of a field given more than once, this keeps them all,
  /// so that such a field can be read, or refused. Unmodifiable.
  ///
  /// Empty for any other body, such as JSON, whose repeated keys are not
  /// kept by its parser, or one set with [bodyAsObject].
  ///
  /// It is of the body as it was parsed: a change that a handler or
  /// middleware makes to [bodyAsMap], which is mutable, is not seen here.
  ///
  /// Note that [parseBody] must be called first.
  Map<String, List<String>> get bodyFieldsAll {
    if (!_bodyReadable) {
      throw StateError('The request body has not been parsed yet.');
    }
    return _bodyFieldsAll;
  }

  /// This setter allows you to explicitly set the request body **exactly once**.
  ///
  /// Use this if the format of the body is not natively parsed by Angel.
  set bodyAsMap(Map<String, dynamic>? value) => bodyAsObject = value;

  /// Returns a *mutable* [List] parsed from the request [body].
  ///
  /// Note that [parseBody] must be called first.
  List? get bodyAsList {
    if (!_bodyReadable) {
      throw StateError('The request body has not been parsed yet.');
    } else if (_bodyObject is! List) {
      throw StateError('The request body, $_bodyObject, is not a List.');
    }

    return _bodyList;
  }

  /// This setter allows you to explicitly set the request body **exactly once**.
  ///
  /// Use this if the format of the body is not natively parsed by Angel.
  set bodyAsList(List? value) => bodyAsObject = value;

  /// Returns the parsed request body, whatever it may be (typically a [Map] or [List]).
  ///
  /// It is `null` for a body that is not JSON, unless it was set: the fields
  /// of a form are in [bodyAsMap] alone.
  ///
  /// Note that [parseBody] must be called first.
  Object? get bodyAsObject {
    if (!_bodyReadable) {
      throw StateError('The request body has not been parsed yet.');
    }

    return _bodyObject;
  }

  /// This setter allows you to explicitly set the request body **exactly once**.
  ///
  /// Use this if the format of the body is not natively parsed by Angel.
  set bodyAsObject(Object? value) {
    if (_bodyObject != null) {
      throw StateError(
        'The request body has already been parsed/set, and cannot be overwritten.',
      );
    } else {
      if (value is List) _bodyList = value;
      if (value is Map<String, dynamic>) _bodyFields = value;
      _bodyObject = value;
      _hasParsedBody = true;
    }
  }

  /// Returns a *mutable* map of the files parsed from the request [body].
  ///
  /// Note that [parseBody] must be called first.
  List<UploadedFile>? get uploadedFiles {
    if (!_bodyReadable) {
      throw StateError('The request body has not been parsed yet.');
    }

    return _uploadedFiles;
  }

  /// Returns a *mutable* map of the fields contained in the query.
  ///
  /// Throws a 400 [AngelHttpException], which is a [FormatException] too, if
  /// the query cannot be decoded, as of a bad percent-encoding.
  Map<String, dynamic> get queryParameters =>
      _queryParameters ??= readClientInput<Map<String, dynamic>>(
        'query string',
        () => Map<String, dynamic>.from(uri?.queryParameters ?? {}),
      );

  /// Returns the file extension of the requested path, if any.
  ///
  /// Includes the leading `.`, if there is one.
  String get extension => _extensionCache ??= p.extension(uri?.path ?? '');

  /// Returns `true` if the client's `Accept` header indicates that the given [contentType] is considered a valid response.
  ///
  /// You cannot provide a `null` [contentType].
  /// Without an `Accept` header, every type is accepted. Otherwise
  /// [contentType] must match one of the header's media ranges: exactly,
  /// through a type wildcard (`text/*` accepts `text/html`), or through
  /// `*/*`. Ranges with `q=0` (explicitly unacceptable) never match.
  /// To ignore the `*/*` wildcard, pass [strict] as `true`.
  ///
  /// [contentType] can be either of the following:
  /// * A [MediaType], whose `mimeType` is used.
  /// * Any other Dart value, whose `toString()` is used (parameters such as
  ///   `; charset=utf-8` are ignored).
  bool accepts(Object? contentType, {bool strict = false}) {
    var contentTypeString = contentType is MediaType
        ? contentType.mimeType
        : contentType?.toString();

    // Change to assert
    if (contentTypeString == null) {
      _log.severe('RequestContext.accepts is null');
      throw ArgumentError(
        'RequestContext.accepts expects the `contentType` parameter to NOT be null.',
      );
    }

    var accepted = _acceptedRanges;
    if (accepted == null) return true;

    var wanted = contentTypeString.split(';').first.trim().toLowerCase();
    if (wanted == '*/*') return !strict && accepted.contains('*/*');

    var slash = wanted.indexOf('/');
    var type = slash == -1 ? wanted : wanted.substring(0, slash);

    // A more specific range rejected with q=0 beats a wildcard (RFC 9110).
    var rejected = _rejectedRanges!;
    if (rejected.contains(wanted)) return false;
    if (rejected.contains('$type/*') && !accepted.contains(wanted)) {
      return false;
    }

    for (var range in accepted) {
      if (range == '*/*') {
        if (!strict) return true;
      } else if (range == wanted) {
        return true;
      } else if (range.endsWith('/*') &&
          range.substring(0, range.length - 2) == type) {
        return true;
      }
    }
    return false;
  }

  /// The media ranges of the `Accept` header, lowercased and without
  /// parameters, excluding those with `q=0`; `null` without the header.
  List<String>? get _acceptedRanges {
    var cached = _acceptRanges;
    if (cached != null) return cached;

    var values = headers?['accept'];
    if (values == null || values.isEmpty) return null;

    var (:accepted, :rejected) = parseQualityList(values.join(','));
    _rejectedRanges = rejected;
    return _acceptRanges = accepted;
  }

  /// The ranges of the `Accept` header rejected with `q=0`; set with
  /// [_acceptedRanges].
  Set<String>? _rejectedRanges;

  /// Returns as `true` if the client's `Accept` header indicates that it will accept any response content type.
  bool get acceptsAll => _acceptsAllCache ??= accepts('*/*');

  /// Shorthand for deserializing [bodyAsMap], using some transformer function [f].
  ///
  /// A [FormatException] that [f] fails with, as a serializer's of a missing
  /// field, is of the client's body: it becomes a 400 [AngelHttpException],
  /// which is a [FormatException] too.
  Future<T> deserializeBody<T>(
    FutureOr<T> Function(Map?) f, {
    Encoding encoding = utf8,
  }) async {
    await parseBody(encoding: encoding);
    try {
      return await f(bodyAsMap);
    } on AngelHttpException {
      rethrow;
    } on FormatException catch (e, st) {
      Error.throwWithStackTrace(badRequestOf('request body', e, st), st);
    }
  }

  /// Shorthand for decoding [bodyAsMap], using some [codec].
  Future<T> decodeBody<T>(Codec<T, Map?> codec, {Encoding encoding = utf8}) =>
      deserializeBody(codec.decode, encoding: encoding);

  /// Manually parses the request body, if it has not already been parsed.
  ///
  /// Throws a 413 [AngelHttpException] if the body is larger than
  /// [maxBodySize], and a 400 one, which is a [FormatException] too, if it
  /// does not parse, as JSON that is not, or text that is not of [encoding].
  Future<void> parseBody({Encoding encoding = utf8}) {
    if (_hasParsedBody) return Future.value();
    // The body can only be read once, so calls made while it is being parsed
    // wait for that parse, and after a failure every call fails the same way.
    return _parsing ??= _parseBody(encoding).then(
      (_) {
        _hasParsedBody = true;
      },
      onError: (Object e, StackTrace st) {
        // What was read before the failure is not kept.
        _bodyParseFailed = true;
        _bodyObject = null;
        _bodyFields = {};
        _bodyFieldsAll = const {};
        _bodyList = [];
        _uploadedFiles = [];
        if (e is FormatException && e is! AngelHttpException) {
          Error.throwWithStackTrace(badRequestOf('request body', e, st), st);
        }
        Error.throwWithStackTrace(e, st);
      },
    );
  }

  Future<void>? _parsing;

  Future<void> _parseBody(Encoding encoding) async {
    var contentBody = body ?? Stream.empty();
    var limit = maxBodySize;
    if (limit != null) {
      // Reject early when the client declares an oversized body, and
      // also count the bytes, since Content-Length may be absent or wrong.
      var declared = headers?.contentLength ?? -1;
      if (declared > limit) throw _bodyTooLarge(limit);
      contentBody = _limitBody(contentBody, limit);
    }

    if (contentType.type == 'application' && contentType.subtype == 'json') {
      _uploadedFiles = [];

      var parsed = (_bodyObject = await encoding.decoder
          .bind(contentBody)
          .join()
          .then(json.decode));

      if (parsed is Map) {
        // The same map as [bodyAsObject], not a copy: a service reads that
        // one, so a middleware that filters [bodyAsMap] filters both.
        _bodyFields = parsed is Map<String, dynamic>
            ? parsed
            : (_bodyObject = Map<String, dynamic>.from(parsed));
      } else if (parsed is List) {
        _bodyList = parsed;
      }
    } else if (contentType.type == 'application' &&
        contentType.subtype == 'x-www-form-urlencoded') {
      _uploadedFiles = [];
      var parsed = await encoding.decoder.bind(contentBody).join().then((s) {
        try {
          return _splitQueryStringAll(s, encoding);
        } on ArgumentError catch (e) {
          // e.g. invalid percent-encoding
          throw AngelHttpException.badRequest(
            message: 'Invalid form body: ${e.message}',
          );
        }
      });
      _bodyFieldsAll = _unmodifiableAll(parsed);
      // Of the last value of each, as Uri.splitQueryString gives.
      _bodyFields = {
        for (var MapEntry(:key, :value) in parsed.entries) key: value.last,
      };
    } else if (contentType.type == 'multipart' &&
        contentType.subtype == 'form-data' &&
        contentType.parameters.containsKey('boundary')) {
      var boundary = contentType.parameters['boundary'] ?? '';
      var transformer = MimeMultipartTransformer(boundary);
      _bodyFields = {};
      _uploadedFiles = [];

      // Text values are read here but awaited after the loop: awaiting one
      // inside it would hang on a truncated body, whose error arrives on the
      // stream of parts while the part being read never ends.
      var values = <(String, Future<String>)>[];
      try {
        await for (var mime in transformer.bind(_CatchingStream(contentBody))) {
          // A part with a filename is a file, even with a text Content-Type
          // (e.g. text/csv), so keep its bytes rather than decoding them.
          bool isFile;
          HttpMultipartFormData part;
          try {
            // Decided from Content-Disposition alone, so a file part is read
            // as bytes without parsing its (client-supplied) Content-Type.
            isFile = _isFilePart(mime);
            part = HttpMultipartFormData.parse(
              isFile ? _BinaryPart(mime) : mime,
              defaultEncoding: encoding,
            );
          } on HttpException catch (e) {
            // e.g. a part without, or with a malformed, Content-Disposition
            throw AngelHttpException.badRequest(
              message: 'Invalid multipart body: ${e.message}',
            );
          }
          // RFC 7578, section 4.2, requires form-data, whose case does not
          // matter (RFC 2183, section 2), and a name of every part.
          if (part.contentDisposition.value.toLowerCase() != 'form-data') {
            throw AngelHttpException.badRequest(
              message:
                  'Invalid multipart body: the Content-Disposition of a part '
                  'is not form-data.',
            );
          }
          var name = part.contentDisposition.parameters['name'];
          if (name == null) {
            throw AngelHttpException.badRequest(
              message:
                  'Invalid multipart body: the Content-Disposition of a part '
                  'has no name.',
            );
          }
          if (part.isBinary) {
            _uploadedFiles.add(
              UploadedFile(
                part,
                contentType: isFile ? mime.headers['content-type'] : null,
              ),
            );
          } else if (part.isText) {
            var value = part.join();
            // Handled now, so a failure is not reported as uncaught when
            // an earlier one ends parsing first; awaiting it still throws.
            value.ignore();
            values.add((name, value));
          }
        }
      } on MimeMultipartException catch (e) {
        // e.g. a body cut off before its closing boundary, or of a part with
        // a malformed header
        throw AngelHttpException.badRequest(
          message: 'Invalid multipart body: ${e.message}',
        );
      }
      var all = <String, List<String>>{};
      for (var (key, value) in values) {
        var text = await value;
        _bodyFields[key] = text;
        (all[key] ??= []).add(text);
      }
      _bodyFieldsAll = _unmodifiableAll(all);
    } else {
      _bodyFields = {};
      _uploadedFiles = [];
    }
  }

  /// The fields of the form [query], of every value of each, as
  /// [Uri.splitQueryString] parses them: of an element of no `=`, a value
  /// of `''`, and none of an empty key.
  static Map<String, List<String>> _splitQueryStringAll(
    String query,
    Encoding encoding,
  ) {
    String decode(String s) => Uri.decodeQueryComponent(s, encoding: encoding);
    var all = <String, List<String>>{};
    for (var element in query.split('&')) {
      var index = element.indexOf('=');
      if (index == -1) {
        if (element.isNotEmpty) (all[decode(element)] ??= []).add('');
      } else if (index != 0) {
        (all[decode(element.substring(0, index))] ??= []).add(
          decode(element.substring(index + 1)),
        );
      }
    }
    return all;
  }

  static Map<String, List<String>> _unmodifiableAll(
    Map<String, List<String>> all,
  ) => Map.unmodifiable({
    for (var MapEntry(:key, :value) in all.entries)
      key: List<String>.unmodifiable(value),
  });

  static bool _isFilePart(MimeMultipart part) {
    var disposition = part.headers['content-disposition'];
    return disposition != null &&
        HeaderValue.parse(
          disposition,
          preserveBackslash: true,
        ).parameters.containsKey('filename');
  }

  static AngelHttpException _bodyTooLarge(int limit) => AngelHttpException(
    statusCode: 413,
    message: 'Request body exceeds the limit of $limit bytes.',
  );

  static Stream<List<int>> _limitBody(
    Stream<List<int>> body,
    int limit,
  ) async* {
    var total = 0;
    await for (var chunk in body) {
      total += chunk.length;
      if (total > limit) throw _bodyTooLarge(limit);
      yield chunk;
    }
  }

  /// Disposes of all resources.
  @mustCallSuper
  Future<void> close() {
    if (!_closed) {
      _closed = true;
      _acceptsAllCache = null;
      _acceptRanges = null;
      serviceParams.clear();
      params.clear();
      // Most requests have no hooks, and need no Future.forEach.
      if (shutdownHooks.isNotEmpty) {
        return Future.forEach(shutdownHooks, (dynamic hook) => hook());
      }
    }
    return completed();
  }
}

/// Reads information about a binary chunk uploaded to the server.
class UploadedFile {
  /// The underlying `form-data` item.
  final HttpMultipartFormData formData;
  final log = Logger('UploadedFile');

  MediaType _contentType = MediaType('multipart', 'form-data');

  /// The part's own `Content-Type`, when [formData] was parsed as binary
  /// regardless of it.
  final String? _rawContentType;

  /// Pass [contentType] to report it instead of [formData]'s.
  UploadedFile(this.formData, {String? contentType})
    : _rawContentType = contentType;

  /// Returns the binary stream from [formData].
  Stream<List<int>> get data => formData.cast<List<int>>();

  /// The filename associated with the data on the user's system.
  /// Returns [:null:] if not present.
  String? get filename => formData.contentDisposition.parameters['filename'];

  /// The name of the field associated with this data.
  /// Returns [:null:] if not present.
  String? get name => formData.contentDisposition.parameters['name'];

  /// The parsed [:Content-Type:] header of the [:HttpMultipartFormData:].
  /// Returns [:null:] if not present.
  //MediaType get contentType => _contentType ??= (formData.contentType == null
  //    ? null
  //    : MediaType.parse(formData.contentType.toString()));

  MediaType get contentType {
    var raw = _rawContentType ?? formData.contentType?.toString();
    if (raw != null) {
      try {
        _contentType = MediaType.parse(raw);
      } catch (e) {
        log.warning('Invalue media type [$raw]', e);
      }
    }

    return _contentType;
  }

  /// The parsed [:Content-Transfer-Encoding:] header of the
  /// [:HttpMultipartFormData:]. This field is used to determine how to decode
  /// the data. Returns [:null:] if not present.
  HeaderValue? get contentTransferEncoding => formData.contentTransferEncoding;

  /// Reads the contents of the file into a single linear buffer.
  ///
  /// Note that this leads to holding the whole file in memory, which might
  /// not be ideal for large files.w
  Future<List<int>> readAsBytes() {
    return data
        .fold<BytesBuilder>(BytesBuilder(), (bb, out) => bb..add(out))
        .then((bb) => bb.takeBytes());
  }

  /// Reads the contents of the file as [String], using the given [encoding].
  ///
  /// Fails with a [BadRequestFormatException], a `400`, if the file is not of
  /// that encoding.
  Future<String> readAsString({Encoding encoding = utf8}) async {
    try {
      return await encoding.decoder.bind(data).join();
    } on AngelHttpException {
      rethrow;
    } on FormatException catch (e, st) {
      Error.throwWithStackTrace(badRequestOf('uploaded file', e, st), st);
    }
  }
}

/// [_source], whose listener is given what its own `onData` throws as an error
/// of the stream: the [MimeMultipartTransformer] parses in it, and what it
/// throws of a malformed body would else be uncaught, and its stream of parts
/// never end.
class _CatchingStream extends Stream<List<int>> {
  final Stream<List<int>> _source;

  _CatchingStream(this._source);

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _source.listen(
    onData == null || onError == null
        ? onData
        : (data) {
            try {
              onData(data);
            } catch (e, st) {
              if (onError is void Function(Object, StackTrace)) {
                onError(e, st);
              } else {
                (onError as void Function(Object))(e);
              }
            }
          },
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
}

/// A multipart part presented as `application/octet-stream`, so
/// [HttpMultipartFormData.parse] keeps its bytes.
class _BinaryPart extends Stream<List<int>> implements MimeMultipart {
  final MimeMultipart _part;

  @override
  final Map<String, String> headers;

  _BinaryPart(this._part)
    : headers = {..._part.headers, 'content-type': 'application/octet-stream'};

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _part.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
}
