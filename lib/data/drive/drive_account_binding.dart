import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:uuid/uuid.dart';

String driveAccountKey(String identity) =>
    sha256.convert(utf8.encode(identity)).toString();

/// Contains account hints only. No OAuth tokens, authorization codes or
/// passwords. Keep it separate from the notebook and Nextcloud credentials.
abstract interface class DriveBindingVault {
  Future<String?> read();
  Future<void> write(String value);
  Future<void> clear();
}

class AndroidDriveBindingVault implements DriveBindingVault {
  const new();
  static const _store = FlutterSecureStorage(
    aOptions: AndroidOptions(
      storageNamespace: 'saber_drive_account_v1',
      resetOnError: false,
    ),
  );
  static const _key = 'active';

  @override
  Future<String?> read() => _store.read(key: _key);
  @override
  Future<void> write(String value) => _store.write(key: _key, value: value);
  @override
  Future<void> clear() => _store.delete(key: _key);
}

/// A hint authorizes nothing by itself. A fresh Google grant and a matching
/// Drive user are required before a caller can obtain a usable bearer token.
class DriveAccountBinding {
  new(this.id, this.email);
  final String id, email;
  String? permission;
  String? stored;

  String encode(String clientId) {
    if (permission == null) throw StateError('Unverified Drive identity');
    return jsonEncode({
      'client': clientId,
      'id': id,
      'email': email,
      'permission': permission,
      'session': const Uuid().v4(),
    });
  }

  static DriveAccountBinding? decode(
    String? value,
    String clientId,
    String expected,
  ) {
    if (value == null || value.length > 4096) return null;
    try {
      if (jsonDecode(value)
          case {
            'client': final String client,
            'id': final String id,
            'email': final String email,
            'permission': final String permission,
            'session': final String session,
          }
          when client == clientId &&
              id.isNotEmpty &&
              email.contains('@') &&
              permission.isNotEmpty &&
              session.length == 36 &&
              driveAccountKey('$client:$id') == expected) {
        return DriveAccountBinding(id, email)
          ..permission = permission
          ..stored = value;
      }
    } on FormatException {
      // A partial binding cannot be used to select an account.
    }
    return null;
  }
}
