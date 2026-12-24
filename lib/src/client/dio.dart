part of 'client.dart';

/// Thin wrapper around a [Dio] instance that injects WebDAV-specific behaviour
/// such as automatic auth retries, base URL resolution, per-request header and
/// timeout merging, and RFC 4918 error translation without mutating [dio].
class _WdDio {
  final WebdavClient client;
  final Dio dio;

  /// Use [dio] when supplied, or create a default [Dio] instance.
  _WdDio({required this.client, Dio? dio}) : dio = dio ?? Dio();

  /// Issue an HTTP request using WebDAV-aware defaults.
  ///
  /// - Resolves relative [path] entries against [WebdavClient.url].
  /// - Merges headers and timeouts per request with precedence:
  ///   per-request [Options] > [WebdavClient.webdavOptions] > [Dio.options].
  /// - Injects Authorization headers via the configured [Auth] strategy.
  /// - Composes [RequestOptions] and strips dropped/sensitive redirect headers
  ///   before calling [Dio.fetch], without installing interceptors on [dio].
  /// - Retries 401 responses once when a Digest challenge is received.
  /// - Preserves the raw [Response] so higher-level helpers can perform
  ///   RFC-specific validation.
  Future<Response<T>> req<T>(
    String method,
    String path, {
    dynamic data,
    Function(Options)? optionsHandler,
    ProgressCallback? onSendProgress,
    ProgressCallback? onReceiveProgress,
    CancelToken? cancelToken,
    int redirectCount = 0,
    int authRetryCount = 0,
    bool stripSensitiveRedirectHeaders = false,
    Set<String> droppedHeaders = const <String>{},
  }) async {
    if (cancelToken != null && cancelToken.isCancelled) {
      throw cancelToken.cancelError!;
    }

    // Per-request options.
    final options = Options(method: method, headers: <String, dynamic>{});
    if (optionsHandler != null) {
      optionsHandler(options);
    }

    // Merge headers with precedence: per-request > WebdavOptions > dio.options.
    // `options.compose(dio.options, ...)` handles merging over `dio.options`,
    // so we layer `perRequestHeaders` over `client.webdavOptions.headers` here.
    final mergedHeaders = _mergeHeaders(
      client.webdavOptions.headers,
      options.headers,
    );
    options.headers = mergedHeaders;

    // Apply WebdavOptions timeouts as fallback when not set per request;
    // unset (null) timeouts fall through to `dio.options` in `compose()`.
    final wdOptions = client.webdavOptions;
    options.connectTimeout ??= wdOptions.connectTimeout;
    options.sendTimeout ??= wdOptions.sendTimeout;
    options.receiveTimeout ??= wdOptions.receiveTimeout;

    // Enforce WebDAV redirect and status handling per request so a shared or
    // customized Dio instance is neither mutated nor able to bypass retries.
    options.followRedirects = false;
    options.validateStatus = (status) => true;

    final uri = Uri.parse(client.absoluteUrl(path));
    final effectiveMethod =
        ((options.method == null || options.method!.isEmpty)
                ? method
                : options.method!)
            .toUpperCase();
    options.method = effectiveMethod;

    // Authorization: Basic/Bearer are independent of path/method rewrites so
    // they can be attached before `compose()`. Digest signs the transmitted
    // method, request-target URI, and (for auth-int) body, so when DigestAuth
    // is active we sign in a trailing interceptor on an ephemeral `_SigningDio`
    // delegate that runs after all caller request interceptors without mutating
    // the caller's `Dio`.
    final signDigestAfterInterceptors =
        !stripSensitiveRedirectHeaders && client.auth is DigestAuth;
    if (!stripSensitiveRedirectHeaders && !signDigestAfterInterceptors) {
      final requestTarget = _requestTarget(uri);
      final authStr = client.auth.authorize(
        effectiveMethod,
        requestTarget,
        body: _digestBody(data),
      );
      if (authStr != null) {
        _setHeaderCaseInsensitive(mergedHeaders, 'authorization', authStr);
      }
    }

    // Explicit null header values mean "omit this header". Remove them before
    // `compose()` so a `Content-Type: null` header does not collide with
    // `dio.options.contentType` inside Dio's `RequestOptions` constructor.
    final nullDropped = <String>{};
    mergedHeaders.removeWhere((key, value) {
      if (value == null) {
        final lower = key.toLowerCase();
        if (lower != Headers.contentTypeHeader || options.contentType == null) {
          nullDropped.add(lower);
        }
        return true;
      }
      return false;
    });

    final requestOptions = options.compose(
      dio.options,
      uri.toString(),
      data: data,
      onSendProgress: onSendProgress,
      onReceiveProgress: onReceiveProgress,
      cancelToken: cancelToken,
      sourceStackTrace: StackTrace.current,
    );
    // WebdavClient always resolves against its own `url`; never inherit
    // `baseUrl` or `queryParameters` from a shared Dio (which would break
    // Digest URI signing, hijack relative URLs, or leak params cross-origin).
    requestOptions
      ..baseUrl = ''
      ..queryParameters.clear();

    final effectiveDropped = <String>{
      ...droppedHeaders,
      ...nullDropped,
      if (stripSensitiveRedirectHeaders) ..._sensitiveRedirectHeaders,
    };
    if (effectiveDropped.isNotEmpty) {
      final keys = requestOptions.headers.keys
          .where((key) => effectiveDropped.contains(key.toLowerCase()))
          .toList();
      keys.forEach(requestOptions.headers.remove);
      if (effectiveDropped.contains(Headers.contentTypeHeader)) {
        requestOptions.contentType = null;
      }
    }

    final hasIfHeader = requestOptions.headers.entries.any(
      (entry) =>
          entry.key.toLowerCase() == 'if' &&
          entry.value != null &&
          entry.value.toString().isNotEmpty,
    );
    if (hasIfHeader) {
      final hasCacheControl = requestOptions.headers.keys.any(
        (key) => key.toLowerCase() == 'cache-control',
      );
      if (!hasCacheControl) {
        requestOptions.headers['Cache-Control'] = 'no-cache';
      }
      final hasPragma = requestOptions.headers.keys.any(
        (key) => key.toLowerCase() == 'pragma',
      );
      if (!hasPragma) {
        requestOptions.headers['Pragma'] = 'no-cache';
      }
    }

    // Dispatch via `dio.fetch` rather than `dio.requestUri` so stripped
    // headers cannot be re-merged from `dio.options` without installing an
    // interceptor. Note that `DioMixin.fetch` does not check Dio's private
    // `_closed` flag before running interceptors/adapter.
    final omitImpliedContentType = effectiveDropped.contains(
      Headers.contentTypeHeader,
    );
    final Response<T> resp;
    if (signDigestAfterInterceptors || omitImpliedContentType) {
      final dispatchDio = _DispatchDio(
        dio,
        omitImpliedContentType: omitImpliedContentType,
        trailingInterceptor: signDigestAfterInterceptors
            ? InterceptorsWrapper(
                onRequest: (options, handler) {
                  final authStr = client.auth.authorize(
                    options.method.toUpperCase(),
                    _requestTarget(options.uri),
                    body: _digestBody(options.data),
                  );
                  if (authStr != null) {
                    _setHeaderCaseInsensitive(
                      options.headers,
                      'authorization',
                      authStr,
                    );
                  }
                  handler.next(options);
                },
              )
            : null,
      );
      try {
        resp = await dispatchDio.fetch<T>(requestOptions);
      } on DioException catch (e) {
        if (e.error is WebdavException) {
          throw e.error as WebdavException;
        }
        rethrow;
      }
    } else {
      resp = await dio.fetch<T>(requestOptions);
    }

    if (resp.statusCode == 401) {
      await _drainResponseData(resp.data);
      // Do not answer auth challenges from a cross-origin redirect target or
      // overwrite the origin client's Digest state with a third-party nonce.
      if (stripSensitiveRedirectHeaders) {
        throw WebdavException.fromResponse(resp);
      }
      final w3AHeaders = resp.headers[Headers.wwwAuthenticateHeader];

      if (w3AHeaders != null && w3AHeaders.isNotEmpty) {
        final challenges = parseAuthChallenges(w3AHeaders);
        final authType = challenges.firstOrNull?.scheme;
        bool offers(String scheme) => challenges.any((c) => c.scheme == scheme);
        switch (client.auth) {
          case final DigestAuth digestAuth:
            final digestHeader = _pickDigestChallenge(challenges);
            if (digestHeader == null && offers('digest')) {
              throw WebdavException(
                message:
                    'Digest auth failed, no supported algorithm or qop '
                    'offered',
                statusCode: 401,
                response: resp,
              );
            }
            if (digestHeader != null) {
              if (authRetryCount >= 1) {
                throw WebdavException(
                  message: 'Digest authentication failed after retry',
                  statusCode: 401,
                  response: resp,
                );
              }
              // Stream bodies cannot be retried, so leave the client's auth
              // untouched rather than commit a challenge no retry used.
              if (data is Stream || resp.requestOptions.data is Stream) {
                throw WebdavException(
                  message:
                      'Cannot retry streamed request after 401; '
                      'use in-memory bytes for PUT requests that may require auth',
                  statusCode: 401,
                  response: resp,
                );
              }
              client.auth = DigestAuth(
                user: digestAuth.user,
                pwd: digestAuth.pwd,
                digestParts: DigestParts(digestHeader),
              );
              // Retry the request
              return req(
                method,
                path,
                data: data,
                optionsHandler: optionsHandler,
                onSendProgress: onSendProgress,
                onReceiveProgress: onReceiveProgress,
                cancelToken: cancelToken,
                redirectCount: redirectCount,
                authRetryCount: authRetryCount + 1,
                stripSensitiveRedirectHeaders: stripSensitiveRedirectHeaders,
                droppedHeaders: droppedHeaders,
              );
            }

          case final BasicAuth _:
            // Check if the server supports Basic auth
            if (offers('basic')) {
              throw WebdavException(
                message:
                    'Basic Auth failed, maybe invalid username or password',
                statusCode: 401,
                response: resp,
              );
            } else {
              // Server does not support Basic auth
              throw WebdavException(
                message: 'Basic Auth failed, server requires $authType auth',
                statusCode: 401,
                response: resp,
              );
            }

          case final BearerAuth _:
            if (offers('bearer')) {
              throw WebdavException(
                message: 'Bearer Auth failed, maybe invalid or expired token',
                statusCode: 401,
                response: resp,
              );
            } else {
              throw WebdavException(
                message: 'Bearer Auth failed, server requires $authType auth',
                statusCode: 401,
                response: resp,
              );
            }

          case final NoAuth _:
            throw WebdavException(
              message: 'Auth failed, server requires $authType auth',
              statusCode: 401,
              response: resp,
            );
        }
      }

      throw WebdavException.fromResponse(resp, 'Authentication failed');
    } else if (_isRedirectStatus(resp.statusCode)) {
      final locations = resp.headers['location'];
      if (locations != null && locations.isNotEmpty) {
        if (redirectCount >= 10) {
          await _drainResponseData(resp.data);
          throw WebdavException(
            message: 'Too many redirects',
            statusCode: resp.statusCode,
            statusMessage: resp.statusMessage,
            response: resp,
          );
        }
        final transmittedUri = resp.requestOptions.uri;
        final redirectPath = _resolveRedirectLocation(
          transmittedUri,
          locations.first,
        );
        // An unusable Location is handed back like a missing one.
        if (redirectPath == null) return resp;
        final redirectUri = Uri.parse(redirectPath);
        final transmittedMethod = resp.requestOptions.method;
        // A redirect that is not followed keeps its body for the caller.
        if (!_canRedirectTo(
          transmittedUri,
          redirectUri,
          resp.statusCode,
          transmittedMethod,
          hasBody: data != null || resp.requestOptions.data != null,
        )) {
          return resp;
        }
        await _drainResponseData(resp.data);
        // 307/308 preserve the request body — streams can't be replayed.
        if (resp.statusCode != 303 &&
            (data is Stream || resp.requestOptions.data is Stream)) {
          throw WebdavException(
            message:
                'Cannot follow redirect with streamed request body; '
                'use in-memory bytes for uploads that may be redirected',
            statusCode: resp.statusCode,
            statusMessage: resp.statusMessage,
            response: resp,
          );
        }
        // RFC 9110 §15.4.4: 303 turns everything but HEAD into a bodyless GET.
        final seeOther =
            resp.statusCode == 303 && transmittedMethod.toUpperCase() != 'HEAD';
        return req(
          seeOther ? 'GET' : transmittedMethod,
          redirectPath,
          data: seeOther ? null : data,
          optionsHandler: seeOther
              ? (Options options) {
                  optionsHandler?.call(options);
                  options.method = 'GET';
                }
              : optionsHandler,
          onSendProgress: onSendProgress,
          onReceiveProgress: onReceiveProgress,
          cancelToken: cancelToken,
          redirectCount: redirectCount + 1,
          authRetryCount: authRetryCount,
          // Once a hop left the origin, later hops must not restore secrets.
          stripSensitiveRedirectHeaders:
              stripSensitiveRedirectHeaders ||
              !sameOrigin(transmittedUri, redirectUri),
          droppedHeaders: seeOther
              ? {...droppedHeaders, ..._entityHeaders}
              : droppedHeaders,
        );
      }
      // No Location to follow: hand the response back so callers of the raw
      // `request` escape hatch still see it. High-level verbs turn it into a
      // 'No location header found' error via `_newResponseError`.
    }

    return resp;
  }

