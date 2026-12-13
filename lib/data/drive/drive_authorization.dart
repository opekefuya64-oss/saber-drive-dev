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
  String? _configuredId, _startingId;
  GoogleSignInAccount? _account;
  Future<void>? _starting;
  Future<bool>? _silent;
  var _generation = 0;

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
    if (_startingId == clientId) return _starting!;
    if (_configuredId != null || _startingId != null) {
      throw const DriveFailure(
        DriveFailureCode.authorization,
        'Client ID saved for next launch. Restart the app.',
      );
    }
    _startingId = clientId;
    return _starting = Future<void>.microtask(() async {
      try {
        await _signIn.initialize(serverClientId: clientId);
        _configuredId = clientId;
      } finally {
        _startingId = null;
        _starting = null;
      }
    });
  }

  Future<bool> restore() {
    if (_account != null) return Future.value(true);
    final generation = _generation;
    return _silent ??= Future<bool>.microtask(() async {
      try {
        if (generation != _generation) return false;
        final account = await _signIn.attemptLightweightAuthentication();
        if (generation != _generation) return false;
        _account = account;
        return account != null;
      } finally {
        if (generation == _generation) _silent = null;
      }
    });
  }

  Future<void> signIn() async {
    if (_account != null) return;
    final generation = ++_generation;
    _silent = null;
    final account = await _signIn.authenticate();
    if (generation != _generation) throw _loginRequired;
    _account = account;
  }

  Future<bool> hasDriveAccess() async {
    final account = _account;
    if (account == null) return false;
    final grant = await account.authorizationClient.authorizationForScopes(
      _scopes,
    );
    return grant != null && identical(_account, account);
  }

  Future<void> grantDriveAccess() async {
    final account = _account;
    if (account == null) throw _loginRequired;
    await account.authorizationClient.authorizeScopes(_scopes);
    if (!identical(_account, account)) throw _loginRequired;
  }

  Future<void> signOut() async {
    // Invalidate existing account-bound token providers before any await.
    _generation++;
    _silent = null;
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
    final generation = _generation;
    bool current() => generation == _generation && identical(_account, account);
    String? token;
    return ({String? rejectedToken}) async {
      if (!current()) throw _loginRequired;
      final client = account.authorizationClient;
      if (rejectedToken != null) {
        token = null;
        await client.clearAuthorizationToken(accessToken: rejectedToken);
        if (!current()) throw _loginRequired;
      }
      if (token case final cached?) return cached;
      final authorization = await client.authorizationForScopes(_scopes);
      if (authorization == null || !current()) {
        throw _loginRequired;
      }
      return token = authorization.accessToken;
    };
  }
}
