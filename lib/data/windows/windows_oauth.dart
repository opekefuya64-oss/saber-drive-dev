import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:saber/data/drive/drive_api.dart';

typedef SystemBrowser = Future<bool> Function(Uri url);
typedef WindowsHttpClient = http.Client Function();

http.Client windowsGoogleClient() =>
    IOClient(HttpClient()..badCertificateCallback = null);

enum WindowsLoginIssue implements Exception {
  configuration,
  browser,
  denied,
  cancelled,
  timedOut,
  network,
  credentials,
  account,
  vault,
}

/// Only Google's downloaded Desktop app credentials are accepted. Never
/// follow an endpoint from that file or use the Android or Web client.
class DesktopClient {
  const new _(this.id, this.secret);
  final String id;
  final String secret;

  static final _clientId = RegExp(
    r'^\d+-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com$',
  );

  factory checked(String id, String secret) {
    if (!_clientId.hasMatch(id) ||
        id.length > 256 ||
        !RegExp(r'^[A-Za-z0-9_-]{8,512}$').hasMatch(secret)) {
      throw WindowsLoginIssue.configuration;
    }
    return DesktopClient._(id, secret);
  }

  static Future<DesktopClient> read(File file) async {
    try {
      if (await file.length() > 65536) throw WindowsLoginIssue.configuration;
      final bytes = <int>[];
      await for (final part in file.openRead()) {
        if (bytes.length + part.length > 65536)
          throw WindowsLoginIssue.configuration;
        bytes.addAll(part);
      }
      final data = jsonDecode(utf8.decode(bytes));
      if (data
          case {
            'installed': {
              'client_id': final String id,
              'client_secret': final String secret,
              'redirect_uris': final List redirects,
            },
          }
          when !data.containsKey('web') &&
              redirects.any(
                (r) => const [
                  'http://localhost',
                  'http://localhost/',
                  'http://127.0.0.1',
                  'http://127.0.0.1/',
                ].contains(r),
              )) {
        return DesktopClient.checked(id, secret);
      }
    } catch (_) {
      // Parsing errors can include the secret. Do not attach the input or
      // original exception to a UI or diagnostic message.
    }
    throw WindowsLoginIssue.configuration;
  }
}

class WindowsGrant {
  const new(this.access, this.expiresAt, this.refresh);
  final String access;
  final DateTime expiresAt;
  final String? refresh;
}

/// Native-app OAuth: a short-lived IPv4 loopback callback in the system
/// browser, a fresh state and an S256 PKCE challenge for every attempt.
class WindowsOAuth {
  new({
    required this.browser,
    this.httpClient = windowsGoogleClient,
    this.timeout = const Duration(minutes: 3),
  });
  final SystemBrowser browser;
  final WindowsHttpClient httpClient;
  final Duration timeout;
  static final _random = Random.secure();
  static String _randomString() => base64Url
      .encode(List<int>.generate(32, (_) => _random.nextInt(256)))
      .replaceAll('=', '');

  Completer<String?>? _pending;
  var _cancelled = false;

  void cancel() {
    _cancelled = true;
    final pending = _pending;
    if (pending != null && !pending.isCompleted) pending.complete(null);
  }

