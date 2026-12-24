import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';
import 'package:webdav_client_plus/webdav_client_plus.dart';

class _RecordingAdapter implements HttpClientAdapter {
  final List<RequestOptions> requests = <RequestOptions>[];
  final Future<ResponseBody> Function(RequestOptions options) responder;

  _RecordingAdapter(this.responder);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) {
    requests.add(options);
    return responder(options);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  group('WebdavClient custom Dio and public dio getter', () {
    test('exposes default Dio and allows attaching interceptors', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      String? seenHeader;
      server.listen((req) async {
        seenHeader = req.headers.value('x-interceptor');
        req.response.statusCode = HttpStatus.ok;
        await req.response.close();
      });

      final client = WebdavClient.noAuth(
        url: 'http://${server.address.address}:${server.port}',
      );
      expect(client.dio, isA<Dio>());

      final initialCount = client.dio.interceptors.length;
      client.dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            options.headers['x-interceptor'] = 'applied';
            handler.next(options);
          },
        ),
      );
      expect(client.dio.interceptors, hasLength(initialCount + 1));

      await client.ping();
      expect(seenHeader, 'applied');
    });

    test(
      'uses custom Dio, HttpClientAdapter, and interceptors across constructors',
      () async {
        final adapter = _RecordingAdapter(
          (options) async => ResponseBody.fromString('', 200),
        );
        final interceptorHits = <String>[];
        final customDio =
            Dio(
                BaseOptions(
                  headers: <String, dynamic>{'X-From-Dio': 'dio-val'},
                  connectTimeout: const Duration(seconds: 12),
                  sendTimeout: const Duration(seconds: 13),
                  receiveTimeout: const Duration(seconds: 14),
                ),
              )
              ..httpClientAdapter = adapter
              ..interceptors.add(
                InterceptorsWrapper(
                  onRequest: (options, handler) {
                    interceptorHits.add('${options.method} ${options.uri}');
                    options.headers['X-Interceptor'] = 'yes';
                    handler.next(options);
                  },
                ),
              );

        final initialInterceptors = List<Interceptor>.of(
          customDio.interceptors,
        );

        final clients = <WebdavClient>[
          WebdavClient(url: 'https://dav.example.test/a', dio: customDio),
          WebdavClient.basicAuth(
            url: 'https://dav.example.test/b',
            user: 'u',
            pwd: 'p',
            dio: customDio,
          ),
          WebdavClient.bearerToken(
            url: 'https://dav.example.test/c',
            token: 'tok',
            dio: customDio,
          ),
          WebdavClient.noAuth(
            url: 'https://dav.example.test/d',
            dio: customDio,
          ),
        ];

        for (final c in clients) {
          expect(identical(c.dio, customDio), isTrue);
          await c.ping();
        }

        expect(adapter.requests, hasLength(4));
        expect(interceptorHits, hasLength(4));
        for (final req in adapter.requests) {
          expect(req.headers['x-from-dio'], 'dio-val');
          expect(req.headers['x-interceptor'], 'yes');
          expect(req.connectTimeout, const Duration(seconds: 12));
          expect(req.sendTimeout, const Duration(seconds: 13));
          expect(req.receiveTimeout, const Duration(seconds: 14));
        }
        expect(
          adapter.requests[1].headers['authorization'],
          'Basic ${base64Encode(utf8.encode('u:p'))}',
        );
        expect(adapter.requests[2].headers['authorization'], 'Bearer tok');
        // Custom Dio options and interceptors remain untouched.
        expect(customDio.interceptors, equals(initialInterceptors));
        expect(customDio.options.headers, equals({'X-From-Dio': 'dio-val'}));
      },
    );

    test(
      'shared Dio stays isolated across clients and obeys header/timeout precedence',
      () async {
        final adapter = _RecordingAdapter(
          (options) async => ResponseBody.fromString('', 200),
        );
        final sharedDio = Dio(
          BaseOptions(
            headers: <String, dynamic>{
              'X-Shared': 'from-dio',
              'X-Override': 'from-dio',
            },
            connectTimeout: const Duration(seconds: 10),
            sendTimeout: const Duration(seconds: 11),
            receiveTimeout: const Duration(seconds: 12),
            followRedirects: true,
            validateStatus: (status) =>
                status != null && status >= 200 && status < 300,
          ),
        )..httpClientAdapter = adapter;

        final initialSharedInterceptors = List<Interceptor>.of(
          sharedDio.interceptors,
        );

        final clientA = WebdavClient.noAuth(
          url: 'https://a.example.test',
          dio: sharedDio,
          options: const WebdavOptions(
            headers: <String, dynamic>{'x-override': 'from-a', 'X-Client': 'A'},
            connectTimeout: Duration(seconds: 3),
          ),
        );

        final clientB =
            WebdavClient.noAuth(url: 'https://b.example.test', dio: sharedDio)
              ..setHeaders(<String, dynamic>{'X-Client': 'B'})
              ..setReceiveTimeout(4500);

        // Client A: per-request overrides WebdavOptions overrides dio.options.
        await clientA.ping(null, <String, dynamic>{'X-OVERRIDE': 'from-req'});
        // Client B: inherits dio.options connectTimeout/sendTimeout and X-Override.
        await clientB.ping();

        expect(adapter.requests, hasLength(2));

        final reqA = adapter.requests[0];
        expect(reqA.headers['x-shared'], 'from-dio');
        expect(reqA.headers['x-override'], 'from-req');
        expect(reqA.headers['x-client'], 'A');
        expect(reqA.connectTimeout, const Duration(seconds: 3));
        expect(reqA.sendTimeout, const Duration(seconds: 11));
        expect(reqA.receiveTimeout, const Duration(seconds: 12));
        expect(reqA.followRedirects, isFalse);

        final reqB = adapter.requests[1];
        expect(reqB.headers['x-shared'], 'from-dio');
        expect(reqB.headers['x-override'], 'from-dio');
        expect(reqB.headers['x-client'], 'B');
        expect(reqB.connectTimeout, const Duration(seconds: 10));
        expect(reqB.sendTimeout, const Duration(seconds: 11));
        expect(reqB.receiveTimeout, const Duration(milliseconds: 4500));

        // Shared Dio must not be mutated by either client or set* calls.
        expect(sharedDio.interceptors, equals(initialSharedInterceptors));
        expect(
          sharedDio.options.headers,
          equals({'X-Shared': 'from-dio', 'X-Override': 'from-dio'}),
        );
        expect(sharedDio.options.connectTimeout, const Duration(seconds: 10));
        expect(sharedDio.options.sendTimeout, const Duration(seconds: 11));
        expect(sharedDio.options.receiveTimeout, const Duration(seconds: 12));
        expect(sharedDio.options.followRedirects, isTrue);
      },
    );

    test(
      'strips credentials on cross-origin redirect and entity headers on 303 even after clearing interceptors',
      () async {
        final adapter = _RecordingAdapter((options) async {
          if (options.uri.host == 'origin.example.test') {
            if (options.path.endsWith('/cross')) {
              return ResponseBody.fromString(
                '',
                302,
                headers: <String, List<String>>{
                  'location': <String>['https://cdn.other.test/file.bin'],
                },
              );
            }
            if (options.path.endsWith('/see-other')) {
              return ResponseBody.fromString(
                '',
                303,
                headers: <String, List<String>>{
                  'location': <String>['https://origin.example.test/result'],
                },
              );
            }
          }
          return ResponseBody.fromBytes(utf8.encode('payload'), 200);
        });

        final customDio = Dio(
          BaseOptions(
            headers: <String, dynamic>{
              'Cookie': 'dio-cookie=secret',
              'Proxy-Authorization': 'Basic cHJveHk=',
              'X-Safe': 'keep-me',
            },
            contentType: 'text/plain',
            followRedirects: true,
          ),
        )..httpClientAdapter = adapter;

        final client = WebdavClient.bearerToken(
          url: 'https://origin.example.test',
          token: 'top-secret',
          dio: customDio,
          options: const WebdavOptions(
            headers: <String, dynamic>{'Content-Language': 'en'},
          ),
        );

        // Clearing all interceptors (including Dio's ImplyContentTypeInterceptor)
        // must not weaken cross-origin credential or 303 entity-header stripping.
        client.dio.interceptors.clear(keepImplyContentTypeInterceptor: false);
        expect(client.dio.interceptors, isEmpty);

        final data = await client.read('/cross');
        expect(utf8.decode(data), 'payload');
        expect(adapter.requests, hasLength(2));

        final hop1 = adapter.requests[0];
        expect(hop1.headers['authorization'], 'Bearer top-secret');
        expect(hop1.headers['cookie'], 'dio-cookie=secret');

        final hop2 = adapter.requests[1];
        expect(hop2.uri.host, 'cdn.other.test');
        expect(hop2.headers.containsKey('authorization'), isFalse);
        expect(hop2.headers.containsKey('cookie'), isFalse);
        expect(hop2.headers.containsKey('proxy-authorization'), isFalse);
        expect(hop2.headers['x-safe'], 'keep-me');

        // 303 See Other must drop entity headers (including Dio BaseOptions contentType).
        adapter.requests.clear();
        final resp = await client.request<String>(
          'POST',
          target: '/see-other',
          data: 'body',
        );
        expect(resp.statusCode, 200);
        expect(adapter.requests, hasLength(2));
        final seeOtherHop = adapter.requests[1];
        expect(seeOtherHop.method, 'GET');
        expect(seeOtherHop.headers.containsKey('content-type'), isFalse);
        expect(seeOtherHop.headers.containsKey('content-language'), isFalse);
        expect(seeOtherHop.contentType, isNull);
      },
    );

    test(
      'Digest auth 401 retry works with custom Dio and invokes interceptors',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        var attempts = 0;
        server.listen((req) async {
          attempts++;
          final auth = req.headers.value(HttpHeaders.authorizationHeader);
          if (auth == null || !auth.startsWith('Digest ')) {
            req.response.statusCode = HttpStatus.unauthorized;
            req.response.headers.set(
              HttpHeaders.wwwAuthenticateHeader,
              'Digest realm="dav", nonce="abc123", qop="auth", algorithm=SHA-256',
            );
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
        });

        final interceptorCalls = <int>[];
        // Default Dio has validateStatus that rejects 401; WebdavClient must
        // override it per request so Digest retry still succeeds.
        final customDio = Dio()
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) {
                interceptorCalls.add(interceptorCalls.length + 1);
                handler.next(options);
              },
            ),
          );

        final client = WebdavClient(
          url: 'http://${server.address.address}:${server.port}',
          auth: DigestAuth(
            user: 'alice',
            pwd: 'secret',
            digestParts: DigestParts(null),
          ),
          dio: customDio,
        );

        await client.ping();
        expect(attempts, 2);
        expect(interceptorCalls, equals([1, 2]));
      },
    );

    test('pre-cancelled CancelToken throws before calling Dio.fetch', () async {
      final adapter = _RecordingAdapter(
        (options) async => ResponseBody.fromString('', 200),
      );
      final customDio = Dio()..httpClientAdapter = adapter;
      final client = WebdavClient.noAuth(
        url: 'https://dav.example.test',
        dio: customDio,
      );

      final token = CancelToken()..cancel('stopped');
      await expectLater(
        client.ping(token),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );
      expect(adapter.requests, isEmpty);
    });

    test(
      'ignores shared Dio baseUrl and queryParameters across normal requests, Digest auth, and cross-origin presigned redirects',
      () async {
        final adapter = _RecordingAdapter((options) async {
          if (options.uri.host == 'dav.example.test' &&
              options.uri.path == '/presigned') {
            return ResponseBody.fromString(
              '',
              302,
              headers: <String, List<String>>{
                'location': <String>[
                  'https://cdn.other.test/obj?X-Amz-Signature=abc123',
                ],
              },
            );
          }
          return ResponseBody.fromBytes(utf8.encode('ok'), 200);
        });

        final sharedDio = Dio(
          BaseOptions(
            baseUrl: 'https://api.unrelated.test/v1',
            queryParameters: <String, dynamic>{'api_key': 'secret-param'},
          ),
        )..httpClientAdapter = adapter;

        final client = WebdavClient.noAuth(
          url: 'https://dav.example.test',
          dio: sharedDio,
        );

        final bytes = await client.read('/presigned');
        expect(utf8.decode(bytes), 'ok');
        expect(adapter.requests, hasLength(2));
        expect(
          adapter.requests[0].uri.toString(),
          'https://dav.example.test/presigned',
        );
        expect(adapter.requests[0].queryParameters, isEmpty);
        expect(
          adapter.requests[1].uri.toString(),
          'https://cdn.other.test/obj?X-Amz-Signature=abc123',
        );
        expect(adapter.requests[1].queryParameters, isEmpty);
        // Shared Dio's own BaseOptions must remain untouched.
        expect(sharedDio.options.baseUrl, 'https://api.unrelated.test/v1');
        expect(
          sharedDio.options.queryParameters,
          equals({'api_key': 'secret-param'}),
        );

        // Digest auth URI signing must match the transmitted request (without
        // shared Dio queryParameters).
        adapter.requests.clear();
        final digestServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => digestServer.close(force: true));
        String? signedQuery;
        digestServer.listen((req) async {
          final auth = req.headers.value(HttpHeaders.authorizationHeader);
          if (auth == null || !auth.startsWith('Digest ')) {
            req.response.statusCode = HttpStatus.unauthorized;
            req.response.headers.set(
              HttpHeaders.wwwAuthenticateHeader,
              'Digest realm="dav", nonce="n1", qop="auth", algorithm=SHA-256',
            );
            await req.response.close();
            return;
          }
          signedQuery = req.uri.query;
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
        });

        final digestDio = Dio(
          BaseOptions(
            baseUrl: 'https://api.unrelated.test/v1',
            queryParameters: <String, dynamic>{'api_key': 'secret-param'},
          ),
        );
        final digestClient = WebdavClient(
          url: 'http://${digestServer.address.address}:${digestServer.port}',
          auth: DigestAuth(
            user: 'alice',
            pwd: 'secret',
            digestParts: DigestParts(null),
          ),
          dio: digestDio,
        );
        await digestClient.ping();
        expect(signedQuery, isEmpty);
      },
    );

    test(
      'multi-hop 303 same-origin then 302 cross-origin strips both entity and sensitive headers',
      () async {
        final adapter = _RecordingAdapter((options) async {
          if (options.uri.host == 'origin.example.test' &&
              options.uri.path == '/start') {
            return ResponseBody.fromString(
              '',
              303,
              headers: <String, List<String>>{
                'location': <String>['https://origin.example.test/mid'],
              },
            );
          }
          if (options.uri.host == 'origin.example.test' &&
              options.uri.path == '/mid') {
            return ResponseBody.fromString(
              '',
              302,
              headers: <String, List<String>>{
                'location': <String>['https://other.example.test/final'],
              },
            );
          }
          return ResponseBody.fromString('done', 200);
        });

        final customDio = Dio(
          BaseOptions(
            headers: <String, dynamic>{
              'Cookie': 'sid=1',
              'Content-Language': 'en',
            },
            contentType: 'text/plain',
          ),
        )..httpClientAdapter = adapter;

        final client = WebdavClient.bearerToken(
          url: 'https://origin.example.test',
          token: 'secret',
          dio: customDio,
        );

        final resp = await client.request<String>(
          'POST',
          target: '/start',
          data: 'payload',
        );
        expect(resp.statusCode, 200);
        expect(adapter.requests, hasLength(3));

        final hop2 = adapter.requests[1];
        expect(hop2.method, 'GET');
        expect(hop2.headers['authorization'], 'Bearer secret');
        expect(hop2.headers.containsKey('content-type'), isFalse);
        expect(hop2.headers.containsKey('content-language'), isFalse);

        final hop3 = adapter.requests[2];
        expect(hop3.uri.host, 'other.example.test');
        expect(hop3.headers.containsKey('authorization'), isFalse);
        expect(hop3.headers.containsKey('cookie'), isFalse);
        expect(hop3.headers.containsKey('content-type'), isFalse);
        expect(hop3.headers.containsKey('content-language'), isFalse);
      },
    );

    test(
      'If header from WebdavOptions/Dio adds no-cache on same-origin and is dropped cross-origin without adding cache headers',
      () async {
        final adapter = _RecordingAdapter((options) async {
          if (options.uri.host == 'origin.example.test') {
            return ResponseBody.fromString(
              '',
              302,
              headers: <String, List<String>>{
                'location': <String>['https://cdn.other.test/item'],
              },
            );
          }
          return ResponseBody.fromBytes(utf8.encode('data'), 200);
        });

        final customDio = Dio(
          BaseOptions(
            headers: <String, dynamic>{'If': '(<opaquelocktoken:123>)'},
          ),
        )..httpClientAdapter = adapter;

        final client = WebdavClient.noAuth(
          url: 'https://origin.example.test',
          dio: customDio,
        );

        await client.read('/item');
        expect(adapter.requests, hasLength(2));
        expect(adapter.requests[0].headers['if'], '(<opaquelocktoken:123>)');
        expect(adapter.requests[0].headers['cache-control'], 'no-cache');
        expect(adapter.requests[0].headers['pragma'], 'no-cache');

        expect(adapter.requests[1].headers.containsKey('if'), isFalse);
        expect(
          adapter.requests[1].headers.containsKey('cache-control'),
          isFalse,
        );
        expect(adapter.requests[1].headers.containsKey('pragma'), isFalse);
      },
    );

    test(
      'bodyless LOCK refresh strips dio.options contentType and Depth; internal verbs override ResponseType.stream; null Content-Type omits header safely',
      () async {
        final adapter = _RecordingAdapter((options) async {
          if (options.method == 'LOCK') {
            return ResponseBody.fromString(
              '''<?xml version="1.0" encoding="utf-8"?>
<d:prop xmlns:d="DAV:"><d:lockdiscovery><d:activelock>
<d:locktype><d:write/></d:locktype>
<d:lockscope><d:exclusive/></d:lockscope>
<d:depth>0</d:depth>
<d:timeout>Second-60</d:timeout>
<d:locktoken><d:href>opaquelocktoken:abc</d:href></d:locktoken>
</d:activelock></d:lockdiscovery></d:prop>''',
              200,
              headers: <String, List<String>>{
                'lock-token': <String>['<opaquelocktoken:abc>'],
              },
            );
          }
          return ResponseBody.fromString('', 200);
        });

        final customDio = Dio(
          BaseOptions(
            headers: <String, dynamic>{'Depth': 'infinity'},
            contentType: 'application/json',
            responseType: ResponseType.stream,
          ),
        )..httpClientAdapter = adapter;

        final client = WebdavClient.noAuth(
          url: 'https://dav.example.test',
          dio: customDio,
        );

        await client.ping();
        expect(adapter.requests.last.responseType, ResponseType.plain);

        await client.refreshLock('/doc.txt', 'opaquelocktoken:abc');
        final lockReq = adapter.requests.last;
        expect(lockReq.method, 'LOCK');
        expect(lockReq.headers.containsKey('content-type'), isFalse);
        expect(lockReq.contentType, isNull);
        expect(lockReq.headers.containsKey('depth'), isFalse);

        // Explicit null Content-Type in WebdavOptions must not throw in compose().
        final mutableHeaders = <String, dynamic>{'Content-Type': null};
        client.setHeaders(mutableHeaders);
        mutableHeaders['X-Mutated-Later'] = 'should-not-appear';

        await client.ping();
        final nullCtReq = adapter.requests.last;
        expect(nullCtReq.headers.containsKey('content-type'), isFalse);
        expect(nullCtReq.contentType, isNull);
        expect(nullCtReq.headers.containsKey('x-mutated-later'), isFalse);

        // Per-request `options.contentType` still wins over `WebdavOptions` null.
        await client.request<String>(
          'POST',
          target: '/override-ct',
          data: 'hello',
          configure: (o) {
            o.contentType = 'text/plain';
            o.responseType = ResponseType.plain;
          },
        );
        final overrideCtReq = adapter.requests.last;
        expect(overrideCtReq.contentType, 'text/plain');
      },
    );

    test(
      'resolves relative redirects against interceptor-rewritten request URI',
      () async {
        final adapter = _RecordingAdapter((options) async {
          if (options.uri.path == '/dav/photos/') {
            return ResponseBody.fromString(
              '',
              302,
              headers: <String, List<String>>{
                'location': <String>['thumb.jpg'],
              },
            );
          }
          return ResponseBody.fromBytes(utf8.encode('jpg'), 200);
        });

        final customDio = Dio()
          ..httpClientAdapter = adapter
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) {
                if (options.path.endsWith('/dav/photos')) {
                  options.path = '${options.path}/';
                }
                handler.next(options);
              },
            ),
          );

        final client = WebdavClient.noAuth(
          url: 'https://dav.example.test/dav',
          dio: customDio,
        );

        final data = await client.read('/photos');
        expect(utf8.decode(data), 'jpg');
        expect(adapter.requests, hasLength(2));
        expect(
          adapter.requests[1].uri.toString(),
          'https://dav.example.test/dav/photos/thumb.jpg',
        );
      },
    );

    test(
      'Digest auth signs the interceptor-rewritten path and method without mutating custom Dio',
      () async {
        String? firstAuthHeader;
        String? secondAuthHeader;
        final adapter = _RecordingAdapter((options) async {
          final auth = options.headers['authorization'] as String?;
          if (auth == null) {
            return ResponseBody.fromString(
              '',
              401,
              headers: <String, List<String>>{
                'www-authenticate': <String>[
                  'Digest realm="dav", nonce="rewritten-nonce", qop="auth", algorithm=SHA-256',
                ],
              },
            );
          }
          if (firstAuthHeader == null) {
            firstAuthHeader = auth;
          } else {
            secondAuthHeader = auth;
          }
          // Verify both the Digest `uri="..."` and RFC 7616 SHA-256 `response`
          // match the interceptor-rewritten method and path.
          final expectedPath = options.uri.path;
          final cnonce = RegExp('cnonce="([^"]+)"').firstMatch(auth)?.group(1);
          final nc = RegExp('nc=([0-9a-fA-F]+)').firstMatch(auth)?.group(1);
          final digest = RegExp(
            'response="([^"]+)"',
          ).firstMatch(auth)?.group(1);
          String h(String s) => sha256.convert(utf8.encode(s)).toString();
          final ha1 = h('alice:dav:secret');
          final ha2 = h('${options.method}:$expectedPath');
          final expectedDigest = h(
            '$ha1:rewritten-nonce:$nc:$cnonce:auth:$ha2',
          );
          if (!auth.contains('uri="$expectedPath"') ||
              digest != expectedDigest) {
            return ResponseBody.fromString('digest mismatch', 401);
          }
          return ResponseBody.fromString('', 200);
        });

        final customDio = Dio()
          ..httpClientAdapter = adapter
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) {
                if (options.path.contains('/dav/')) {
                  options.path = options.path.replaceFirst(
                    '/dav/',
                    '/gateway/',
                  );
                }
                if (options.method == 'HEAD') {
                  options.method = 'GET';
                }
                handler.next(options);
              },
            ),
          );
        final initialInterceptors = List<Interceptor>.of(
          customDio.interceptors,
        );

        final client = WebdavClient(
          url: 'https://dav.example.test/dav',
          auth: DigestAuth(
            user: 'alice',
            pwd: 'secret',
            digestParts: DigestParts(null),
          ),
          dio: customDio,
        );

        // First request: 401 challenge then retry signed against /gateway/photos.
        await client.head('/photos');
        // Second request (nonce cached): signed immediately against /gateway/.
        await client.ping();

        expect(firstAuthHeader, contains('uri="/gateway/photos"'));
        expect(secondAuthHeader, contains('uri="/gateway/"'));
        // Caller's Dio interceptors must remain completely untouched.
        expect(customDio.interceptors, equals(initialInterceptors));
      },
    );

    test(
      'preserves explicit null Content-Type omission on raw String POST without mutating Dio interceptors',
      () async {
        final adapter = _RecordingAdapter(
          (options) async => ResponseBody.fromString('ok', 200),
        );
        final customDio = Dio(BaseOptions(contentType: 'application/xml'))
          ..httpClientAdapter = adapter;
        final initialInterceptors = List<Interceptor>.of(
          customDio.interceptors,
        );

        final client = WebdavClient.noAuth(
          url: 'https://dav.example.test',
          dio: customDio,
        );

        await client.request<String>(
          'POST',
          target: '/raw',
          data: 'hello',
          headers: <String, dynamic>{'Content-Type': null},
          configure: (o) => o.responseType = ResponseType.plain,
        );

        final req = adapter.requests.single;
        expect(req.headers.containsKey('content-type'), isFalse);
        expect(req.contentType, isNull);
        expect(customDio.interceptors, equals(initialInterceptors));
      },
    );

    test(
      'refuses Digest 401 retry and 307 redirect when an interceptor replaces body with a Stream',
      () async {
        final digestAdapter = _RecordingAdapter(
          (options) async => ResponseBody.fromString(
            '',
            401,
            headers: <String, List<String>>{
              'www-authenticate': <String>[
                'Digest realm="dav", nonce="stream-nonce", qop="auth", algorithm=SHA-256',
              ],
            },
          ),
        );
        final digestDio = Dio()
          ..httpClientAdapter = digestAdapter
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) {
                options.data = Stream<List<int>>.fromIterable(<List<int>>[
                  utf8.encode('streamed'),
                ]);
                handler.next(options);
              },
            ),
          );
        final initialDigest = DigestAuth(
          user: 'alice',
          pwd: 'secret',
          digestParts: DigestParts(null),
        );
        final digestClient = WebdavClient(
          url: 'https://dav.example.test',
          auth: initialDigest,
          dio: digestDio,
        );

        await expectLater(
          digestClient.write(
            '/file.txt',
            Uint8List.fromList(utf8.encode('hi')),
          ),
          throwsA(
            isA<WebdavException>().having(
              (e) => e.message,
              'message',
              contains('Cannot retry streamed request'),
            ),
          ),
        );
        expect(digestAdapter.requests, hasLength(1));
        expect(identical(digestClient.auth, initialDigest), isTrue);

        final redirectAdapter = _RecordingAdapter(
          (options) async => ResponseBody.fromString(
            '',
            307,
            headers: <String, List<String>>{
              'location': <String>['https://dav.example.test/moved.txt'],
            },
          ),
        );
        final redirectDio = Dio()
          ..httpClientAdapter = redirectAdapter
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) {
                if (options.method == 'PUT') {
                  options.data = Stream<List<int>>.fromIterable(<List<int>>[
                    utf8.encode('streamed'),
                  ]);
                }
                handler.next(options);
              },
            ),
          );
        final redirectClient = WebdavClient.noAuth(
          url: 'https://dav.example.test',
          dio: redirectDio,
        );

        await expectLater(
          redirectClient.write(
            '/file.txt',
            Uint8List.fromList(utf8.encode('hi')),
          ),
          throwsA(
            isA<WebdavException>().having(
              (e) => e.message,
              'message',
              contains('Cannot follow redirect with streamed request body'),
            ),
          ),
        );
        expect(redirectAdapter.requests, hasLength(1));
      },
    );
  });
}