  /// Resolve a Location header against the URI that produced the redirect.
  String? _resolveRedirectLocation(Uri sourceUri, String location) {
    final trimmed = location.trim();
    if (trimmed.isEmpty) return null;
    try {
      return sourceUri.resolveUri(Uri.parse(trimmed)).toString();
    } on FormatException {
      return null;
    }
  }

  /// Decide whether an automatic redirect is safe for a WebDAV request.
  bool _canRedirectTo(
    Uri sourceUri,
    Uri targetUri,
    int? statusCode,
    String method, {
    bool hasBody = false,
  }) => canFollowRedirect(
    sourceUri,
    targetUri,
    statusCode,
    method,
    hasBody: hasBody,
  );

  /// Merge [override] headers onto [base] headers case-insensitively.
  Map<String, dynamic> _mergeHeaders(
    Map<String, dynamic> base,
    Map<String, dynamic>? override,
  ) {
    final merged = <String, dynamic>{};
    for (final entry in base.entries) {
      _setHeaderCaseInsensitive(merged, entry.key, entry.value);
    }
    if (override != null) {
      for (final entry in override.entries) {
        _setHeaderCaseInsensitive(merged, entry.key, entry.value);
      }
    }
    return merged;
  }

  void _setHeaderCaseInsensitive(
    Map<String, dynamic> headers,
    String key,
    dynamic value,
  ) {
    final lower = key.toLowerCase();
    headers.removeWhere((existing, _) => existing.toLowerCase() == lower);
    headers[key] = value;
  }

