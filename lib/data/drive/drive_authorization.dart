import 'package:google_sign_in/google_sign_in.dart';
import 'package:saber/data/drive/drive_api.dart';

class DriveAuthorization {
  static final instance = DriveAuthorization._();
  new _();

  static const _scopes = [driveScope];
  static final _clientIdPattern = RegExp(
    r'^[0-9]+-[a-zA-Z0-9_-]+\.apps\.googleusercontent\.com$',
  );
  final _signIn = GoogleSignIn.instance;
  String? _configuredId;
  GoogleSignInAccount? _account;

  String? get accountId => _account?.id;
  String? get accountLabel => _account?.email;
  String? get storageIdentity =>
      _account == null ? null : '$_configuredId:${_account!.id}';

  static void validateClientId(String clientId) {
    if (!_clientIdPattern.hasMatch(clientId)) {
      throw const DriveFailure(
        DriveFailureCode.authorization,
        'Enter the Web OAuth client ID',
      );
    }
  }

  Future<void> configure(String clientId) async {
    validateClientId(clientId);
    if (_configuredId == clientId) return;
    if (_configuredId != null) {
      throw const DriveFailure(
        DriveFailureCode.authorization,
        'Client ID saved for next launch. Restart the app.',
      );
    }
    await _signIn.initialize(serverClientId: clientId);
    _configuredId = clientId;
  }

  Future<bool> restore() async {
    _account ??= await _signIn.attemptLightweightAuthentication();
    return _account != null;
  }

  Future<void> signIn() async {
    _account ??= await _signIn.authenticate();
  }

  Future<bool> hasDriveAccess() async =>
      await _account?.authorizationClient.authorizationForScopes(_scopes) !=
      null;

  Future<void> grantDriveAccess() async {
    final account = _account;
    if (account == null) throw _loginRequired;
    await account.authorizationClient.authorizeScopes(_scopes);
  }

  Future<void> signOut() async {
    // Invalidate existing account-bound token providers before any await.
    _account = null;
    await _signIn.signOut();
  }

  static const _loginRequired = DriveFailure(
    DriveFailureCode.authorization,
    'Google login or Drive authorization required',
  );

  DriveToken tokenProvider() {
    final account = _account;
    if (account == null) throw _loginRequired;
    String? token;
    return ({String? rejectedToken}) async {
      if (!identical(_account, account)) throw _loginRequired;
      final client = account.authorizationClient;
      if (rejectedToken != null) {
        token = null;
        await client.clearAuthorizationToken(accessToken: rejectedToken);
      }
      if (token case final cached?) return cached;
      final authorization = await client.authorizationForScopes(_scopes);
      if (authorization == null || !identical(_account, account)) {
        throw _loginRequired;
      }
      return token = authorization.accessToken;
    };
  }
}
