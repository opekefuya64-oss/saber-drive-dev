import 'dart:io';

import 'package:path/path.dart' as p;

/// Preserve full operation identities on Windows. FindFirstFile and
/// CreateDirectory can fail near MAX_PATH even if a file write succeeded.
/// Only local, app-generated scratch paths are eligible for verbatim syntax.
Directory driveScratch(String path) {
  if (Platform.isWindows && path.length >= 220) {
    final absolute = p.windows.normalize(p.windows.absolute(path));
    if (RegExp(r'^[a-zA-Z]:\\').hasMatch(absolute)) {
      return Directory(r'\\?\' + absolute);
    }
  }
  return Directory(path);
}
