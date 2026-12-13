import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:saber/data/drive/drive_account_binding.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_authorization.dart';

/// Standalone Android probe only. No real account, grant or network client.
class DriveProbePlatform extends GoogleSignInPlatform {
  static const project = '123456-probe.apps.googleusercontent.com';
  static const email = 'worker@example.invalid';
  static const permission = 'simulated-permission';

  var scopes = 0, prompts = 0, identities = 0;
  @override
  bool supportsAuthenticate() => false;
  @override
  bool authorizationRequiresUserInteraction() => false;
  @override
  Future<void> clearAuthorizationToken(
    ClearAuthorizationTokenParams params,
  ) async {}
  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) => throw StateError('No server credentials in an offline worker');
  @override
  Future<void> signOut(SignOutParams params) async {}
  @override
  Future<void> disconnect(DisconnectParams params) =>
      throw StateError('No revocation in an offline worker');

  @override
  Future<void> init(InitParameters params) async {
    if (params.serverClientId != project)
      throw StateError('Unexpected OAuth project');
  }

  @override
  Future<AuthenticationResults?> attemptLightweightAuthentication(
    AttemptLightweightAuthenticationParameters params,
  ) async {
    prompts++;
    throw const GoogleSignInException(
      code: GoogleSignInExceptionCode.uiUnavailable,
    );
  }

  @override
  Future<AuthenticationResults> authenticate(
    AuthenticateParameters params,
  ) async {
    prompts++;
    throw const GoogleSignInException(
      code: GoogleSignInExceptionCode.uiUnavailable,
    );
  }

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async {
    final request = params.request;
    if (request.promptIfUnauthorized) prompts++;
    if (prompts != 0 ||
        request.email != email ||
        request.userId == null ||
        !request.userId!.startsWith('probe-') ||
        request.scopes.length != 1 ||
        request.scopes.single != driveScope)
      throw StateError('Unexpected authorization');
    scopes++;
    return const ClientAuthorizationTokenData(accessToken: 'test-only');
  }

  DriveAuthorization install(DriveBindingVault vault) {
    GoogleSignInPlatform.instance = this;
    return DriveAuthorization.forTesting(vault, (token, address) async {
      if (token != 'test-only' || address != email)
        throw StateError('Wrong grant');
      identities++;
      return permission;
    });
  }
}
