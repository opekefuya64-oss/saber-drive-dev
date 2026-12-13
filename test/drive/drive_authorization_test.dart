import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_authorization.dart';

/// The actual Dart GoogleSignIn SDK calls this offline implementation rather
/// than a signed-in Android device. All identifiers and grants are synthetic.
class _Google extends GoogleSignInPlatform {
  var initializations = 0, restores = 0, interactions = 0, cleared = 0;
  var user = 'one';
  var granted = false;
  final restoresPending = <Completer<AuthenticationResults?>>[];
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
    if (restoresPending.isNotEmpty) return restoresPending.removeAt(0).future;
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

void main() {
  const clientId = '123456-offline.apps.googleusercontent.com';
  final auth = DriveAuthorization.instance;
  final google = _Google();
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
  setUp(() async {
    await auth.signOut();
    google.user = 'one';
    google.granted = false;
    google.pendingAuthorization = null;
    google.restoresPending.clear();
    google.requests.clear();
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
      List.generate(10, (_) => auth.restore()),
    );
    expect(responses, everyElement(isTrue));
    expect(google.restores, 1);
    expect(google.interactions, 0);
  });

  test(
    'late silent response cannot sign a user back in after sign-out',
    () async {
      await auth.configure(clientId);
      final late = Completer<AuthenticationResults?>();
      google.restoresPending.add(late);
      final first = auth.restore();
      await Future<void>.delayed(Duration.zero);
      await auth.signOut();
      late.complete(google.login());
      expect(await first, isFalse);
      expect(auth.storageIdentity, isNull);
      expect(google.interactions, 0);
    },
  );
  test(
    'a foreground account choice wins against delayed silent recovery',
    () async {
      await auth.configure(clientId);
      final old = google.login();
      final delayed = Completer<AuthenticationResults?>();
      google.restoresPending.add(delayed);
      final pending = auth.restore();
      await Future<void>.delayed(Duration.zero);
      google.user = 'two';
      await auth.signIn();
      delayed.complete(old);
      await pending;
      expect(auth.accountId, 'two');
      expect(google.interactions, 1);
    },
  );
  test(
    'only drive.file can be requested, a 401 refresh is silent and isolated',
    () async {
      await auth.configure(clientId);
      expect(await auth.restore(), isTrue);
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
      expect(google.interactions, 1);
      for (final request in google.requests) {
        expect(request.scopes, [driveScope]);
        expect(request.userId, 'one');
      }
      await auth.signOut();
      google.user = 'two';
      await auth.restore();
      await expectLater(provider(), requiredLogin);
      expect(await auth.tokenProvider()(), isNot(refreshed));
    },
  );
  test(
    'old providers cannot survive signing out and restoring the same user',
    () async {
      await auth.configure(clientId);
      await auth.restore();
      google.granted = true;
      final before = auth.tokenProvider();
      await before();
      await auth.signOut();
      await auth.restore();
      expect(auth.accountId, 'one');
      await expectLater(before(), requiredLogin);
      expect(await auth.tokenProvider()(), isNotEmpty);
    },
  );

  test('scope lookup cannot complete in a different session', () async {
    await auth.configure(clientId);
    await auth.restore();
    google.granted = true;
    final response = Completer<void>();
    google.pendingAuthorization = response;
    final pending = auth.hasDriveAccess();
    await auth.signOut();
    response.complete();
    expect(await pending, isFalse);
  });
}
