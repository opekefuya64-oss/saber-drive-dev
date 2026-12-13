import 'dart:io';

import 'package:saber_file_digest/src/unavailable.dart'
    if (dart.library.ui) 'package:saber_file_digest/src/channel.dart'
    as native;

typedef NativeDigest = ({int size, String sha256, String? md5});

final _sha = RegExp(r'^[0-9a-f]{64}$');
final _md5 = RegExp(r'^[0-9a-f]{32}$');

/// Unsupported engines and small inputs use the caller's streaming Dart
/// implementation. A failed verification never becomes a successful result.
Future<NativeDigest?> androidFileDigest(
  File file, {
  bool withMd5 = false,
}) async {
  if (!native.isSupported) return null;
  final before = file.statSync();
  if (before.type != FileSystemEntityType.file || before.size < 256 * 1024) {
    return null;
  }
  final response = await native.read(file.absolute.path, withMd5);
  if (response == null) return null;

  final size = response['size'];
  final hash = response['sha256'];
  final md5 = withMd5 ? response['md5'] : null;
  final after = file.statSync();
  if (size is! int ||
      size != before.size ||
      after.size != size ||
      before.modified != after.modified ||
      before.changed != after.changed ||
      hash is! String ||
      !_sha.hasMatch(hash) ||
      (withMd5 && (md5 is! String || !_md5.hasMatch(md5)))) {
    throw const FileSystemException('Invalid or stale native file digest');
  }
  return (size: size, sha256: hash, md5: md5 as String?);
}
