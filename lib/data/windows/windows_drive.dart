import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:saber/data/drive/drive_account_binding.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_library.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/windows/windows_oauth.dart';

const _authorization = DriveFailure(
  DriveFailureCode.authorization,
  'Desktop account not available',
);

/// drive.file itself grants write access. Enforce a second, local restriction
/// at the actual HTTP boundary, including generated IDs and redirects.
class ReadOnlyDriveClient extends http.BaseClient {
  new(this._transport, {required this.active});
  final http.Client _transport;
  final bool Function() active;
  static final _path = RegExp(r'^/drive/v3/(about|files(?:/[A-Za-z0-9_-]+)?)$');

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final uri = request.url;
    if (!active() ||
        request.method != 'GET' ||
        uri.scheme != 'https' ||
        uri.host != 'www.googleapis.com' ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        !_path.hasMatch(uri.path) ||
        uri.path.endsWith('/generateIds') ||
        request.headers.keys.any(
          (k) => const [
            'x-http-method-override',
            'x-method-override',
            'host',
          ].contains(k.toLowerCase()),
        )) {
      throw _authorization;
    }
    request.followRedirects = false;
    final result = await _transport.send(request);
    if (!active()) {
      _transport.close();
      throw _authorization;
    }
    return result;
  }

  @override
  void close() => _transport.close();
}

/// DPAPI-backed storage in the Windows runner's dedicated app namespace.
/// No access token, login code or Google password is stored.
class WindowsAccountVault implements DriveBindingVault {
  const new();
  static const _key = 'windows-drive-reader-v1';
  static const _storage = FlutterSecureStorage(
    wOptions: WindowsOptions.defaultOptions,
  );

  @override
  Future<String?> read() => _storage.read(key: _key);
  @override
  Future<void> write(String value) => _storage.write(key: _key, value: value);
  @override
  Future<void> clear() => _storage.delete(key: _key);
}

class _ReaderAccount {
  new(this.client, this.permission, this.refresh);
  final DesktopClient client;
  final String permission;
  String? refresh;

  String get identity => 'desktop:${client.id}:$permission';

  String encode(String credential) => jsonEncode({
    'version': 1,
    'client': client.id,
    'secret': client.secret,
    'permission': permission,
    'refresh': credential,
  });

  factory parse(String encoded) {
    if (encoded.length > 65536) throw WindowsLoginIssue.vault;
    final map = jsonDecode(encoded);
    if (map
        case {
          'version': 1,
          'client': final String id,
          'secret': final String secret,
          'permission': final String permission,
          'refresh': final String refresh,
        }
        when permission.isNotEmpty &&
            permission.length <= 256 &&
            refresh.isNotEmpty &&
            refresh.length < 16384) {
      return _ReaderAccount(
        DesktopClient.checked(id, secret),
        permission,
        refresh,
      );
    }
    throw WindowsLoginIssue.vault;
  }
}

/// Reader for the synthetic Android test namespace only. No personal
/// workspace, scheduler or upload service is constructed here.
class WindowsDrive {
  new({
    required this.support,
    required this.oauth,
    this.vault = const WindowsAccountVault(),
  });

  final Directory support;
  final WindowsOAuth oauth;
  final DriveBindingVault vault;
  _ReaderAccount? _active;
  WindowsGrant? _grant;
  Future<String>? _renewal;
  Future<void> _writes = Future.value();
  var _generation = 0;

  bool get connected => _active != null;
  bool get remembered => _active?.refresh != null;
  String? get accountLabel => _active == null
      ? null
      : driveAccountKey(_active!.identity).substring(0, 8);
  bool get verified => _grant?.expiresAt.isAfter(DateTime.now()) ?? false;

  Future<void> _serialize(Future<void> Function() task) {
    final result = _writes.then((_) => task());
    _writes = result.catchError((Object _) {});
    return result;
  }

  /// Offline cold start. A local OAuth record alone cannot select an account
  /// if logout removed the independent account marker.
  Future<void> restore() async {
    if (connected) return;
    final generation = ++_generation;
    try {
      await _writes;
      final raw = await vault.read();
      if (raw == null || generation != _generation) return;
      final account = _ReaderAccount.parse(raw);
      if (!QueuedDriveSample(support, account.identity).isActive) {
        throw WindowsLoginIssue.vault;
      }
      _active = account;
    } catch (_) {
      throw WindowsLoginIssue.vault;
    }
  }

