import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/editor/windows_close_guard.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/pages/editor/editor.dart';

import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Windows private root never falls back to Documents or a network share',
    () {
      expect(
        FileManager.windowsNotesDirectory(r'C:\Users\张 甲\AppData\Local\'),
        r'C:\Users\张 甲\AppData\Local\SaberDriveDev\Notes',
      );
      for (final value in [null, '', r'C:abc', r'\\server\share', 'relative']) {
        expect(
          () => FileManager.windowsNotesDirectory(value),
          throwsA(isA<FileSystemException>()),
        );
      }
    },
  );

  test(
    'mixed Windows path separators never leak the store to the note list',
    () {
      const root = r'D:\My Notes\笔记';
      expect(
        FileManager.watchedNotePath(root, r'D:\My Notes\笔记\例\a.sbn2'),
        '/例/a.sbn2',
      );
      expect(FileManager.watchedNotePath(root, r'例\a.sbn2'), '/例/a.sbn2');
      expect(FileManager.watchedNotePath('/root', '/root/a'), '/a');
      expect(FileManager.watchedNotePath(root, root), '');
    },
  );

  test('switching libraries cancels the old watcher and delivers current relative paths only', () async {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    final temp = await Directory.systemTemp.createTemp('sbr-switch-');
    final old = Directory('${temp.path}/old');
    final next = Directory('${temp.path}/next');
    final seen = <String>[];
    final fileReady = Completer<void>();
    final events = FileManager.fileWriteStream.stream.listen((event) {
      seen.add(event.filePath);
      if (event.filePath == '/最新' && !fileReady.isCompleted)
        fileReady.complete();
    });
    try {
      await FileManager.init(documentsDirectory: old.path);
      await FileManager.init(documentsDirectory: next.path);
      await FileManager.resumeDirectoryWatch();
      await File('${old.path}/old.sbn2').writeAsString('old');
      await File('${next.path}/最新.sbn2').writeAsString('new');
      await fileReady.future.timeout(const Duration(seconds: 5));
      expect(seen, isNotEmpty);
      expect(seen, everyElement('/最新'));
    } finally {
      await events.cancel();
      await FileManager.init(
        documentsDirectory: temp.path,
        shouldWatchRootDirectory: false,
      );
      await temp.delete(recursive: true);
    }
  });

  test(
    'coalesces close events and rechecks editors after async writes',
    () async {
      final guard = WindowsCloseGuard();
      final first = _Target(), second = _Target();
      var closed = 0;
      guard
        ..attach(first)
        ..attach(second);
      final gate = Completer<void>();
      second.during = () async {
        await gate.future;
        first.dirty = true;
      };
      Future<void> close() async {
        closed++;
      }

      final one = guard.request(close);
      final two = guard.request(close);
      expect(one, same(two));
      await Future<void>.delayed(Duration.zero);
      expect(closed, 0);
      gate.complete();
      expect(await one, isTrue);
      expect(closed, 1);
      expect(first.saved, 2);
      expect(second.saved, 1);
    },
  );

  test('failed save and active gesture block close and allow retry', () async {
    final guard = WindowsCloseGuard();
    var closed = false;
    Future<void> close() async {
      closed = true;
    }

    final target = _Target()
      ..during = () async => throw const FileSystemException();
    guard.attach(target);
    expect(await guard.request(close), isFalse);
    expect(closed, isFalse);
    target
      ..during = null
      ..blocked = true;
    expect(await guard.request(close), isFalse);
    expect(closed, isFalse);
    target.blocked = false;
    expect(await guard.request(close), isTrue);
    expect(closed, isTrue);
  });

  test(
    'Windows close flushes the actual editor and its pending rename',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'saber-win-close-',
      );
      addTearDown(() => directory.delete(recursive: true));
      setupMockPathProvider();
      setupMockFlutterSecureStorage();
      FlavorConfig.setup();
      await FileManager.init(
        documentsDirectory: directory.path,
        shouldWatchRootDirectory: false,
      );
      const original = '/desktop';
      final editor = EditorState()
        ..coreInfo = (EditorCoreInfo(filePath: original)
          ..pages.add(EditorPage()))
        ..filenameTextEditingController.text = 'desktop';
      addTearDown(editor.filenameTextEditingController.dispose);
      final guard = WindowsCloseGuard()..attach(editor);
      editor.history.recordUntrackedChange();
      editor.autosaveAfterDelay();
      expect(editor.needsWindowSave, isTrue);
      expect(
        await guard.request(() async {
          expect(
            FileManager.getFile(original + Editor.extension).existsSync(),
            isTrue,
          );
        }),
        isTrue,
      );
      expect(editor.needsWindowSave, isFalse);
      editor.filenameTextEditingController.text = '桌面副本';
      editor.renameFile();
      expect(
        await guard.request(() async {
          expect(
            FileManager.getFile('/桌面副本${Editor.extension}').existsSync(),
            isTrue,
          );
        }),
        isTrue,
      );
      expect(editor.needsWindowSave, isFalse);
      final restored = await EditorCoreInfo.loadFromFilePath('/桌面副本');
      expect(restored.pages, isNotEmpty);
      expect(restored.readOnly, isFalse);
      restored.dispose();
      editor.coreInfo.dispose();
    },
  );
}

class _Target implements WindowsSaveTarget {
  var dirty = true;
  var blocked = false;
  var saved = 0;
  Future<void> Function()? during;

  @override
  bool get needsWindowSave => dirty;

  @override
  Future<bool> saveForWindowClose() async {
    if (blocked) return false;
    await during?.call();
    dirty = false;
    saved++;
    return true;
  }
}
