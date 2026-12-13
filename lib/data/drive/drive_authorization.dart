import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:google_sign_in/google_sign_in.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart'
    as platform;
import 'package:saber/data/drive/drive_account_binding.dart';
import 'package:saber/data/drive/drive_api.dart';

typedef DriveAccountCheck = Future<String> Function(String token, String email);

class DriveAuthorization {
  static final instance = DriveAuthorization._(
    const AndroidDriveBindingVault(),
    _verify,
  );
  new _(this._vault, this._verifyAccount);

  @visibleForTesting
  new forTesting(DriveBindingVault vault, DriveAccountCheck check)
    : this._(vault, check);

  static const _scopes = [driveScope];
  static final _clientIdPattern = RegExp(
    r'^[0-9]+-[a-zA-Z0-9_-]+\.apps\.googleusercontent\.com$',
  );
  final _signIn = GoogleSignIn.instance;
  final DriveBindingVault _vault;
  final DriveAccountCheck _verifyAccount;
  String? _configuredId, _startingId;
  DriveAccountBinding? _binding;
  GoogleSignInAccount? _interactive;
  Future<void>? _starting, _saving;
  Future<bool>? _silent;
  String? _restoringKey;
  var _generation = 0;

  String? get accountId => _binding?.id;
  String? get accountLabel => _binding?.email;
  String? get storageIdentity =>
      _binding == null ? null : '$_configuredId:${_binding!.id}';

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

  /// Credential Manager needs an Activity, even for "lightweight" login.
  /// Headless engines load only a previously verified account hint. This
  /// returns no credentials. hasDriveAccess must still succeed.
  Future<bool> restore(String expectedAccount) {
    final identity = storageIdentity;
    if (identity != null)
      return Future.value(driveAccountKey(identity) == expectedAccount);
    final clientId = _configuredId;
    if (clientId == null) return Future.value(false);
    if (_silent != null) {
      return _restoringKey == expectedAccount ? _silent! : Future.value(false);
    }
    _restoringKey = expectedAccount;
    final generation = _generation;
    return _silent = Future<bool>.microtask(() async {
      try {
        if (generation != _generation) return false;
        final saved = await _vault.read();
        if (generation != _generation) return false;
        _binding = DriveAccountBinding.decode(saved, clientId, expectedAccount);
        return _binding != null;
      } finally {
        if (generation == _generation) _silent = null;
      }
    });
  }

  /// Called only from the foreground after explicit login or consent, a
  /// successful scope check and a matching Drive about.get response.
  Future<void> remember() async {
    final binding = _binding;
    if (_interactive == null || binding == null || binding.permission == null) {
      throw _loginRequired;
    }
    if (_saving != null) return _saving!;
    final encoded = binding.encode(_configuredId!);
    final generation = _generation;
    return _saving = Future<void>.microtask(() async {
      try {
        if (_generation != generation) throw _loginRequired;
        await _vault.write(encoded);
        if (_generation != generation) throw _loginRequired;
        binding.stored = encoded;
      } finally {
        _saving = null;
      }
    });
  }

  Future<void> signIn() async {
    if (_binding != null) return;
    final generation = ++_generation;
    _silent = null;
    final account = await _signIn.authenticate();
    if (generation != _generation ||
        account.id.isEmpty ||
        account.email.isEmpty) {
      throw _loginRequired;
    }
    _interactive = account;
    _binding = DriveAccountBinding(account.id, account.email);
  }

  Future<bool> hasDriveAccess() async {
    try {
      await tokenProvider()();
      return true;
    } on DriveFailure catch (failure) {
      if (failure.code == .authorization) return false;
      rethrow;
    }
  }

  Future<void> grantDriveAccess() async {
    final binding = _binding;
    if (binding == null) throw _loginRequired;
    final generation = _generation;
    final account = _interactive ?? await _signIn.authenticate();
    if (_generation != generation ||
        binding.id != account.id ||
        binding.email.toLowerCase() != account.email.toLowerCase()) {
      throw _loginRequired;
    }
    _interactive = account;
    await account.authorizationClient.authorizeScopes(_scopes);
    if (_generation != generation) throw _loginRequired;
  }

  Future<void> signOut() async {
    // Fence outstanding providers before doing any asynchronous work.
    _generation++;
    _silent = null;
    _binding = null;
    _interactive = null;
    try {
      try {
        await _saving;
      } on Exception {
        // Still remove a hint whose write completed after the local logout.
      }
      await _vault.clear();
    } finally {
      if (_configuredId != null) await _signIn.signOut();
    }
  }

  static const _loginRequired = DriveFailure(
    DriveFailureCode.authorization,
    'Google login or Drive authorization required',
  );

  static Future<String> _verify(String token, String email) async {
    final api = DriveApi.authenticated(({rejectedToken}) async {
      // The outer provider owns the only refresh attempt.
      if (rejectedToken != null) {
        throw const DriveFailure(
          DriveFailureCode.authorization,
          'Verify account',
          status: 401,
        );
      }
      return token;
    });
    try {
      return await api.permissionFor(email);
    } finally {
      api.close();
    }
  }

  DriveToken tokenProvider() {
    final binding = _binding;
    if (binding == null) throw _loginRequired;
    final generation = _generation;
    bool current() => generation == _generation && identical(binding, _binding);
    Future<void> check() async {
      if (!current()) throw _loginRequired;
      final expected = binding.stored;
      // Also fence a different engine's logout and same-account re-login.
      if (expected != null && await _vault.read() != expected)
        throw _loginRequired;
      if (!current()) throw _loginRequired;
    }

    String? token;
    return ({String? rejectedToken}) async {
      await check();
      final sdk = platform.GoogleSignInPlatform.instance;
      var reject = rejectedToken;
      while (true) {
        if (reject != null) {
          token = null;
          await sdk.clearAuthorizationToken(
            platform.ClearAuthorizationTokenParams(accessToken: reject),
          );
          await check();
        }
        if (token case final cached?) return cached;
        final grant = await sdk.clientAuthorizationTokensForScopes(
          platform.ClientAuthorizationTokensForScopesParameters(
            request: platform.AuthorizationRequestDetails(
              scopes: _scopes,
              userId: binding.id,
              email: binding.email,
              promptIfUnauthorized: false,
            ),
          ),
        );
        if (grant == null || grant.accessToken.isEmpty) throw _loginRequired;
        await check();
        final String permission;
        try {
          permission = await _verifyAccount(grant.accessToken, binding.email);
        } on DriveFailure catch (failure) {
          if (failure.status != 401 || reject != null) rethrow;
          reject = grant.accessToken;
          await check();
          continue;
        }
        await check();
        if (permission.isEmpty ||
            (binding.permission != null && binding.permission != permission)) {
          throw _loginRequired;
        }
        binding.permission = permission;
        return token = grant.accessToken;
      }
    };
  }
}