  /// Read an unsuccessful streamed response into a [WebdavException], so the
  /// connection is released and the error carries the body text.
  Future<WebdavException<String>> _streamResponseError(
    Response<ResponseBody> resp,
  ) async {
    final body = resp.data;
    final text = body == null
        ? null
        : await utf8.decoder
              .bind(body.stream)
              .join()
              .catchError((Object _) => '');
    return _newResponseError(
      Response<String>(
        data: text,
        requestOptions: resp.requestOptions,
        statusCode: resp.statusCode,
        statusMessage: resp.statusMessage,
        headers: resp.headers,
        redirects: resp.redirects,
        extra: resp.extra,
      ),
    );
  }

  /// Drain stream response bodies before retrying so connections can be reused.
  Future<void> _drainResponseData(Object? data) async {
    if (data is ResponseBody) {
      await data.stream.drain<void>();
    }
  }

  /// Return true for redirect statuses commonly emitted by WebDAV frontends.
  bool _isRedirectStatus(int? statusCode) => isRedirectStatus(statusCode);

  /// Extract the request-target string (`path?query`) used by auth schemes.
  String _requestTarget(Uri uri) {
    final path = uri.path.isEmpty ? '/' : uri.path;
    if (uri.hasQuery) {
      return '$path?${uri.query}';
    }
    return path;
  }