  void cancel() {
    if (_active == null) _generation++;
    oauth.cancel();
  }

  Future<void> connect(DesktopClient client, {required bool remember}) async {
    if (connected) throw WindowsLoginIssue.account;
    final generation = ++_generation;
    void check() {
      if (generation != _generation) throw WindowsLoginIssue.cancelled;
    }

    final grant = await oauth.authorize(client, remember: remember);
    check();
    final permission = await _verify(grant, () => generation == _generation);
    check();
    final account = _ReaderAccount(
      client,
      permission,
      remember ? grant.refresh : null,
    );
    await _serialize(() async {
      check();
      try {
        await support.create(recursive: true);
        check();
        if (remember) {
          await vault.write(account.encode(grant.refresh!));
        } else {
          await vault.clear();
        }
        check();
        await QueuedDriveSample(support, account.identity).activate();
        check();
        _active = account;
        _grant = grant;
      } catch (_) {
        await QueuedDriveSample(support, account.identity).deactivate();
        await vault.clear();
        check();
        throw WindowsLoginIssue.vault;
      }
    });
  }

  Future<void> disconnect() {
    final account = _active;
    ++_generation;
    oauth.cancel();
    _active = null;
    _grant = null;
    _renewal = null;
    return _serialize(() async {
      try {
        if (account != null) {
          await QueuedDriveSample(support, account.identity).deactivate();
        }
      } finally {
        await vault.clear();
      }
    });
  }

  Future<String> _verify(WindowsGrant grant, bool Function() active) async {
    final api = DriveApi(
      ReadOnlyDriveClient(oauth.httpClient(), active: active),
      ({rejectedToken}) async {
        if (rejectedToken != null || !active()) throw _authorization;
        return grant.access;
      },
    );
    try {
      final user = await api.account();
      if (!active()) throw _authorization;
      return user.permission;
    } finally {
      api.close();
    }
  }

  DriveLibrary library() {
    final account = _active;
    if (account == null) throw _authorization;
    final workspace = DriveWorkspace.sample(
      support,
      account.identity,
      reader: true,
    );
    bool current() => identical(_active, account) && workspace.active;
    return DriveLibrary(
      workspace: workspace,
      isCurrent: () => identical(_active, account),
      createClient: () {
        if (!current()) throw _authorization;
        return DriveApi(
          ReadOnlyDriveClient(oauth.httpClient(), active: current),
          ({rejectedToken}) => _token(account, current, rejectedToken),
        );
      },
    );
  }

  Future<String> _token(
    _ReaderAccount account,
    bool Function() current,
    String? rejected,
  ) async {
    if (!current()) throw _authorization;
    final old = _grant;
    if (old != null &&
        old.access != rejected &&
        old.expiresAt.isAfter(
          DateTime.now().add(const Duration(seconds: 45)),
        )) {
      return old.access;
    }
    _grant = null;
    final active = _renewal;
    if (active != null) return active;
    final future = _refresh(account, current);
    _renewal = future;
    try {
      return await future;
    } finally {
      if (identical(_renewal, future)) _renewal = null;
    }
  }

  Future<String> _refresh(
    _ReaderAccount account,
    bool Function() current,
  ) async {
    final previous = account.refresh;
    if (previous == null) throw _authorization;
    try {
      final grant = await oauth.renew(account.client, previous);
      if (!current()) throw _authorization;
      final permission = await _verify(grant, current);
      if (!current() || permission != account.permission) throw _authorization;
      if (grant.refresh != null && grant.refresh != previous) {
        await _serialize(() async {
          if (!current()) throw _authorization;
          await vault.write(account.encode(grant.refresh!));
          if (!current()) throw _authorization;
          account.refresh = grant.refresh;
        });
      }
      if (!current()) throw _authorization;
      _grant = grant;
      return grant.access;
    } on WindowsLoginIssue catch (issue) {
      if (issue == WindowsLoginIssue.network) {
        throw const DriveFailure(
          DriveFailureCode.network,
          'Desktop token refresh',
        );
      }
      throw _authorization;
    }
  }
}
