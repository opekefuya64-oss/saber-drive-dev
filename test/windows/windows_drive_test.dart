import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/drive/drive_account_binding.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_library.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/tools/stroke_properties.dart';
import 'package:saber/data/windows/windows_drive.dart';
import 'package:saber/data/windows/windows_oauth.dart';
import 'package:saber/pages/windows/windows_drive_panel.dart';

import '../utils/simulated_drive.dart';
import '../utils/test_mock_channel_handlers.dart';

final _client = DesktopClient.checked(
  '123-windows-test.apps.googleusercontent.com',
  'PLACEHOLDER_ONLY',
);
final _denied = throwsA(
  isA<DriveFailure>().having(
    (error) => error.code,
    'reason',
    DriveFailureCode.authorization,
  ),
);

class _Vault implements DriveBindingVault {
  String? saved;
  @override
  Future<void> write(String value) async => saved = value;
  @override
  Future<String?> read() async => saved;
  @override
  Future<void> clear() async => saved = null;
}

/// Hit only the real loopback socket. Google requests below never leave a
/// MockClient. Flutter installs a dummy client in some test environments.
class _Loopback extends HttpOverrides;

Future<int> _reply(Uri auth, Map<String, dynamic> query) async {
  final redirect = Uri.parse(auth.queryParameters['redirect_uri']!);
  if (redirect.host != '127.0.0.1' ||
      !redirect.hasPort ||
      redirect.scheme != 'http') {
    throw StateError('non-local callback');
  }
  final io = _Loopback().createHttpClient(null)..findProxy = (_) => 'DIRECT';
  try {
    final request = await io.getUrl(redirect.replace(queryParameters: query));
    request.followRedirects = false;
    final page = await request.close();
    final body = await utf8.decodeStream(page);
    expect(page.headers.value('Cache-Control'), 'no-store');
    expect(body, isNot(contains('one-time-test-code')));
    return page.statusCode;
  } finally {
    io.close(force: true);
  }
}

class _Google {
  final server = SimDrive();
  final vault = _Vault();
  final launches = <Uri>[];
  final tokens = <Map<String, String>>[];
  final drive = <Uri>[];
  final calls = <String>[];
  final badStates = <int>[];
  var permission = 'first-test-user';
  String scope = driveScope;
  String? refresh = 'test-renewal';
  var rejectOnce = false;
  var deny = false;
  Future<void> Function()? duringRenewal;
  late final oauth = WindowsOAuth(
    browser: (url) async {
      launches.add(url);
      final state = url.queryParameters['state']!;
      badStates.add(await _reply(url, {'state': 'wrong', 'code': 'noise'}));
      badStates.add(
        await _reply(url, {
          'state': [state, state],
          'code': 'noise',
        }),
      );
      final result = await _reply(url, {
        'state': state,
        if (deny) 'error': 'access_denied' else 'code': 'one-time-test-code',
      });
      return result == 200;
    },
    httpClient: () => MockClient(_handle),
    timeout: const Duration(seconds: 2),
  );
  WindowsDrive reader(Directory dir) => WindowsDrive(
    support: Directory(p.join(dir.path, 'desktop')),
    oauth: oauth,
    vault: vault,
  );

  Future<http.Response> _handle(http.Request r) async {
    calls.add('${r.method} ${r.url.host} ${r.url.path} ${r.followRedirects}');
    if (r.url.host == 'oauth2.googleapis.com') {
      tokens.add(r.bodyFields);
      if (r.bodyFields['grant_type'] == 'refresh_token') {
        await duringRenewal?.call();
      }
      return http.Response(
        jsonEncode({
          'token_type': 'Bearer',
          'access_token': 'test-only',
          'expires_in': 3600,
          'scope': scope,
          if (refresh != null) 'refresh_token': refresh,
        }),
        200,
      );
    }
    if (r.url.path == '/drive/v3/about') {
      return http.Response(
        jsonEncode({
          'user': {'permissionId': permission},
        }),
        200,
      );
    }
    drive.add(r.url);
    if (rejectOnce) {
      rejectOnce = false;
      return http.Response('', 401);
    }
    return server.handle(r);
  }