  String _serializeTimeoutHeader(
    int timeoutSeconds,
    List<LockTimeout> preferences,
  ) {
    if (preferences.isNotEmpty) {
      return preferences
          .map((pref) => pref.headerValue)
          .where((value) => value.isNotEmpty)
          .join(', ');
    }
    if (timeoutSeconds <= 0) {
      return 'Infinite';
    }
    return 'Second-$timeoutSeconds';
  }

  // OPTIONS
  /// Perform an OPTIONS request, preserving non-2xx statuses unless
  /// `allowNotFound` is supplied for discovery flows (RFC 4918 §7.7).
  Future<Response<void>> wdOptions(
    String path, {
    CancelToken? cancelToken,
    bool allowNotFound = false,
    Map<String, dynamic>? headers,
  }) async {
    final resp = await req(
      'OPTIONS',
      path,
      optionsHandler: (options) {
        if (headers != null && headers.isNotEmpty) {
          options.headers?.addAll(headers);
        }
        options.responseType = ResponseType.plain;
      },
      cancelToken: cancelToken,
    );

    final status = resp.statusCode ?? -1;
    final success = status >= 200 && status < 300;

    if (success || (allowNotFound && status == 404)) {
      return resp;
    }

    throw _newResponseError(resp);
  }

  // // quota
  // Future<Response> wdQuota(Client self, String dataStr,
  //     {CancelToken cancelToken}) {
  //   return req(self, 'PROPFIND', '/', data: utf8.encode(dataStr),
  //       optionsHandler: (options) {
  //     options.headers['depth'] = '0';
  //     options.headers['accept'] = 'text/plain';
  //   }, cancelToken: cancelToken);
  // }

  // PROPFIND
  /// PROPFIND per RFC 4918 §9.1 returning the raw XML body for parsing.
  Future<Response<String>> wdPropfind(
    String path,
    PropsDepth depth,
    String dataStr, {
    CancelToken? cancelToken,
    Map<String, dynamic>? headers,
  }) async {
    final resp = await req<String>(
      'PROPFIND',
      path,
      data: dataStr,
      optionsHandler: (options) {
        if (headers != null && headers.isNotEmpty) {
          options.headers?.addAll(headers);
        }
        options.headers?['depth'] = depth.value;
        if (!(options.headers?.keys.any(
              (key) => key.toLowerCase() == Headers.contentTypeHeader,
            ) ??
            false)) {
          options.headers?['content-type'] = 'application/xml;charset=UTF-8';
        }
        options.headers?['accept'] = 'application/xml,text/xml';
        options.headers?['accept-charset'] = 'utf-8';
        options.headers?['accept-encoding'] = '';

        options.responseType = ResponseType.plain;
      },
      cancelToken: cancelToken,
    );

    final status = resp.statusCode ?? 0;
    if (status < 200 || status >= 300) {
      throw _newResponseError(resp);
    }

    return resp;
  }

  /// MKCOL
  /// Create a new collection per RFC 4918 §9.3, optionally supplying WebDAV
  /// `If` conditions such as lock tokens.
  ///
  /// Per RFC 4918 §9.3.1, MKCOL can accept an XML request body to set
  /// initial properties on the newly created collection.
  Future<Response<void>> wdMkcol(
    String path, {
    dynamic data,
    CancelToken? cancelToken,
    String? ifHeader,
    Map<String, dynamic>? headers,
  }) {
    return req(
      'MKCOL',
      path,
      data: data,
      optionsHandler: (options) {
        if (headers != null && headers.isNotEmpty) {
          options.headers?.addAll(headers);
        }
        if (ifHeader != null && ifHeader.isNotEmpty) {
          options.headers?['If'] = ifHeader;
        }
        if (data != null &&
            !(options.headers?.keys.any(
                  (key) => key.toLowerCase() == Headers.contentTypeHeader,
                ) ??
                false)) {
          options.headers?['Content-Type'] = 'application/xml;charset=UTF-8';
        }
        options.responseType = ResponseType.plain;
      },
      cancelToken: cancelToken,
    );
  }

  /// HEAD
  /// Retrieve resource metadata without a response body, per RFC 4918 §9.4.
  Future<Response<void>> wdHead(
    String path, {
    Map<String, dynamic>? headers,
    CancelToken? cancelToken,
  }) {
    return req<void>(
      'HEAD',
      path,
      optionsHandler: (options) {
        if (headers != null && headers.isNotEmpty) {
          options.headers?.addAll(headers);
        }
        options.responseType = ResponseType.plain;
      },
      cancelToken: cancelToken,
    );
  }

  /// DELETE
  /// Remove resources as defined in RFC 4918 §9.6, returning raw 207 bodies so
  /// callers can inspect member failures.
  Future<Response<String>> wdDelete(
    String path, {
    CancelToken? cancelToken,
    String? ifHeader,
    Map<String, dynamic>? headers,
  }) {
    return req<String>(
      'DELETE',
      path,
      optionsHandler: (options) {
        options.headers ??= <String, dynamic>{};
        if (headers != null && headers.isNotEmpty) {
          options.headers?.addAll(headers);
        }
        options.headers?['Depth'] = 'infinity'; // RFC 4918 §9.6.1
        if (ifHeader != null && ifHeader.isNotEmpty) {
          options.headers?['If'] = ifHeader;
        }
        options.responseType = ResponseType.plain;
      },
      cancelToken: cancelToken,
    );
  }