  Future<WindowsGrant> authorize(
    DesktopClient client, {
    required bool remember,
  }) async {
    if (_pending != null) throw WindowsLoginIssue.cancelled;
    _cancelled = false;
    final response = _pending = Completer<String?>();
    HttpServer? listener;
    try {
      final server = listener = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
        shared: false,
      );
      final redirect = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: server.port,
        path: '/',
      );
      final state = _randomString();
      final verifier = _randomString();
      final challenge = base64Url
          .encode(sha256.convert(ascii.encode(verifier)).bytes)
          .replaceAll('=', '');
      server.listen(
        (request) async {
          try {
            final query = request.uri.queryParametersAll;
            final valid =
                request.method == 'GET' &&
                request.connectionInfo?.remoteAddress.isLoopback == true &&
                request.headers.value(HttpHeaders.hostHeader) ==
                    redirect.authority &&
                request.uri.path == '/' &&
                query['state']?.singleOrNull == state &&
                !response.isCompleted;
            final code = query['code']?.singleOrNull;
            final accepted =
                valid &&
                !query.containsKey('error') &&
                code != null &&
                code.isNotEmpty &&
                code.length <= 8192;
            final reply = request.response;
            reply.statusCode = valid ? 200 : 400;
            reply.headers
              ..contentType = ContentType('text', 'plain', charset: 'utf-8')
              ..set('Cache-Control', 'no-store')
              ..set('Referrer-Policy', 'no-referrer')
              ..set(
                'Content-Security-Policy',
                "default-src 'none'; frame-ancestors 'none'",
              );
            reply.write(
              accepted
                  ? 'Saber Drive Dev 已收到授权回调。请返回应用查看连接结果，可以关闭此页。'
                  : '没有完成登录。请返回 Saber Drive Dev。',
            );
            await reply.close().timeout(const Duration(seconds: 3));
            if (valid && !response.isCompleted)
              response.complete(accepted ? code : null);
          } catch (_) {
            // An unrelated local request cannot finish or cancel a login.
            try {
              await request.response.close();
            } catch (_) {}
          }
        },
        onError: (Object _) {
          if (!response.isCompleted) response.complete(null);
        },
      );
      final url = Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
        'client_id': client.id,
        'redirect_uri': redirect.toString(),
        'response_type': 'code',
        'scope': driveScope,
        'state': state,
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
        'access_type': remember ? 'offline' : 'online',
        'prompt': remember ? 'select_account consent' : 'select_account',
      });
      if (_cancelled) throw WindowsLoginIssue.cancelled;
      if (!await browser(url).timeout(const Duration(seconds: 15))) {
        throw WindowsLoginIssue.browser;
      }
      final code = await response.future.timeout(timeout);
      if (_cancelled) throw WindowsLoginIssue.cancelled;
      if (code == null) throw WindowsLoginIssue.denied;
      await server.close(force: true);
      listener = null;
      if (_cancelled) throw WindowsLoginIssue.cancelled;
      final grant = await _exchange(client, {
        'grant_type': 'authorization_code',
        'code': code,
        'code_verifier': verifier,
        'redirect_uri': redirect.toString(),
      });
      if (_cancelled) throw WindowsLoginIssue.cancelled;
      if (remember && grant.refresh == null)
        throw WindowsLoginIssue.credentials;
      return grant;
    } on WindowsLoginIssue {
      rethrow;
    } on TimeoutException {
      throw WindowsLoginIssue.timedOut;
    } catch (_) {
      throw WindowsLoginIssue.browser;
    } finally {
      _pending = null;
      await listener?.close(force: true);
    }
  }

  Future<WindowsGrant> renew(DesktopClient client, String refresh) => _exchange(
    client,
    {'grant_type': 'refresh_token', 'refresh_token': refresh},
  );

  Future<WindowsGrant> _exchange(
    DesktopClient client,
    Map<String, String> data,
  ) async {
    final transport = httpClient();
    const limit = Duration(seconds: 25);
    try {
      final request =
          http.Request('POST', Uri.https('oauth2.googleapis.com', '/token'))
            ..followRedirects = false
            ..bodyFields = {
              'client_id': client.id,
              'client_secret': client.secret,
              ...data,
            };
      final response = await transport.send(request).timeout(limit);
      if (response.statusCode == 429 || response.statusCode >= 500) {
        throw WindowsLoginIssue.network;
      }
      if (response.statusCode != 200) throw WindowsLoginIssue.credentials;
      final bytes = <int>[];
      await for (final part in response.stream.timeout(limit)) {
        if (bytes.length + part.length > 65536)
          throw WindowsLoginIssue.credentials;
        bytes.addAll(part);
      }
      final raw = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final scope = raw['scope'];
      // No incremental consent or wider Drive permission, even if another
      // application in this project previously requested other scopes.
      if (scope != null && scope != driveScope) throw WindowsLoginIssue.denied;
      final access = raw['access_token'] as String;
      final expires = raw['expires_in'] as int;
      final refresh = raw['refresh_token'] as String?;
      if (raw['token_type'] != 'Bearer' ||
          expires <= 0 ||
          expires > 86400 ||
          !_token(access) ||
          (refresh != null && !_token(refresh))) {
        throw WindowsLoginIssue.credentials;
      }
      return WindowsGrant(
        access,
        DateTime.now().add(Duration(seconds: expires)),
        refresh,
      );
    } on WindowsLoginIssue {
      rethrow;
    } on IOException {
      throw WindowsLoginIssue.network;
    } on http.ClientException {
      throw WindowsLoginIssue.network;
    } on TimeoutException {
      throw WindowsLoginIssue.network;
    } catch (_) {
      throw WindowsLoginIssue.credentials;
    } finally {
      transport.close();
    }
  }

  static bool _token(String token) =>
      token.isNotEmpty &&
      token.length < 16384 &&
      !token.contains(RegExp(r'[\x00-\x20\x7f]'));
}
