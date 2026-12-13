import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saber/data/drive/drive_account_binding.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_authorization.dart';

/// The actual Dart GoogleSignIn SDK calls this offline implementation rather
/// than a signed-in Android device. All identifiers and grants are synthetic.
class _Google extends GoogleSignInPlatform {
  var initializations = 0, restores = 0, interactions = 0, cleared = 0;
  var user = 'one';
  var granted = false;
  var headless = false;
  Completer<void>? pendingAuthorization;
  final requests = <AuthorizationRequestDetails>[];

  AuthenticationResults login() => AuthenticationResults(
    user: GoogleSignInUserData(email: '$user@example.invalid', id: user),
    authenticationTokens: const AuthenticationTokenData(idToken: null),
  );
  @override
  Future<void> init(InitParameters params) async {
    initializations++;
    await Future<void>.delayed(Duration.zero);
  }

  @override
  Future<AuthenticationResults?> attemptLightweightAuthentication(
    AttemptLightweightAuthenticationParameters params,
  ) async {
    restores++;
    if (headless) {
      throw const GoogleSignInException(
        code: GoogleSignInExceptionCode.uiUnavailable,
      );
    }
    return login();
  }

  @override
  bool supportsAuthenticate() => true;
  @override
  Future<AuthenticationResults> authenticate(
    AuthenticateParameters params,
  ) async {
    interactions++;
    return login();
  }

  @override
  bool authorizationRequiresUserInteraction() => false;
  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async {
    final request = params.request;
    requests.add(request);
    await pendingAuthorization?.future;
    if (request.promptIfUnauthorized) {
      interactions++;
      granted = true;
    }
    if (!granted) return null;
    return ClientAuthorizationTokenData(
      accessToken: 'fixture-${request.userId}-$cleared',
    );
  }

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) => throw StateError('No server credentials in the lab');
  @override
  Future<void> clearAuthorizationToken(
    ClearAuthorizationTokenParams params,
  ) async {
    cleared++;
  }

  @override
  Future<void> signOut(SignOutParams params) async {}
  @override
  Future<void> disconnect(DisconnectParams params) =>
      throw StateError('No revocation');
}

class _Vault implements DriveBindingVault {
  var reads = 0;
  String? stored;
  Completer<String?>? pending;
  Completer<void>? pausedWrite;

  @override
  Future<String?> read() async {
    reads++;
    return pending == null ? stored : await pending!.future;
  }

  @override
  Future<void> write(String value) async {
    if (pausedWrite case final pending?) await pending.future;
    stored = value;
  }

  @override
  Future<void> clear() async => stored = null;
}