  /// COPY or MOVE per RFC 4918 §9.8/§9.9.
  ///
  /// Handles automatic parent creation on 409 responses and inspects 207
  /// Multi-Status bodies to surface child failures inline with SabreDAV.
  Future<void> wdCopyMove(
    String oldPath,
    String newPath,
    bool isCopy,
    bool overwrite, {
    CancelToken? cancelToken,
    PropsDepth depth = PropsDepth.infinity,
    String? ifHeader,
    Map<String, dynamic>? headers,
    bool parentCreated = false,
  }) async {
    final method = isCopy ? 'COPY' : 'MOVE';
    final resp = await req(
      method,
      oldPath,
      optionsHandler: (options) {
        final destinationHeader = client.absoluteUrl(newPath);
        options.headers ??= <String, dynamic>{};
        if (headers != null && headers.isNotEmpty) {
          options.headers?.addAll(headers);
        }
        options.headers?['Destination'] = destinationHeader;
        options.headers?['Overwrite'] = overwrite ? 'T' : 'F';
        options.headers?['Depth'] = depth.value;
        if (ifHeader != null && ifHeader.isNotEmpty) {
          options.headers?['If'] = ifHeader;
        }
        options.responseType = ResponseType.plain;
      },
      cancelToken: cancelToken,
    );

    final status = resp.statusCode ?? -1;
    if (status == 207) {
      final responses = _parseXmlBody(resp, 'Multi-Status', parseMultiStatus);
      // RFC 4918 §9.8.5: a 207 means errors kept the operation from finishing,
      // so one naming no member cannot be read as success.
      final failures = responses.isEmpty
          ? ['$method reported Multi-Status without any member']
          : _memberFailures(responses);
      if (failures.isNotEmpty) {
        throw WebdavException(
          message: failures.join('; '),
          statusCode: status,
          statusMessage: resp.statusMessage,
          response: resp,
        );
      }
      return;
    } else if (status >= 200 && status < 300) {
      return;
    } else if (status == 409 && !parentCreated) {
      // The If header and conditions describe the source and destination,
      // not the intermediate collections.
      final createParent = _createParent(
        newPath,
        cancelToken: cancelToken,
        headers: parentMkcolHeaders(headers),
      );
      if (createParent == null) throw _newResponseError(resp);
      await createParent;
      return wdCopyMove(
        oldPath,
        newPath,
        isCopy,
        overwrite,
        cancelToken: cancelToken,
        depth: depth,
        ifHeader: ifHeader,
        headers: headers,
        parentCreated: true,
      );
    } else {
      throw _newResponseError(resp);
    }
  }

