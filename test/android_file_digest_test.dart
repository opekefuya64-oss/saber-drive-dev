import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber_file_digest/saber_file_digest.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('saber.drive/file-digest');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late File file;
  late Uint8List bytes;
  late Map<String, Object?> answer;
  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    root = await Directory.systemTemp.createTemp('saber-hash-');
    bytes = Uint8List.fromList([
      for (var i = 0; i < 524288; i++) i & 255,
      97,
      98,
      99,
    ]);
    file = await File('${root.path}/sample.pdf').writeAsBytes(bytes);
    answer = {
      'size': bytes.length,
      'sha256':
          '0141ca1555fde2794f5ab74ccb92488fe4d0bc219b8e839d26dad16c99a5890a',
      'md5': '7b65d8e64acde44247b0d70105386be6',
    };
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
    await root.delete(recursive: true);
  });

  test(
    'Android receives paths only and verifies staging and projection',
    () async {
      final calls = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'digest');
        final args = call.arguments as Map;
        expect(args.keys, unorderedEquals(['path', 'md5']));
        final input = File(args['path'] as String);
        expect(
          sha256.convert(await input.readAsBytes()).toString(),
          answer['sha256'],
        );
        calls.add(args['md5'] as bool);
        return answer;
      });
      final store = NoteFileGroupStore(root);
      final first = await store.commit('/course', [
        (bytes: Uint8List.fromList([1, 2, 3]), file: null),
        (file: file, bytes: null),
      ], expected: null);
      expect(first.members.last.digest, answer['sha256']);
      expect(
        calls.where((withMd5) => !withMd5).length,
        greaterThanOrEqualTo(3),
      );
      final fingerprint = await DriveFingerprint.ofFile(file.path);
      expect(fingerprint.size, bytes.length);
      expect(fingerprint.sha256Hex, answer['sha256']);
      expect(fingerprint.md5Hex, md5.convert(bytes).toString());
      expect(calls.last, isTrue);
    },
  );

  test('unsupported engine falls back to streaming verification', () async {
    final fingerprint = await DriveFingerprint.ofFile(file.path);
    expect(fingerprint.sha256Hex, answer['sha256']);
    expect(fingerprint.md5Hex, answer['md5']);
    expect(fingerprint.size, bytes.length);
  });

  test('small files bypass the channel', () async {
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (_) async {
      calls++;
      return answer;
    });
    await file.writeAsBytes(bytes.take(10).toList());
    expect(await androidFileDigest(file), isNull);
    expect(calls, 0);
  });

  test(
    'reject malformed hash, missing checksum, stale size and channel failure',
    () async {
      for (final bad in [
        {...answer, 'sha256': 'xyz'},
        {...answer, 'size': 1},
        {...answer, 'md5': null},
        null,
      ]) {
        messenger.setMockMethodCallHandler(channel, (_) async => bad);
        await expectLater(
          DriveFingerprint.ofFile(file.path),
          throwsA(isA<FileSystemException>()),
        );
      }
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => throw PlatformException(code: 'io'),
      );
      await expectLater(
        androidFileDigest(file),
        throwsA(isA<FileSystemException>()),
      );
    },
  );

  test(
    'a change during verification prevents publishing a complete head',
    () async {
      messenger.setMockMethodCallHandler(channel, (_) async {
        await file.writeAsBytes([12]);
        return answer;
      });
      final store = NoteFileGroupStore(root);
      await expectLater(
        store.commit('/course', [
          (bytes: Uint8List(1), file: null),
          (file: file, bytes: null),
        ], expected: null),
        throwsA(isA<FileSystemException>()),
      );
      expect(await store.open('/course'), isNull);
    },
  );
}
