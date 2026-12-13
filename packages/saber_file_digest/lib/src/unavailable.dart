// Plain Dart command line tools have no engine or platform messenger.
bool get isSupported => false;
Future<Map<String, Object?>?> read(String path, bool md5) async => null;