  Future<String> seed(Directory dir) async {
    final storage = await Directory(p.join(dir.path, 'tablet')).create();
    await QueuedDriveSample(storage, 'demo').activate();
    final writer = DriveWorkspace.sample(storage, 'demo');
    final original = await writer.generate();
    await writer.requestNow();
    final api = server.client();
    try {
      expect(await writer.pump(api, allowed: () => true), isFalse);
    } finally {
      api.close();
    }
    return original.digest;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
  });
  late Directory temp;
  late _Google google;
  late WindowsDrive app;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('win-reader-');
    google = _Google();
    app = google.reader(temp);
  });
  tearDown(() async {
    await temp.delete(recursive: true);
  });

  test(
    'only downloaded desktop clients are accepted, endpoints stay fixed',
    () async {
      final file = File(p.join(temp.path, 'desktop.json'));
      final installed = {
        'client_id': _client.id,
        'client_secret': _client.secret,
        'redirect_uris': ['http://localhost'],
        'token_uri': 'https://example.invalid',
      };
      await file.writeAsString(jsonEncode({'installed': installed}));
      expect((await DesktopClient.read(file)).id, _client.id);
      for (final invalid in [
        {'web': installed},
        {'web': {}, 'installed': installed},
        {
          'installed': {
            ...installed,
            'redirect_uris': ['https://example.invalid'],
          },
        },
        {
          'installed': {...installed, 'client_secret': ''},
        },
        {
          'installed': {...installed, 'client_id': 'bad-client'},
        },
      ]) {
        await file.writeAsString(jsonEncode(invalid));
        await expectLater(
          DesktopClient.read(file),
          throwsA(WindowsLoginIssue.configuration),
        );
      }
      await file.writeAsString('x' * 65537);
      await expectLater(
        DesktopClient.read(file),
        throwsA(WindowsLoginIssue.configuration),
      );
    },
  );

  test('real loopback, PKCE S256, unpredictable state, no automatic consent or token retention', () async {
    google.refresh = null;
    await app.restore();
    expect(google.calls, isEmpty);
    await app.connect(_client, remember: false);
    expect(app.connected, isTrue);
    expect(app.remembered, isFalse);
    expect(google.vault.saved, isNull);
    expect(google.badStates, [400, 400]);
    expect(google.drive, isEmpty);
    final auth = google.launches.single;
    final q = auth.queryParameters;
    final body = google.tokens.single;
    expect(auth.origin, 'https://accounts.google.com');
    expect(auth.path, '/o/oauth2/v2/auth');
    expect(q['client_id'], _client.id);
    expect(q['scope'], driveScope);
    expect(q['access_type'], 'online');
    expect(q['code_challenge_method'], 'S256');
    expect(q['state']!.length, greaterThanOrEqualTo(43));
    expect(auth.toString(), isNot(contains(_client.secret)));
    expect(body['code'], 'one-time-test-code');
    expect(body['redirect_uri'], q['redirect_uri']);
    final hash = sha256.convert(ascii.encode(body['code_verifier']!));
    expect(
      q['code_challenge'],
      base64Url.encode(hash.bytes).replaceAll('=', ''),
    );
    expect(google.calls, [
      'POST oauth2.googleapis.com /token false',
      'GET www.googleapis.com /drive/v3/about false',
    ]);
    final old = app.library();
    await app.disconnect();
    await app.connect(_client, remember: false);
    expect(google.launches.last.queryParameters['state'], isNot(q['state']));
    expect(
      google.launches.last.queryParameters['code_challenge'],
      isNot(q['code_challenge']),
    );
    await expectLater(old.listing(), _denied);
    await app.disconnect();
    expect(app.connected, isFalse);
    expect(google.vault.saved, isNull);
  });

  test(
    'denial, over-broad grant or missing renewal never activates the reader',
    () async {
      google.deny = true;
      await expectLater(
        app.connect(_client, remember: false),
        throwsA(WindowsLoginIssue.denied),
      );
      expect(google.calls, isEmpty);
      google.deny = false;
      google.scope = '$driveScope extra';
      await expectLater(
        app.connect(_client, remember: false),
        throwsA(WindowsLoginIssue.denied),
      );
      google.scope = driveScope;
      google.refresh = null;
      await expectLater(
        app.connect(_client, remember: true),
        throwsA(WindowsLoginIssue.credentials),
      );
      expect(app.connected, isFalse);
      expect(google.vault.saved, isNull);
      expect(google.drive, isEmpty);
    },
  );

  test('aborted and timed-out grants close their callback listeners', () async {
    final url = Completer<Uri>();
    final oauth = WindowsOAuth(
      browser: (uri) async {
        url.complete(uri);
        return true;
      },
      httpClient: () => throw StateError('unexpected token exchange'),
    );
    final waiting = oauth.authorize(_client, remember: false);
    final uri = await url.future;
    oauth.cancel();
    await expectLater(waiting, throwsA(WindowsLoginIssue.cancelled));
    await expectLater(
      _reply(uri, {'state': 'no'}),
      throwsA(isA<SocketException>()),
    );
    final expiry = WindowsOAuth(
      browser: (_) async => true,
      timeout: const Duration(milliseconds: 50),
    );
    await expectLater(
      expiry.authorize(_client, remember: false),
      throwsA(WindowsLoginIssue.timedOut),
    );
  });

  test('GET-only transport rejects writes, ID allocation, header overrides and untrusted hosts', () async {
    var sends = 0, current = true;
    final client = ReadOnlyDriveClient(
      MockClient((request) async {
        sends++;
        return http.Response('', 200);
      }),
      active: () => current,
    );
    addTearDown(client.close);
    final url = Uri.https('www.googleapis.com', '/drive/v3/files');
    await client.get(url);
    for (final method in ['PATCH', 'PUT', 'DELETE', 'POST']) {
      await expectLater(client.send(http.Request(method, url)), _denied);
    }
    for (final bad in [
      url.replace(scheme: 'http'),
      url.replace(host: 'example.invalid'),
      url.replace(port: 444),
      url.replace(path: '/drive/v3/files/generateIds'),
      url.replace(path: '/upload/drive/v3/files'),
      url.replace(path: '/drive/v3/files/id/permissions'),
      url.replace(userInfo: 'user'),
    ]) {
      await expectLater(client.get(bad), _denied);
    }
    await expectLater(
      client.get(url, headers: {'X-HTTP-Method-Override': 'DELETE'}),
      _denied,
    );
    current = false;
    await expectLater(client.get(url), _denied);
    expect(sends, 1);
  });

  test('remembered session starts offline, renews after 401, rejects another account', () async {
    await app.connect(_client, remember: true);
    expect(google.launches.single.queryParameters['access_type'], 'offline');
    expect(google.vault.saved, isNot(contains('test-only')));
    expect(google.vault.saved, isNot(contains('one-time-test-code')));
    final cold = google.reader(temp);
    final previous = google.calls.length;
    await cold.restore();
    expect(cold.connected, isTrue);
    expect(cold.verified, isFalse);
    expect(google.calls.length, previous);
    final library = cold.library();
    final api = library.createClient();
    addTearDown(api.close);
    google.refresh = 'rotated-fixture';
    expect(await api.metadata('absent'), isNull);
    expect(google.vault.saved, contains('rotated-fixture'));
    expect(google.tokens.last['refresh_token'], 'test-renewal');
    google.rejectOnce = true;
    expect(await api.metadata('absent'), isNull);
    expect(google.tokens.length, 3);
    expect(google.tokens.last['refresh_token'], 'rotated-fixture');
    expect(google.launches, hasLength(1));
    final oldRoot = library.workspace.base.path;
    final oldLabel = cold.accountLabel;
    google.permission = 'another-test-user';
    google.rejectOnce = true;
    final before = google.drive.length;
    await expectLater(api.metadata('absent'), _denied);
    expect(google.drive.length, before + 1);
    await cold.disconnect();
    await cold.connect(_client, remember: false);
    expect(cold.accountLabel, isNot(oldLabel));
    expect(cold.library().workspace.base.path, isNot(oldRoot));
    await expectLater(library.refresh(), _denied);
    await expectLater(api.metadata('old'), _denied);
    expect(google.vault.saved, isNull);
  });

  test(
    'concurrent renewal has one owner and late completion cannot undo logout',
    () async {
      await app.connect(_client, remember: true);
      final cold = google.reader(temp);
      await cold.restore();
      final api = cold.library().createClient();
      addTearDown(api.close);
      final started = Completer<void>(), finish = Completer<void>();
      google.duringRenewal = () async {
        started.complete();
        await finish.future;
      };
      final a = expectLater(api.metadata('first'), _denied);
      await started.future;
      final b = expectLater(api.metadata('second'), _denied);
      await cold.disconnect();
      finish.complete();
      await Future.wait([a, b]);
      expect(google.tokens, hasLength(2));
      expect(google.drive, isEmpty);
      expect(google.vault.saved, isNull);
      expect(cold.connected, isFalse);
    },
  );

  test(
    'unpaired saved credentials are ignored without any network activity',
    () async {
      await app.connect(_client, remember: true);
      final saved = google.vault.saved;
      await app.disconnect();
      google.vault.saved = saved;
      final calls = google.calls.length;
      await expectLater(
        google.reader(temp).restore(),
        throwsA(WindowsLoginIssue.vault),
      );
      expect(google.calls, hasLength(calls));
    },
  );

  test('readable sample PDF is short-lived, no source downloaded until explicit restore', () async {
    final digest = await google.seed(temp);
    final server = google.server;
    final before = (
      server.reserved,
      server.commits,
      server.sessions,
      server.patches,
    );
    await app.connect(_client, remember: false);
    final library = app.library();
    expect(await library.refresh(), 1);
    final item = (await library.listing()).single;
    expect(item.state, LibraryState.remote);
    expect(item.source, item.pdf);
    late File preview;
    var bytes = 0;
    await library.viewSamplePdf(item.id, (file) async {
      preview = file;
      final doc = await PdfDocument.openFile(
        file.path,
        useProgressiveLoading: true,
      );
      try {
        expect(
          (await doc.pages.first.loadText())!.fullText,
          contains('Linear algebra'),
        );
      } finally {
        await doc.dispose();
      }
    }, progress: (done, total) => bytes = done);
    expect(bytes, server.pdf.bytes.length);
    expect(preview.existsSync(), isFalse);
    expect((await library.listing()).single.local, 0);
    expect(
      google.drive
          .where((e) => e.queryParameters['alt'] == 'media')
          .single
          .pathSegments
          .last,
      server.pdf.id,
    );
    expect((await library.open(item.id)).digest, digest);
    expect((await library.listing()).single.local, greaterThan(0));
    expect((
      server.reserved,
      server.commits,
      server.sessions,
      server.patches,
    ), before);
    expect(
      google.drive.every((url) => url.host == 'www.googleapis.com'),
      isTrue,
    );
    expect(
      google.calls
          .skip(1)
          .every(
            (request) =>
                request.startsWith('GET ') && request.endsWith(' false'),
          ),
      isTrue,
    );
  });

  test(
    'cancelled, damaged or changed-in-flight PDFs never reach the viewer',
    () async {
      await google.seed(temp);
      await app.connect(_client, remember: false);
      final library = app.library();
      await library.refresh();
      final item = (await library.listing()).single;
      var displayed = 0;
      Future<void> show(File file) async => displayed++;
      await expectLater(
        library.viewSamplePdf(item.id, show, cancelled: () => true),
        throwsA(isA<DriveDownloadCancelled>()),
      );
      google.server.corruptDownload = true;
      await expectLater(
        library.viewSamplePdf(item.id, show),
        throwsA(isA<DriveFailure>()),
      );
      google.server.corruptDownload = false;
      google.server.duringDownload = () {
        google.server.source.version++;
      };
      await expectLater(
        library.viewSamplePdf(item.id, show),
        throwsA(isA<DriveFailure>()),
      );
      expect(displayed, 0);
      expect((await library.listing()).single.local, 0);
      expect(
        library.workspace.base.listSync().where(
          (f) => p.basename(f.path).startsWith('read-'),
        ),
        isEmpty,
      );
    },
  );

  testWidgets(
    'Drive panel requests no login by itself and remembers only on opt-in',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: WindowsDrivePanel(reader: google.reader(temp))),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('选择 JSON 并登录'), findsOneWidget);
      expect(
        tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        isFalse,
      );
      expect(google.launches, isEmpty);
      expect(google.calls, isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
