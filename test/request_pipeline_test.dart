import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:test/test.dart';
import 'package:webdav_client_plus/src/internal/auth_challenge.dart';
import 'package:webdav_client_plus/webdav_client_plus.dart';

typedef _Handler = Future<void> Function(HttpRequest request);

Future<HttpServer> _serve(_Handler handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handler);
  return server;
}

String _url(HttpServer server) => 'http://127.0.0.1:${server.port}';

String _md5(String value) => crypto.md5.convert(utf8.encode(value)).toString();

Map<String, String> _digestParams(String header) => {
      for (final m in RegExp(r'(\w+)=(?:"([^"]*)"|([^,\s]*))')
          .allMatches(header.substring('Digest '.length)))
        m.group(1)!: m.group(2) ?? m.group(3)!,
    };

void main() {
  group('cross-origin redirects', () {
    test('drop client-wide sensitive headers', () async {
      final seen = <String?>[];
      final target = await _serve((request) async {
        seen.add(request.headers.value('cookie'));
        seen.add(request.headers.value('authorization'));
        await request.response.close();
      });
      final origin = await _serve((request) async {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('Location', '${_url(target)}/x');
        await request.response.close();
      });

      final client = WebdavClient.noAuth(url: _url(origin))
        ..setHeaders({'Cookie': 'sid=secret', 'Authorization': 'Bearer s'});
      await client.read('/f');
      expect(seen, [null, null]);
    });

    test('keep dropping per-request headers on later hops', () async {
      final cookies = <String, String?>{};
      final target = await _serve((request) async {
        cookies[request.uri.path] = request.headers.value('cookie');
        if (request.uri.path == '/x') {
          request.response
            ..statusCode = HttpStatus.found
            ..headers.set('Location', '/y');
        }
        await request.response.close();
      });
      final origin = await _serve((request) async {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('Location', '${_url(target)}/x');
        await request.response.close();
      });

      await WebdavClient.noAuth(url: _url(origin))
          .read('/f', headers: {'Cookie': 'sid=secret'});
      expect(cookies, {'/x': null, '/y': null});
    });

    test('BasicAuth follows cross-origin GET without forwarding credentials',
        () async {
      final originAuths = <String?>[];
      final targetCalls = <Map<String, String?>>[];
      String? targetQuery;
      final target = await _serve((request) async {
        targetCalls.add({
          'authorization': request.headers.value('authorization'),
          'cookie': request.headers.value('cookie'),
          'proxy-authorization': request.headers.value('proxy-authorization'),
          'if': request.headers.value('if'),
          'lock-token': request.headers.value('lock-token'),
          'destination': request.headers.value('destination'),
          'cache-control': request.headers.value('cache-control'),
          'pragma': request.headers.value('pragma'),
          'host': request.headers.value('host'),
          'x-trace': request.headers.value('x-trace'),
          'range': request.headers.value('range'),
        });
        targetQuery = request.uri.query;
        request.response.add(utf8.encode('from-s3'));
        await request.response.close();
      });
      const presignedQuery =
          'X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIA%2F2026&sig=a%2Bb%3Dc';
      final origin = await _serve((request) async {
        originAuths.add(request.headers.value('authorization'));
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('Location', '${_url(target)}/obj?$presignedQuery');
        await request.response.close();
      });

      final client = WebdavClient.basicAuth(
        url: '${_url(origin)}/dav',
        user: 'u',
        pwd: 'p',
      )..setHeaders({
          'COOKIE': 'sid=secret',
          'PROXY-AUTHORIZATION': 'Basic proxy',
          'Host': 'origin.internal',
        });

      final extraHeaders = {
        'AUTHORIZATION': 'Bearer override',
        'If': '(<opaquelocktoken:secret>)',
        'Lock-Token': '<opaquelocktoken:secret>',
        'Destination': 'https://origin.internal/secret',
        'X-Trace': 'keep',
        'Range': 'bytes=0-6',
      };

      final bytes = await client.read('/f', headers: extraHeaders);
      expect(utf8.decode(bytes), 'from-s3');
      expect(targetQuery, presignedQuery);

      final dir = await Directory.systemTemp.createTemp('cross_origin_file_');
      addTearDown(() => dir.delete(recursive: true));
      final outPath = '${dir.path}/out.bin';
      await client.readFile('/f', outPath, headers: extraHeaders);
      expect(await File(outPath).readAsString(), 'from-s3');

      final streamResp = await client.readStream('/f', headers: extraHeaders);
      expect(await utf8.decoder.bind(streamResp.data!.stream).join(), 'from-s3');

      final headResp = await client.head('/f', headers: extraHeaders);
      expect(headResp.statusCode, HttpStatus.ok);

      expect(originAuths, hasLength(4));
      for (final auth in originAuths) {
        expect(auth, startsWith('Basic '));
      }
      expect(targetCalls, hasLength(4));
      for (final call in targetCalls) {
        expect(call['authorization'], isNull);
        expect(call['cookie'], isNull);
        expect(call['proxy-authorization'], isNull);
        expect(call['if'], isNull);
        expect(call['lock-token'], isNull);
        expect(call['destination'], isNull);
        expect(call['cache-control'], isNull);
        expect(call['pragma'], isNull);
        expect(call['host'], '127.0.0.1:${target.port}');
        expect(call['x-trace'], 'keep');
        expect(call['range'], 'bytes=0-6');
      }

      // PathMode.legacy with base path also preserves presigned query verbatim.
      final legacyClient = WebdavClient.basicAuth(
        url: '${_url(origin)}/dav',
        user: 'u',
        pwd: 'p',
        options: const WebdavOptions(pathMode: PathMode.legacy),
      );
      targetQuery = null;
      expect(utf8.decode(await legacyClient.read('/f')), 'from-s3');
      expect(targetQuery, presignedQuery);
    });

    test('BearerAuth follows cross-origin GET without forwarding token',
        () async {
      String? originAuth;
      String? targetAuth;
      final target = await _serve((request) async {
        targetAuth = request.headers.value('authorization');
        request.response.write('ok');
        await request.response.close();
      });
      final origin = await _serve((request) async {
        originAuth = request.headers.value('authorization');
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('Location', '${_url(target)}/obj');
        await request.response.close();
      });

      final client =
          WebdavClient.bearerToken(url: _url(origin), token: 'secret-token');
      final bytes = await client.read('/f');
      expect(utf8.decode(bytes), 'ok');
      expect(originAuth, 'Bearer secret-token');
      expect(targetAuth, isNull);
    });

    test(
        'DigestAuth follows cross-origin GET without forwarding or advancing nc',
        () async {
      final originAuths = <String?>[];
      final targetAuths = <String?>[];
      final target = await _serve((request) async {
        targetAuths.add(request.headers.value('authorization'));
        request.response.write('digest-ok');
        await request.response.close();
      });
      final origin = await _serve((request) async {
        final auth = request.headers.value('authorization');
        originAuths.add(auth);
        if (auth == null) {
          request.response
            ..statusCode = HttpStatus.unauthorized
            ..headers.set(
              'WWW-Authenticate',
              'Digest realm="r", nonce="n1", qop="auth"',
            );
        } else if (request.uri.path == '/f') {
          request.response
            ..statusCode = HttpStatus.found
            ..headers.set('Location', '${_url(target)}/obj');
        } else {
          request.response.write('origin-ok');
        }
        await request.response.close();
      });

      final digestAuth =
          DigestAuth(user: 'u', pwd: 'p', digestParts: DigestParts(null));
      final client = WebdavClient(url: _url(origin), auth: digestAuth);

      final bytes = await client.read('/f');
      expect(utf8.decode(bytes), 'digest-ok');
      expect(targetAuths, [null]);
      expect((client.auth as DigestAuth).digestParts.uri, '/f');

      // A follow-up request to origin must see nc=00000002 (not 00000003),
      // proving authorize() was skipped on the cross-origin hop.
      final second = await client.read('/g');
      expect(utf8.decode(second), 'origin-ok');
      expect(originAuths, hasLength(3));
      expect(originAuths[0], isNull);
      expect(_digestParams(originAuths[1]!)['nc'], '00000001');
      expect(_digestParams(originAuths[2]!)['nc'], '00000002');
    });

    test('does not restore credentials when redirected back to origin',
        () async {
      final originAuths = <String, String?>{};
      late HttpServer origin;
      final target = await _serve((request) async {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('Location', '${_url(origin)}/final');
        await request.response.close();
      });
      origin = await _serve((request) async {
        originAuths[request.uri.path] = request.headers.value('authorization');
        if (request.uri.path == '/start') {
          request.response
            ..statusCode = HttpStatus.found
            ..headers.set('Location', '${_url(target)}/hop');
        } else {
          request.response.write('done');
        }
        await request.response.close();
      });

      final client =
          WebdavClient.basicAuth(url: _url(origin), user: 'u', pwd: 'p');
      final bytes = await client.read('/start');
      expect(utf8.decode(bytes), 'done');
      expect(originAuths['/start'], startsWith('Basic '));
      expect(originAuths['/final'], isNull);
    });

    test('401 Digest challenge on cross-origin target does not mutate auth',
        () async {
      var targetHits = 0;
      final target = await _serve((request) async {
        targetHits++;
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.set(
            'WWW-Authenticate',
            'Digest realm="evil", nonce="evil-nonce", qop="auth"',
          )
          ..write('expired presigned url');
        await request.response.close();
      });
      final origin = await _serve((request) async {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('Location', '${_url(target)}/obj')
          ..write('redirect body');
        await request.response.close();
      });

      final originalAuth = DigestAuth(
        user: 'u',
        pwd: 'p',
        digestParts: DigestParts('realm="origin", nonce="origin-nonce"'),
      );
      final client = WebdavClient(url: _url(origin), auth: originalAuth);

      await expectLater(
        client.read('/f'),
        throwsA(
          isA<WebdavException>().having((e) => e.statusCode, 'status', 401),
        ),
      );
      expect(targetHits, 1);
      expect(client.auth, same(originalAuth));
      expect(originalAuth.digestParts.parts['nonce'], 'origin-nonce');
      expect(originalAuth.digestParts.uri, '/f');

      // Streamed readFile also drains 302 and 401 bodies and creates no file.
      final dir = await Directory.systemTemp.createTemp('cross_origin_401_');
      addTearDown(() => dir.delete(recursive: true));
      final outPath = '${dir.path}/never.bin';
      await expectLater(
        client.readFile('/f', outPath),
        throwsA(
          isA<WebdavException>().having((e) => e.statusCode, 'status', 401),
        ),
      );
      expect(targetHits, 2);
      expect(File(outPath).existsSync(), isFalse);
      expect(client.auth, same(originalAuth));
    });

    test('rejects cross-origin redirect with userInfo or request body',
        () async {
      var targetHits = 0;
      final target = await _serve((request) async {
        targetHits++;
        await request.response.close();
      });
      final origin = await _serve((request) async {
        await request.drain<void>();
        final loc = request.uri.path == '/userinfo'
            ? 'http://injected:secret@127.0.0.1:${target.port}/obj'
            : '${_url(target)}/obj';
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('Location', loc);
        await request.response.close();
      });

      final client =
          WebdavClient.basicAuth(url: _url(origin), user: 'u', pwd: 'p');

      final userInfoResp =
          await client.request<String>('GET', target: '/userinfo');
      expect(userInfoResp.statusCode, HttpStatus.found);

      final bodyResp = await client.request<String>(
        'GET',
        target: '/with-body',
        data: 'secret-body',
      );
      expect(bodyResp.statusCode, HttpStatus.found);
      expect(targetHits, 0);
    });

    test('uses transmitted options.method when deciding cross-origin redirects',
        () async {
      final targetMethods = <String>[];
      final targetAuths = <String?>[];
      final target = await _serve((request) async {
        targetMethods.add(request.method);
        targetAuths.add(request.headers.value('authorization'));
        request.response.write('ok');
        await request.response.close();
      });
      final origin = await _serve((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('Location', '${_url(target)}/obj');
        await request.response.close();
      });

      final client =
          WebdavClient.basicAuth(url: _url(origin), user: 'u', pwd: 'p');

      // Overriding a GET call to DELETE must block cross-origin redirect.
      final blocked = await client.request<String>(
        'GET',
        target: '/override-delete',
        configure: (options) => options.method = 'DELETE',
      );
      expect(blocked.statusCode, HttpStatus.found);
      expect(targetMethods, isEmpty);

      // Overriding a POST call to bodyless GET allows cross-origin redirect
      // with credentials stripped.
      final allowed = await client.request<String>(
        'POST',
        target: '/override-get',
        configure: (options) {
          options.method = 'GET';
          options.responseType = ResponseType.plain;
        },
      );
      expect(allowed.statusCode, HttpStatus.ok);
      expect(allowed.data, 'ok');
      expect(targetMethods, ['GET']);
      expect(targetAuths, [null]);
    });

    test('cross-origin 303 on GET strips both entity and sensitive headers',
        () async {
      final seen = <String, String?>{};
      final target = await _serve((request) async {
        seen['authorization'] = request.headers.value('authorization');
        seen['cookie'] = request.headers.value('cookie');
        seen['content-type'] = request.headers.value('content-type');
        seen['content-language'] = request.headers.value('content-language');
        request.response.write('ok');
        await request.response.close();
      });
      final origin = await _serve((request) async {
        request.response
          ..statusCode = HttpStatus.seeOther
          ..headers.set('Location', '${_url(target)}/obj');
        await request.response.close();
      });

      final client =
          WebdavClient.basicAuth(url: _url(origin), user: 'u', pwd: 'p')
            ..setHeaders({
              'Cookie': 'sid=secret',
              'Content-Type': 'text/plain',
              'Content-Language': 'en',
            });
      expect(utf8.decode(await client.read('/f')), 'ok');
      expect(seen, {
        'authorization': null,
        'cookie': null,
        'content-type': null,
        'content-language': null,
      });
    });
  });

  test('a redirect that is not followed keeps its body', () async {
    final server = await _serve((request) async {
      await request.drain<void>();
      request.response
        ..statusCode = HttpStatus.found
        ..headers.set('Location', 'http://example.invalid/x')
        ..write('moved');
      await request.response.close();
    });

    final resp = await WebdavClient.basicAuth(
      url: _url(server),
      user: 'u',
      pwd: 'p',
    ).request<ResponseBody>(
      'PUT',
      target: '/f',
      data: 'payload',
      configure: (options) => options.responseType = ResponseType.stream,
    );
    expect(resp.statusCode, HttpStatus.found);
    expect(await utf8.decoder.bind(resp.data!.stream).join(), 'moved');
  });

  group('303 See Other', () {
    test('turns PUT into a GET without entity headers', () async {
      final requests = <String>[];
      final server = await _serve((request) async {
        await request.drain<void>();
        requests.add('${request.method} ${request.uri.path} '
            '${request.headers.contentLength}');
        if (request.method == 'PUT') {
          request.response
            ..statusCode = HttpStatus.seeOther
            ..headers.set('Location', '/done');
        }
        await request.response.close();
      });

      await WebdavClient.noAuth(url: _url(server)).request<String>(
        'PUT',
        target: '/f',
        data: Uint8List(100),
        configure: (options) => options.headers?['content-length'] = 100,
      );
      expect(requests, ['PUT /f 100', 'GET /done -1']);
    });

    test('drops client-wide entity headers on the GET', () async {
      final seen = <String, String>{};
      final server = await _serve((request) async {
        await request.drain<void>();
        seen[request.method] = [
          request.headers.value('content-type'),
          request.headers.value('content-language'),
        ].join(' ');
        if (request.method == 'PUT') {
          request.response
            ..statusCode = HttpStatus.seeOther
            ..headers.set('Location', '/done');
        }
        await request.response.close();
      });

      final client = WebdavClient.noAuth(url: _url(server))
        ..setHeaders({'Content-Type': 'text/plain', 'Content-Language': 'en'});
      await client.request<String>('PUT', target: '/f', data: 'x');
      expect(seen, {'PUT': 'text/plain en', 'GET': 'null null'});
    });

    test('keeps HEAD as HEAD', () async {
      final methods = <String>[];
      final server = await _serve((request) async {
        methods.add(request.method);
        if (request.uri.path == '/f') {
          request.response
            ..statusCode = HttpStatus.seeOther
            ..headers.set('Location', '/g');
        }
        await request.response.close();
      });

      await WebdavClient.noAuth(url: _url(server)).head('/f');
      expect(methods, ['HEAD', 'HEAD']);
    });

    test('turns overridden non-HEAD method into GET on 303', () async {
      final methods = <String>[];
      final server = await _serve((request) async {
        await request.drain<void>();
        methods.add(request.method);
        if (request.uri.path == '/f') {
          request.response
            ..statusCode = HttpStatus.seeOther
            ..headers.set('Location', '/done');
        }
        await request.response.close();
      });

      await WebdavClient.noAuth(url: _url(server)).request<String>(
        'GET',
        target: '/f',
        configure: (options) => options.method = 'POST',
      );
      expect(methods, ['POST', 'GET']);
    });
  });

  group('streamed reads', () {
    test('readFile reports 401 as WebdavException', () async {
      final server = await _serve((request) async {
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.set('WWW-Authenticate', 'Basic realm="x"');
        await request.response.close();
      });
      final dir = await Directory.systemTemp.createTemp('read_file_401_');
      addTearDown(() => dir.delete(recursive: true));

      final client =
          WebdavClient.basicAuth(url: _url(server), user: 'u', pwd: 'p');
      await expectLater(
        client.readFile('/f', '${dir.path}/f'),
        throwsA(
          isA<WebdavException>().having((e) => e.statusCode, 'status', 401),
        ),
      );
    });

    test('readStream drains an error body into the exception', () async {
      final server = await _serve((request) async {
        request.response
          ..statusCode = HttpStatus.notFound
          ..write('missing');
        await request.response.close();
      });

      await expectLater(
        WebdavClient.noAuth(url: _url(server)).readStream('/f'),
        throwsA(
          isA<WebdavException<String>>()
              .having((e) => e.response?.data, 'body', 'missing'),
        ),
      );
    });

    test('readFile fails cleanly when the local file cannot be created',
        () async {
      final server = await _serve((request) async {
        request.response.add(Uint8List(1024));
        await request.response.close();
      });
      final dir = await Directory.systemTemp.createTemp('read_file_fs_');
      addTearDown(() => dir.delete(recursive: true));
      // A regular file in place of a directory makes create() fail.
      await File('${dir.path}/blocker').create();

      await expectLater(
        WebdavClient.noAuth(url: _url(server))
            .readFile('/f', '${dir.path}/blocker/out'),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('readFile applies receiveTimeout between chunks', () async {
      final server = await _serve((request) async {
        request.response
          ..bufferOutput = false
          ..contentLength = 6;
        for (var i = 0; i < 6; i++) {
          request.response.add([i]);
          await request.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        await request.response.close();
      });
      final dir = await Directory.systemTemp.createTemp('read_file_timeout_');
      addTearDown(() => dir.delete(recursive: true));

      final client = WebdavClient.noAuth(url: _url(server))
        ..setReceiveTimeout(400);
      await client.readFile('/f', '${dir.path}/f');
      expect(await File('${dir.path}/f').readAsBytes(), [0, 1, 2, 3, 4, 5]);
    });
  });

  group('digest', () {
    DigestAuth digest() =>
        DigestAuth(user: 'u', pwd: 'p', digestParts: DigestParts(null));

    test('sends no Authorization before a challenge', () async {
      final auths = <String?>[];
      final server = await _serve((request) async {
        auths.add(request.headers.value('authorization'));
        await request.response.close();
      });

      await WebdavClient(url: _url(server), auth: digest()).read('/f');
      expect(auths, [null]);
    });

    test('picks the Digest challenge out of a multi-scheme field', () async {
      final auths = <String>[];
      final server = await _serve((request) async {
        final auth = request.headers.value('authorization');
        if (auth == null) {
          request.response
            ..statusCode = HttpStatus.unauthorized
            ..headers.set(
              'WWW-Authenticate',
              'Basic realm="digest", Digest realm="r2", nonce="n1", '
                  'qop="auth"',
            );
        } else {
          auths.add(auth);
        }
        await request.response.close();
      });

      await WebdavClient(url: _url(server), auth: digest()).read('/f');
      final params = _digestParams(auths.single);
      expect(params['realm'], 'r2');
      expect(params['nonce'], 'n1');
    });

    test('a streamed body leaves the client auth unchanged on 401', () async {
      final server = await _serve((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.set('WWW-Authenticate', 'Digest realm="r", nonce="n"');
        await request.response.close();
      });

      final auth = digest();
      final client = WebdavClient(url: _url(server), auth: auth);
      await expectLater(
        client.writeStream('/f', Stream.value([1, 2, 3]), 3),
        throwsA(isA<WebdavException>()),
      );
      expect(client.auth, same(auth));
    });

    test('rejects a challenge with only unsupported algorithms', () async {
      final server = await _serve((request) async {
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.set(
            'WWW-Authenticate',
            'Digest realm="r", nonce="n", algorithm=SHA-1',
          );
        await request.response.close();
      });

      await expectLater(
        WebdavClient(url: _url(server), auth: digest()).read('/f'),
        throwsA(isA<WebdavException>().having(
          (e) => e.message,
          'message',
          contains('no supported algorithm'),
        )),
      );
    });

    test('refuses a challenge whose qop options are all unsupported', () async {
      final auth = DigestAuth(
        user: 'u',
        pwd: 'p',
        digestParts: DigestParts('realm="r", nonce="n", qop="auth-conf"'),
      );
      expect(auth.authorize('GET', '/'), isNull);

      final server = await _serve((request) async {
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.set(
            'WWW-Authenticate',
            'Digest realm="r", nonce="n", qop="auth-conf"',
          );
        await request.response.close();
      });
      await expectLater(
        WebdavClient(url: _url(server), auth: digest()).read('/f'),
        throwsA(isA<WebdavException>().having(
          (e) => e.message,
          'message',
          contains('no supported algorithm or qop'),
        )),
      );
    });

    test('auth-int hashes the request body', () async {
      String? verified;
      final server = await _serve((request) async {
        final body = await request.fold<List<int>>([], (a, b) => a..addAll(b));
        final auth = request.headers.value('authorization');
        if (auth == null) {
          request.response
            ..statusCode = HttpStatus.unauthorized
            ..headers.set(
              'WWW-Authenticate',
              'Digest realm="r", nonce="n", qop="auth-int"',
            );
        } else {
          final p = _digestParams(auth);
          final ha1 = _md5('u:r:p');
          final bodyHash = crypto.md5.convert(body).toString();
          final ha2 = _md5('${request.method}:${p['uri']}:$bodyHash');
          final expected = _md5(
            '$ha1:n:${p['nc']}:${p['cnonce']}:auth-int:$ha2',
          );
          verified = p['response'] == expected ? 'ok' : 'mismatch';
          request.response.statusCode =
              verified == 'ok' ? HttpStatus.created : HttpStatus.unauthorized;
        }
        await request.response.close();
      });

      await WebdavClient(url: _url(server), auth: digest()).request<String>(
        'PUT',
        target: '/f.txt',
        data: Uint8List.fromList(utf8.encode('hello')),
      );
      expect(verified, 'ok');
    });

    test('normalizes lowercase options.method override before signing',
        () async {
      String? verified;
      final server = await _serve((request) async {
        await request.drain<void>();
        final auth = request.headers.value('authorization');
        if (auth == null) {
          request.response
            ..statusCode = HttpStatus.unauthorized
            ..headers.set(
              'WWW-Authenticate',
              'Digest realm="r", nonce="n", qop="auth"',
            );
        } else {
          final p = _digestParams(auth);
          final ha1 = _md5('u:r:p');
          final ha2 = _md5('${request.method}:${p['uri']}');
          final expected = _md5(
            '$ha1:n:${p['nc']}:${p['cnonce']}:auth:$ha2',
          );
          verified = request.method == 'PUT' && p['response'] == expected
              ? 'ok'
              : 'mismatch:${request.method}';
          request.response.statusCode =
              verified == 'ok' ? HttpStatus.created : HttpStatus.unauthorized;
        }
        await request.response.close();
      });

      await WebdavClient(url: _url(server), auth: digest()).request<String>(
        'GET',
        target: '/f.txt',
        configure: (options) => options.method = 'put',
      );
      expect(verified, 'ok');
    });
  });

  test('COPY retries a 409 at most once', () async {
    var copies = 0;
    final server = await _serve((request) async {
      await request.drain<void>();
      if (request.method == 'COPY') {
        copies++;
        request.response.statusCode = HttpStatus.conflict;
      } else {
        request.response.statusCode = HttpStatus.methodNotAllowed;
      }
      await request.response.close();
    });

    await expectLater(
      WebdavClient.noAuth(url: _url(server)).copy('/a.txt', '/f.txt/b.txt'),
      throwsA(isA<WebdavException>()),
    );
    expect(copies, 2);
  });

  group('parseAuthChallenges', () {
    test('splits several challenges on one line', () {
      final challenges = parseAuthChallenges([
        'Basic realm="a, b", Digest realm="r", nonce="n", qop="auth,auth-int"',
        'Bearer abc==',
      ]);
      expect(challenges.map((c) => c.scheme), ['basic', 'digest', 'bearer']);
      expect(challenges[0].params, 'realm="a, b"');
      expect(challenges[1].params, 'realm="r", nonce="n", qop="auth,auth-int"');
      expect(challenges[2].params, 'abc==');
    });

    test('keeps a parameter whose name looks like a scheme', () {
      final challenges = parseAuthChallenges(['Digest nonce = "n", realm="r"']);
      expect(challenges.single.params, 'nonce = "n", realm="r"');
    });
  });
}