  /// Fetch a resource as in-memory bytes, following redirects when necessary.
  Future<Uint8List> wdReadWithBytes(
    String path, {
    Map<String, dynamic>? headers,
    void Function(int count, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final resp = await req(
      'GET',
      path,
      optionsHandler: (options) {
        if (headers != null && headers.isNotEmpty) {
          options.headers?.addAll(headers);
        }
        options.responseType = ResponseType.bytes;
      },
      onReceiveProgress: onProgress,
      cancelToken: cancelToken,
    );
    if (!_isSuccessfulReadStatus(resp.statusCode)) {
      throw _newResponseError(resp);
    }
    return resp.data as Uint8List;
  }

  /// read a file with stream
  /// Download a resource to [savePath], tracking progress for large responses.
  Future<void> wdReadWithStream(
    String path,
    String savePath, {
    Map<String, dynamic>? headers,
    void Function(int count, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    // Cancelling is the only way to make dio drop an unread body, so keep a
    // token of our own that follows the caller's.
    final bodyToken = CancelToken();
    cancelToken?.whenCancel.then((e) => bodyToken.cancel(e.error)).ignore();
    final resp = await req<ResponseBody>(
      'GET',
      path,
      optionsHandler: (options) {
        if (headers != null && headers.isNotEmpty) {
          options.headers?.addAll(headers);
        }
        options.responseType = ResponseType.stream;
      },
      cancelToken: bodyToken,
    );
    if (!_isSuccessfulReadStatus(resp.statusCode)) {
      throw await _streamResponseError(resp);
    }

    final respData = resp.data;
    if (respData == null) {
      throw _newResponseError(resp, 'Response data is null');
    }

    resp.headers = Headers.fromMap(respData.headers);

    final file = File(savePath);
    final RandomAccessFile fileReader;
    try {
      await file.create(recursive: true);
      fileReader = await file.open(mode: FileMode.write);
    } catch (_) {
      // Release the connection the unread body would otherwise hold.
      bodyToken.cancel('Local file could not be opened');
      rethrow;
    }

    //Create a Completer to notify the success/error state.
    final completer = Completer<Response<ResponseBody>>();
    final future = completer.future;
    var received = 0;

    // dio already bounds the gap between chunks with receiveTimeout.
    final stream = respData.stream;
    var compressed = false;
    var total = 0;
    final contentEncoding = resp.headers.value(Headers.contentEncodingHeader);
    if (contentEncoding != null) {
      // Any coding but identity changes the length of the decoded stream.
      compressed = contentEncoding
          .split(',')
          .map((coding) => coding.trim().toLowerCase())
          .any((coding) => coding.isNotEmpty && coding != 'identity');
    }
    if (compressed) {
      total = -1;
    } else {
      final contentLength = resp.headers.value(Headers.contentLengthHeader);
      if (contentLength != null) {
        final parsed = int.tryParse(contentLength);
        if (parsed != null) {
          total = parsed;
        }
      } else {
        total = -1;
      }
    }

    late StreamSubscription<Uint8List> subscription;
    Future<Null>? asyncWrite;
    // Shared so every path waits for the same close, and a cancel after a
    // successful download cannot delete it.
    Future<void>? closing;

    /// Close and remove the partial file. Never throws: the caller already
    /// gets the error that started the cleanup.
    Future<void> closeAndDelete({bool awaitWrite = true}) =>
        closing ??= () async {
          try {
            if (awaitWrite) await asyncWrite;
            await fileReader.close();
          } catch (_) {
            // Still delete below.
          }
          try {
            await file.delete();
          } catch (_) {
            // Already gone, or nothing more can be done.
          }
        }();

    void fail(Object error) {
      if (completer.isCompleted) return;
      completer.completeError(
        // Cancellation surfaces as dio's own error, as it always has.
        error is DioException && error.type == DioExceptionType.cancel
            ? error
            : WebdavException(
                message: error.toString(),
                statusCode: resp.statusCode,
                statusMessage: resp.statusMessage,
                response: resp,
              ),
      );
    }

    subscription = stream.listen(
      (data) {
        subscription.pause();
        asyncWrite = fileReader
            .writeFrom(data)
            .then((_) {
              received += data.length;
              onProgress?.call(received, total);
              if (cancelToken == null || !cancelToken.isCancelled) {
                subscription.resume();
              }
            })
            .catchError((Object err) async {
              try {
                await subscription.cancel();
                // This handler is part of asyncWrite, so it must not await it.
                await closeAndDelete(awaitWrite: false);
              } finally {
                fail(err);
              }
            });
      },
      onDone: () async {
        Object? closeError;
        await (closing ??= () async {
          try {
            await asyncWrite;
            await fileReader.close();
          } catch (err) {
            closeError = err;
            try {
              await file.delete();
            } catch (_) {
              // Report closeError regardless.
            }
          }
        }());
        if (closeError != null) {
          fail(closeError!);
        } else if (!completer.isCompleted) {
          completer.complete(resp);
        }
      },
      onError: (Object e) async {
        try {
          await closeAndDelete();
        } finally {
          fail(e);
        }
      },
      cancelOnError: true,
    );

    // A paused subscription never sees dio's cancel error, so finish here.
    cancelToken?.whenCancel.then((error) async {
      try {
        await subscription.cancel();
        await closeAndDelete();
      } finally {
        fail(error);
      }
    }).ignore();

    await future;
  }

  /// write a file with bytes
  /// Ensures the destination parent exists before issuing the PUT so clients
  /// get a single success/failure result rather than partial MKCOL chains.
  Future<void> wdWriteWithBytes(
    String path,
    Uint8List data, {
    Map<String, dynamic>? additionalHeaders,
    void Function(int count, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    // mkdir
    await _createParent(
      path,
      cancelToken: cancelToken,
      headers: parentMkcolHeaders(additionalHeaders),
    );

    final resp = await req(
      'PUT',
      path,
      data: data,
      optionsHandler: (options) {
        final headers = buildPutHeaders(
          contentLength: data.length,
          additionalHeaders: additionalHeaders,
        );
        options.headers?.addAll(headers);
        options.responseType = ResponseType.plain;
      },
      onSendProgress: onProgress,
      cancelToken: cancelToken,
    );

    final status = resp.statusCode;
    if (status == 200 || status == 201 || status == 204) {
      return;
    }
    throw _newResponseError(resp);
  }

  /// write a file with stream
  /// Streamed PUT variant mirroring [wdWriteWithBytes] for large uploads
  /// without loading the entire payload into memory.
  Future<void> wdWriteWithStream(
    String path,
    Stream<List<int>> data,
    int length, {
    Map<String, dynamic>? additionalHeaders,
    void Function(int count, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    // mkdir
    await _createParent(
      path,
      cancelToken: cancelToken,
      headers: parentMkcolHeaders(additionalHeaders),
    );

    final resp = await req(
      'PUT',
      path,
      data: data,
      optionsHandler: (options) {
        final headers = buildPutHeaders(
          contentLength: length,
          additionalHeaders: additionalHeaders,
        );
        options.headers?.addAll(headers);
        options.responseType = ResponseType.plain;
      },
      onSendProgress: onProgress,
      cancelToken: cancelToken,
    );
    final status = resp.statusCode;
    if (status == 200 || status == 201 || status == 204) {
      return;
    }
    throw _newResponseError(resp);
  }

  /// LOCK per RFC 4918 §9.10, supporting exclusive/shared scopes, timeouts and
  /// conditional refresh via the `If` header.
  Future<Response<String>> wdLock(
    String path,
    String? dataStr, {
    int timeout = 3600,
    List<LockTimeout> timeoutPreferences = const <LockTimeout>[],
    PropsDepth depth = PropsDepth.infinity,
    String? ifHeader,
    Map<String, dynamic>? headers,
    CancelToken? cancelToken,
  }) async {
    final hasBody = dataStr != null && dataStr.isNotEmpty;
    final resp = await req<String>(
      'LOCK',
      path,
      data: dataStr,
      optionsHandler: (options) {
        options.headers ??= <String, dynamic>{};
        final requestHeaders = options.headers!;
        if (headers != null && headers.isNotEmpty) {
          requestHeaders.addAll(headers);
        }

        requestHeaders['Timeout'] = _serializeTimeoutHeader(
          timeout,
          timeoutPreferences,
        );
        if (ifHeader != null) {
          requestHeaders['If'] = ifHeader;
        }

        if (hasBody) {
          final hasContentType = requestHeaders.keys.any(
            (key) => key.toLowerCase() == Headers.contentTypeHeader,
          );
          if (!hasContentType) {
            requestHeaders['Content-Type'] = 'application/xml;charset=UTF-8';
          }
          requestHeaders['Depth'] = depth.value;
        }

        options.responseType = ResponseType.plain;
      },
      cancelToken: cancelToken,
      droppedHeaders: hasBody
          ? const <String>{}
          : const <String>{Headers.contentTypeHeader, 'depth'},
    );

    final status = resp.statusCode;
    if (status != 200 && status != 201) {
      throw _newResponseError(resp);
    }

    return resp;
  }

  /// UNLOCK per RFC 4918 §9.11, releasing a previously obtained lock token.
  Future<Response<void>> wdUnlock(
    String path,
    String lockToken, {
    Map<String, dynamic>? headers,
    CancelToken? cancelToken,
  }) async {
    final normalizedToken = client._formatLockTokenHeader(lockToken);
    final resp = await req(
      'UNLOCK',
      path,
      optionsHandler: (options) {
        if (headers != null && headers.isNotEmpty) {
          options.headers?.addAll(headers);
        }
        options.headers?['Lock-Token'] = normalizedToken;
        options.headers?.remove('Cache-Control');
        options.headers?.remove('Pragma');
        options.responseType = ResponseType.plain;
      },
      cancelToken: cancelToken,
    );

    final status = resp.statusCode;
    if (status != 204 && status != 200) {
      throw _newResponseError(resp);
    }

    return resp;
  }

  /// PROPPATCH per RFC 4918 §9.2, returning the raw 207 response for higher
  /// level parsing before surfacing aggregated errors.
  Future<Response<String>> wdProppatch(
    String path,
    String dataStr, {
    CancelToken? cancelToken,
    Map<String, dynamic>? headers,
  }) async {
    final resp = await req<String>(
      'PROPPATCH',
      path,
      data: dataStr,
      optionsHandler: (options) {
        if (headers != null && headers.isNotEmpty) {
          options.headers?.addAll(headers);
        }
        if (!(options.headers?.keys.any(
              (key) => key.toLowerCase() == Headers.contentTypeHeader,
            ) ??
            false)) {
          options.headers?['content-type'] = 'application/xml;charset=UTF-8';
        }
        options.headers?['accept'] = 'application/xml,text/xml';

        options.responseType = ResponseType.plain;
      },
      cancelToken: cancelToken,
    );

    final status = resp.statusCode ?? 0;
    if (status < 200 || status >= 300) {
      throw _newResponseError(resp);
    }

    return resp;
  }
}

/// Compose PUT headers for uploads, merging caller overrides as needed.
Map<String, dynamic> buildPutHeaders({
  required int contentLength,
  Map<String, dynamic>? additionalHeaders,
  bool includeDefaultContentType = true,
}) {
  final headers = <String, dynamic>{
    Headers.contentLengthHeader: contentLength.toString(),
  };

  if (includeDefaultContentType) {
    headers[Headers.contentTypeHeader] = 'application/octet-stream';
  }

  if (additionalHeaders != null && additionalHeaders.isNotEmpty) {
    additionalHeaders.forEach((key, value) {
      final lower = key.toLowerCase();
      if (lower == Headers.contentTypeHeader) {
        headers[Headers.contentTypeHeader] = value;
      } else if (lower == Headers.contentLengthHeader) {
        headers[Headers.contentLengthHeader] = value;
      } else {
        headers[key] = value;
      }
    });
  }

  return headers;
}

/// Return only headers that are safe to reuse for automatic parent MKCOL calls.
///
/// PUT precondition headers describe the target file and must not be evaluated
/// against an intermediate collection created or probed before the PUT.
Map<String, dynamic>? parentMkcolHeaders(Map<String, dynamic>? headers) {
  if (headers == null || headers.isEmpty) {
    return null;
  }

  final filtered = <String, dynamic>{};
  headers.forEach((key, value) {
    if (!_parentMkcolFilteredHeaders.contains(key.toLowerCase())) {
      filtered[key] = value;
    }
  });

  return filtered.isEmpty ? null : filtered;
}

const _putTargetConditionHeaders = <String>{
  'if',
  'if-match',
  'if-none-match',
  'if-modified-since',
  'if-unmodified-since',
  'if-range',
};

const _entityHeaders = <String>{
  'content-length',
  'content-type',
  'content-encoding',
  'content-language',
  'content-range',
  'transfer-encoding',
};

const _parentMkcolFilteredHeaders = <String>{
  ..._putTargetConditionHeaders,
  ..._entityHeaders,
};

const _sensitiveRedirectHeaders = <String>{
  'authorization',
  'cookie',
  'proxy-authorization',
  'if',
  'lock-token',
  'destination',
  'host',
};

/// Ephemeral [DioMixin] view over a caller's [Dio] that optionally skips Dio's
/// default `ImplyContentTypeInterceptor` and/or appends a trailing request
/// interceptor without mutating the caller's [Dio.interceptors] or allocating
/// a new [HttpClientAdapter].
class _DispatchDio with DioMixin {
  _DispatchDio(
    Dio delegate, {
    bool omitImpliedContentType = false,
    Interceptor? trailingInterceptor,
  }) {
    options = delegate.options;
    httpClientAdapter = delegate.httpClientAdapter;
    transformer = delegate.transformer;
    interceptors
      ..clear(keepImplyContentTypeInterceptor: false)
      ..addAll(delegate.interceptors);
    if (omitImpliedContentType) {
      interceptors.removeImplyContentTypeInterceptor();
    }
    if (trailingInterceptor != null) {
      interceptors.add(trailingInterceptor);
    }
  }
}

bool _isSuccessfulReadStatus(int? statusCode) =>
    statusCode == 200 || statusCode == 206;

extension on _WdDio {
  /// Extract the advertised WWW-Authenticate scheme from a challenge header.
  /// Request body bytes for Digest `auth-int`, which only applies to bodies
  /// held in memory.
  List<int> _digestBody(Object? data) {
    final auth = client.auth;
    if (auth is! DigestAuth || !auth.hashesBody) return const [];
    return switch (data) {
      null => const [],
      final String text => utf8.encode(text),
      final List<int> bytes => bytes,
      _ => throw WebdavException(
        message:
            'Digest qop=auth-int needs the request body in memory; '
            'streamed bodies cannot be hashed',
      ),
    };
  }

  /// The parameters of the strongest Digest challenge whose algorithm and qop
  /// are supported (RFC 7616 §3.7), or `null` when none is.
  String? _pickDigestChallenge(List<AuthChallenge> challenges) {
    String? best;
    var bestRank = -1;
    for (final challenge in challenges) {
      if (challenge.scheme != 'digest') continue;
      final rank = DigestAuth.challengeRank(DigestParts(challenge.params));
      if (rank > bestRank) {
        best = challenge.params;
        bestRank = rank;
      }
    }
    return best;
  }

  /// Lazily create intermediate collections for PUT/COPY/MOVE operations.
  ///
  /// Mimics SabreDAV's behaviour by walking up the path, issuing MKCOL as
  /// needed until the target's parent exists, while ensuring we stay within the
  /// base URL.
  Future<void>? _createParent(
    String path, {
    CancelToken? cancelToken,
    String? ifHeader,
    Map<String, dynamic>? headers,
  }) {
    final parent = switch (client.webdavOptions.pathMode) {
      PathMode.baseRelative => _parentInBase(path),
      PathMode.legacy => _legacyParent(path),
    };
    if (parent == null) {
      return null;
    }
    return client.mkdirAll(
      parent,
      cancelToken: cancelToken,
      ifHeader: ifHeader,
      headers: headers,
    );
  }

  /// Parent collection of [path] below the base URL, or `null` when the
  /// parent is the base itself or lies outside it.
  String? _parentInBase(String path) {
    final target = hrefToTarget(client.url, client.absoluteUrl(path));
    if (!target.startsWith('/')) {
      return null;
    }
    final trimmed = target.endsWith('/')
        ? target.substring(0, target.length - 1)
        : target;
    final slashIndex = trimmed.lastIndexOf('/');
    return slashIndex <= 0 ? null : trimmed.substring(0, slashIndex + 1);
  }

  // TODO: remove with the legacy path mode.
  String? _legacyParent(String path) {
    final baseUri = Uri.parse(client.url);

    Uri? resolvedUri;
    try {
      resolvedUri = Uri.parse(client.absoluteUrl(path));
    } catch (_) {
      resolvedUri = null;
    }

    if (resolvedUri != null && resolvedUri.hasAuthority) {
      if (_hasAuthority(baseUri) && !sameOrigin(baseUri, resolvedUri)) {
        return null;
      }
      if (!_hasAuthority(baseUri)) {
        return null;
      }
    }

    final effectivePath =
        _encodedPath(resolvedUri) ?? _serverPathFromTarget(path);
    if (effectivePath.isEmpty) {
      return null;
    }

    final normalizedEffective = effectivePath.isEmpty ? '/' : effectivePath;

    final basePathRaw = _encodedPath(baseUri) ?? '/';
    var basePath = basePathRaw;
    if (basePath != '/' && !basePath.endsWith('/')) {
      basePath = '$basePath/';
    }

    if (basePath != '/') {
      final comparisonPath = normalizedEffective.endsWith('/')
          ? normalizedEffective
          : '$normalizedEffective/';
      if (!comparisonPath.startsWith(basePath)) {
        return null;
      }
    }

    final slashIndex = normalizedEffective.lastIndexOf('/');
    if (slashIndex <= 0) {
      return null;
    }
    final parentPath = normalizedEffective.substring(0, slashIndex + 1);
    if (parentPath == '/' || parentPath.isEmpty) {
      return null;
    }
    return parentPath;
  }

  /// Return the encoded path, preserving percent-encoded segment semantics.
  String? _encodedPath(Uri? uri) {
    if (uri == null) {
      return null;
    }
    return uri.pathSegments.isEmpty
        ? uri.path
        : '/${uri.pathSegments.map(Uri.encodeComponent).join('/')}';
  }

  /// True when the URI contains authority information (host/port).
  bool _hasAuthority(Uri uri) => uri.host.isNotEmpty || uri.hasAuthority;

  /// Derive the server-relative path from a potentially absolute target.
  String _serverPathFromTarget(String target) {
    final trimmed = target.trim();
    if (trimmed.isEmpty) {
      return '';
    }

    try {
      final uri = Uri.parse(trimmed);
      if (uri.hasScheme && (uri.scheme == 'http' || uri.scheme == 'https')) {
        return uri.path;
      }
      if (!uri.hasScheme) {
        if (uri.path.isNotEmpty) {
          return uri.path;
        }
        if (trimmed.startsWith('/')) {
          return '/';
        }
        return trimmed.split('?').first.split('#').first;
      }
    } catch (_) {
      // Fall through to manual stripping.
    }

    var candidate = trimmed;
    final queryIndex = candidate.indexOf('?');
    if (queryIndex != -1) {
      candidate = candidate.substring(0, queryIndex);
    }
    final fragmentIndex = candidate.indexOf('#');
    if (fragmentIndex != -1) {
      candidate = candidate.substring(0, fragmentIndex);
    }
    return candidate;
  }
}
