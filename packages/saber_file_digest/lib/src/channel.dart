import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

bool get isSupported =>
    // Platform-themed tests may default to Android without a Flutter engine.
    (Platform.isAndroid ||
        (kDebugMode &&
            debugDefaultTargetPlatformOverride == TargetPlatform.android)) &&
    RootIsolateToken.instance != null;

const _channel = MethodChannel('saber.drive/file-digest');

Future<Map<String, Object?>?> read(String path, bool md5) async {
  try {
    final result = await _channel.invokeMapMethod<String, Object?>('digest', {
      'path': path,
      'md5': md5,
    });
    if (result == null) throw const FileSystemException('Missing file digest');
    return result;
  } on MissingPluginException {
    return null;
  } on PlatformException {
    throw const FileSystemException('Failed to verify file contents');
  }
}