void main() {
  const clientId = '123456-offline.apps.googleusercontent.com';
  const email = 'one@example.invalid';
  final owner = driveAccountKey('$clientId:one');
  final google = _Google();
  late _Vault vault;
  late DriveAuthorization auth;
  late String permission;
  late int verifications;
  late int reject;
  late String hint;
  Future<String> verify(String token, String address) async {
    verifications++;
    expect(token, startsWith('fixture-'));
    expect(address, contains('@example.invalid'));
    if (reject > 0) {
      reject--;
      throw const DriveFailure(
        DriveFailureCode.authorization,
        'about',
        status: 401,
      );
    }
    return permission;
  }

  final requiredLogin = throwsA(
    isA<DriveFailure>().having(
      (e) => e.code,
      'reason',
      DriveFailureCode.authorization,
    ),
  );
  setUpAll(() {
    final prior = GoogleSignInPlatform.instance;
    GoogleSignInPlatform.instance = google;
    addTearDown(() => GoogleSignInPlatform.instance = prior);
  });
  setUp(() {
    vault = _Vault();
    permission = 'drive-user-one';
    verifications = 0;
    reject = 0;
    hint = (DriveAccountBinding(
      'one',
      email,
    )..permission = permission).encode(clientId);
    vault.stored = hint;
    auth = DriveAuthorization.forTesting(vault, verify);
    google.user = 'one';
    google.headless = false;
    google.granted = false;
    google.pendingAuthorization = null;
    google.requests.clear();
    google.initializations = 0;
    google.interactions = 0;
    google.cleared = 0;
    google.restores = 0;
  });

  test(
    'simultaneous resume and settings share one SDK initialization',
    () async {
      await Future.wait(List.generate(7, (_) => auth.configure(clientId)));
      expect(google.initializations, 1);
      await expectLater(
        auth.configure('456-other.apps.googleusercontent.com'),
        requiredLogin,
      );
    },
  );
  test('multiple foreground wakeups share one silent restore', () async {
    await auth.configure(clientId);
    final responses = await Future.wait(
      List.generate(10, (_) => auth.restore(owner)),
    );
    expect(responses, everyElement(isTrue));
    expect(vault.reads, 1);
    expect(google.restores, 0);
    expect(google.interactions, 0);
  });

  test(
    'late silent response cannot sign a user back in after sign-out',
    () async {
      await auth.configure(clientId);
      vault.pending = Completer<String?>();
      final first = auth.restore(owner);
      await Future<void>.delayed(Duration.zero);
      expect(vault.reads, 1);
      await auth.signOut();
      vault.pending!.complete(hint);
      expect(await first, isFalse);
      expect(auth.storageIdentity, isNull);
      expect(google.interactions, 0);
    },
  );
  test(
    'a foreground account choice wins against delayed silent recovery',
    () async {
      await auth.configure(clientId);
      vault.pending = Completer<String?>();
      final pending = auth.restore(owner);
      await Future<void>.delayed(Duration.zero);
      expect(vault.reads, 1);
      google.user = 'two';
      await auth.signIn();
      vault.pending!.complete(hint);
      expect(await pending, isFalse);
      expect(auth.accountId, 'two');
      expect(google.interactions, 1);
    },
  );
  test(
    'only drive.file can be requested, a 401 refresh is silent and isolated',
    () async {
      await auth.configure(clientId);
      expect(await auth.restore(owner), isTrue);
      expect(await auth.hasDriveAccess(), isFalse);
      final provider = auth.tokenProvider();
      await expectLater(provider(), requiredLogin);
      expect(google.interactions, 0);
      await auth.grantDriveAccess();
      expect(await auth.hasDriveAccess(), isTrue);
      final first = await provider();
      final refreshed = await provider(rejectedToken: first);
      expect(refreshed, isNot(first));
      expect(google.cleared, 1);
      // Re-identifying a remembered account and granting access both require
      // the explicit foreground action. No silent refresh can issue a prompt.
      expect(google.interactions, 2);
      expect(
        google.requests.where((r) => r.promptIfUnauthorized),
        hasLength(1),
      );
      for (final request in google.requests) {
        expect(request.scopes, [driveScope]);
        expect(request.userId, 'one');
        expect(request.email, email);
      }
      await auth.signOut();
      google.user = 'two';
      await auth.signIn();
      await expectLater(provider(), requiredLogin);
      expect(await auth.tokenProvider()(), isNot(refreshed));
    },
  );
  test(
    'old providers cannot survive signing out and restoring the same user',
    () async {
      await auth.configure(clientId);
      await auth.restore(owner);
      google.granted = true;
      final before = auth.tokenProvider();
      await before();
      await auth.signOut();
      vault.stored = hint;
      await auth.restore(owner);
      expect(auth.accountId, 'one');
      await expectLater(before(), requiredLogin);
      expect(await auth.tokenProvider()(), isNotEmpty);
    },
  );

  test(
    'a new Android worker must never request a Credential Manager UI',
    () async {
      await auth.configure(clientId);
      google.headless = true;
      vault.stored = null;
      expect(await auth.restore(owner), isFalse);
      expect(google.restores, 0);
      expect(google.interactions, 0);
      expect(google.requests, isEmpty);
    },
  );

  test('scope lookup cannot complete in a different session', () async {
    await auth.configure(clientId);
    await auth.restore(owner);
    google.granted = true;
    final response = Completer<void>();
    google.pendingAuthorization = response;
    final pending = auth.hasDriveAccess();
    await Future<void>.delayed(Duration.zero);
    expect(google.requests, hasLength(1));
    await auth.signOut();
    response.complete();
    expect(await pending, isFalse);
    expect(verifications, 0);
  });

  test(
    'a cold worker can use only a foreground-verified account without UI',
    () async {
      vault.stored = null;
      await auth.configure(clientId);
      await auth.signIn();
      await expectLater(auth.remember(), requiredLogin);
      await auth.grantDriveAccess();
      expect(await auth.hasDriveAccess(), isTrue);
      await auth.remember();
      final json = jsonDecode(vault.stored!) as Map<String, dynamic>;
      expect(
        json.keys,
        unorderedEquals(['id', 'email', 'client', 'permission', 'session']),
      );
      expect(vault.stored, isNot(contains('fixture-')));
      expect(json['permission'], permission);
      final cold = DriveAuthorization.forTesting(vault, verify);
      google.headless = true;
      google.interactions = 0;
      google.requests.clear();
      await cold.configure(clientId);
      expect(await cold.restore(owner), isTrue);
      expect(cold.storageIdentity, '$clientId:one');
      expect(await cold.hasDriveAccess(), isTrue);
      final provider = cold.tokenProvider();
      final first = await provider();
      expect(await provider(), first);
      expect(await provider(rejectedToken: first), isNot(first));
      expect(google.cleared, 1);
      expect(google.interactions, 0);
      expect(google.restores, 0);
      for (final request in google.requests) {
        expect(request.promptIfUnauthorized, isFalse);
        expect(request.userId, 'one');
        expect(request.email, email);
        expect(request.scopes, [driveScope]);
      }
      await auth.signOut();
      expect(vault.stored, isNull);
      await expectLater(provider(), requiredLogin);
    },
  );

  test('cold restore fails closed for stale ownership, corrupt vault or other project', () async {
    await auth.configure(clientId);
    for (final corrupt in [
      null,
      '[]',
      '{',
      '{"id":"one"}',
      hint.replaceAll(clientId, 'other'),
    ]) {
      vault.stored = corrupt;
      expect(await auth.restore(owner), isFalse);
    }
    vault.stored = hint;
    expect(await auth.restore(driveAccountKey('$clientId:two')), isFalse);
    expect(google.requests, isEmpty);
    expect(() => auth.tokenProvider(), requiredLogin);
    expect(await auth.restore(owner), isTrue);
    expect(await auth.restore(driveAccountKey('$clientId:two')), isFalse);
  });

  test(
    'a reassigned email or a changed Drive permission never yields a bearer',
    () async {
      await auth.configure(clientId);
      await auth.restore(owner);
      google.granted = true;
      permission = 'someone-else';
      expect(await auth.hasDriveAccess(), isFalse);
      await expectLater(auth.tokenProvider()(), requiredLogin);
      expect(verifications, 2);
      google.user = 'two';
      await expectLater(auth.grantDriveAccess(), requiredLogin);
      expect(google.requests.where((r) => r.promptIfUnauthorized), isEmpty);
      expect(vault.stored, hint);
    },
  );

  test('revocation or a same-account login in a different engine fences cached tokens', () async {
    await auth.configure(clientId);
    await auth.restore(owner);
    google.headless = true;
    final tokens = auth.tokenProvider();
    await expectLater(tokens(), requiredLogin);
    expect(google.interactions, 0);
    google.granted = true;
    await tokens();
    vault.stored = (DriveAccountBinding(
      'one',
      email,
    )..permission = permission).encode(clientId);
    expect(vault.stored, isNot(hint));
    await expectLater(tokens(), requiredLogin);
    await expectLater(tokens(rejectedToken: 'ignored'), requiredLogin);
    expect(google.cleared, 0);
  });

  test(
    'token rejected by account check is refreshed once then blocked',
    () async {
      await auth.configure(clientId);
      await auth.restore(owner);
      google.granted = true;
      reject = 1;
      expect(await auth.tokenProvider()(), 'fixture-one-1');
      expect(google.cleared, 1);
      reject = 2;
      await expectLater(auth.tokenProvider()(), requiredLogin);
      expect(google.cleared, 2);
      expect(reject, 0);
      expect(google.interactions, 0);
    },
  );

  test('logout during a vault write still clears the late binding', () async {
    await auth.configure(clientId);
    await auth.signIn();
    google.granted = true;
    await auth.hasDriveAccess();
    vault.pausedWrite = Completer<void>();
    final pending = expectLater(auth.remember(), requiredLogin);
    await Future<void>.delayed(Duration.zero);
    final logout = auth.signOut();
    vault.pausedWrite!.complete();
    await Future.wait([pending, logout]);
    expect(vault.stored, isNull);
    expect(auth.accountId, isNull);
  });

  test(
    'scope checks use only the Drive about endpoint and reject missing users',
    () async {
      var result = <String, String>{
        'emailAddress': email.toUpperCase(),
        'permissionId': permission,
      };
      final transport = MockClient((request) async {
        expect(request.method, 'GET');
        expect(request.url.host, 'www.googleapis.com');
        expect(request.url.path, '/drive/v3/about');
        expect(request.url.queryParameters, {
          'fields': 'user(emailAddress,permissionId)',
        });
        return http.Response(jsonEncode({'user': result}), 200);
      });
      final api = DriveApi(transport, ({rejectedToken}) async => 'fake');
      addTearDown(api.close);
      expect(await api.permissionFor(email), permission);
      result['emailAddress'] = 'two@example.invalid';
      await expectLater(api.permissionFor(email), requiredLogin);
      result.remove('emailAddress');
      await expectLater(api.permissionFor(email), requiredLogin);
      result = {'emailAddress': email};
      await expectLater(api.permissionFor(email), requiredLogin);
    },
  );

  test(
    'isolated secure storage adapter removes the binding on logout',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      const storage = AndroidDriveBindingVault();
      await storage.write(hint);
      expect(await storage.read(), hint);
      await storage.clear();
      expect(await storage.read(), isNull);
    },
  );
}
