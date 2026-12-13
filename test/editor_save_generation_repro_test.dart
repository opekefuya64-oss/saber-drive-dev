import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perfect_freehand/perfect_freehand.dart';
import 'package:saber/components/canvas/_stroke.dart';
import 'package:saber/components/canvas/save_indicator.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/editor_history.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/i18n/strings.g.dart';
import 'package:saber/pages/editor/editor.dart';

import 'utils/test_editor.dart';
import 'utils/test_mock_channel_handlers.dart';

enum _EditDuringSave { draw, undo, undoRedo, untracked }

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final edit in _EditDuringSave.values) {
    test('${edit.name} during a write is included by the next save', () async {
      final directory = await Directory.systemTemp.createTemp(
        'saber-save-race-',
      );
      addTearDown(() => directory.delete(recursive: true));
      setupMockPathProvider();
      setupMockFlutterSecureStorage();
      FlavorConfig.setup();
      await FileManager.init(
        documentsDirectory: directory.path,
        shouldWatchRootDirectory: false,
      );

      const path = '/phase1-generation-race';
      final page = EditorPage();
      // The real save path runs without the widget or an unrelated thumbnail.
      final editor = EditorState()
        ..coreInfo = (EditorCoreInfo(filePath: path)..pages.add(page))
        ..filenameTextEditingController.text = 'phase1-generation-race';
      addTearDown(editor.filenameTextEditingController.dispose);

      void drawStroke(double x) {
        final stroke =
            Stroke(
                color: Colors.black,
                pressureEnabled: false,
                options: StrokeOptions(size: 4),
                pageIndex: 0,
                page: page,
                toolId: .ballpointPen,
              )
              ..points.addAll([
                PointVector.fromOffset(offset: Offset(x, 20)),
                PointVector.fromOffset(offset: Offset(x + 30, 50)),
              ]);
        page.strokes.add(stroke);
        editor.history.recordChange(HistoricAdd(strokes: [stroke], images: []));
        editor.autosaveAfterDelay();
      }

      drawStroke(20);
      final previousLevel = Logger.root.level;
      Logger.root.level = Level.FINE;
      var writes = 0;
      List<int>? firstCommit;
      Future<void>? concurrentSave;
      final writeListener = FileManager.log.onRecord.listen((record) {
        // The main file write begins after saveToBinary has captured the data.
        if (record.message != 'Writing to $path${Editor.extension}') return;
        writes++;
        if (writes == 1) {
          switch (edit) {
            case .draw:
              drawStroke(100);
            case .undo:
              editor.undo();
            case .undoRedo:
              editor.undo();
              editor.redo();
            case .untracked:
              editor.coreInfo.lineHeight += 4;
              editor.history.recordUntrackedChange();
              editor.autosaveAfterDelay();
          }
          concurrentSave = editor.saveToFile();
        } else if (writes == 2) {
          firstCommit = FileManager.getFile(path + Editor.extension)
              .readAsBytesSync();
        }
      });
      try {
        final initialSave = editor.saveToFile();
        await initialSave;
        expect(concurrentSave, same(initialSave));
        expect(writes, 2);
        final first = await EditorCoreInfo.loadFromFileContents(
          path: path,
          bsonBytes: Uint8List.fromList(firstCommit!),
          onlyFirstPage: true,
        );
        final latest = await EditorCoreInfo.loadFromFileContents(
          path: path,
          bsonBytes: await FileManager.readFile(path + Editor.extension),
          onlyFirstPage: true,
        );
        expect(first.pages.first.strokes, hasLength(1));
        final count = switch (edit) {
          .draw => 2,
          .undo => 0,
          _ => 1,
        };
        expect(latest.pages.first.strokes, hasLength(count));
        expect(page.strokes, hasLength(count));
        expect(
          latest.lineHeight,
          first.lineHeight + (edit == .untracked ? 4 : 0),
        );
        expect(editor.history.isCurrentStateSaved, isTrue);
      } finally {
        await writeListener.cancel();
        Logger.root.level = previousLevel;
      }
    }, timeout: const Timeout(Duration(seconds: 30)));
  }

  for (final changeDuringCommit in [false, true]) {
    testWidgets(
      'switching libraries ${changeDuringCommit ? 'during' : 'before'} save never writes into the new root',
      (tester) async {
        final first = Directory.systemTemp.createTempSync(
          'saber-editor-first-',
        );
        final other = Directory.systemTemp.createTempSync(
          'saber-editor-other-',
        );
        addTearDown(() => first.delete(recursive: true));
        addTearDown(() => other.delete(recursive: true));
        setupMockPathProvider();
        setupMockFlutterSecureStorage();
        setupMockPrinting();
        setupMockWindowManager();
        FlavorConfig.setup();
        await FileManager.init(
          documentsDirectory: first.path,
          shouldWatchRootDirectory: false,
        );
        const path = '/guard';
        await tester.pumpWidget(
          TranslationProvider(
            child: MaterialApp(home: Editor(path: path)),
          ),
        );
        await tester.pumpAndSettle();
        final editor = tester.state<EditorState>(find.byType(Editor));
        await tester.runAsync(() async {
          while (editor.coreInfo.filePath != path) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        });
        await tester.pumpAndSettle();
        editor.drawTestStroke();
        await tester.pump();
        final previous = FileManager.onDriveCommit;
        await tester.runAsync(() async {
          try {
            if (changeDuringCommit) {
              FileManager.onDriveCommit =
                  (snapshot, {required created, required urgent}) async {
                    FileManager.documentsDirectory = other.path;
                  };
              await editor.saveToFile();
              expect(editor.history.isCurrentStateSaved, isTrue);
            } else {
              FileManager.documentsDirectory = other.path;
              await expectLater(editor.saveToFile(), throwsStateError);
              expect(editor.history.isCurrentStateSaved, isFalse);
            }
          } finally {
            FileManager.onDriveCommit = previous;
            FileManager.documentsDirectory = first.path;
          }
          expect(await other.list().isEmpty, isTrue);
          await editor.saveToFile();
          final saved = await EditorCoreInfo.loadFromFilePath(path);
          expect(saved.pages.first.strokes, hasLength(1));
          saved.dispose();
        });
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
      timeout: const Timeout(Duration(seconds: 25)),
    );
  }

  for (final hideDuringSave in [false, true]) {
    testWidgets(
      'hide ${hideDuringSave ? "during" : "before"} save commits ink without using the raster surface',
      (tester) async {
        final directory = Directory.systemTemp.createTempSync(
          'saber-editor-pause-',
        );
        addTearDown(() => directory.delete(recursive: true));
        setupMockPathProvider();
        setupMockFlutterSecureStorage();
        setupMockPrinting();
        setupMockWindowManager();
        FlavorConfig.setup();
        await FileManager.init(
          documentsDirectory: directory.path,
          shouldWatchRootDirectory: false,
        );
        const path = '/pause';
        await tester.pumpWidget(
          TranslationProvider(
            child: MaterialApp(home: Editor(path: path)),
          ),
        );
        await tester.pumpAndSettle();
        final editor = tester.state<EditorState>(find.byType(Editor));
        await tester.runAsync(() async {
          while (editor.coreInfo.filePath != path) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        });
        await tester.pumpAndSettle();
        final binding = tester.binding;
        if (binding.lifecycleState == null) {
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        }
        expect(binding.lifecycleState, AppLifecycleState.resumed);
        void hide() {
          binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        }

        void resume() {
          binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        }

        final previous = FileManager.onDriveCommit;
        final committed = <int>[];
        FileManager.onDriveCommit =
            (snapshot, {required created, required urgent}) async {
              if (urgent) return;
              committed.add(snapshot.version);
              if (hideDuringSave && committed.length == 1) hide();
            };
        final preview = FileManager.getFile('$path${Editor.extension}.p');
        editor.drawTestStroke();
        await tester.pump();
        try {
          await tester.runAsync(() async {
            if (!hideDuringSave) hide();
            await editor.saveToFile();
            expect(binding.lifecycleState, AppLifecycleState.paused);
            expect(editor.history.isCurrentStateSaved, isTrue);
            final saved = await EditorCoreInfo.loadFromFilePath(path);
            expect(saved.pages.first.strokes, hasLength(1));
            expect(saved.committedSnapshot?.version, 1);
            saved.dispose();
            expect(committed, [1]);
            expect(
              preview.existsSync(),
              isFalse,
              reason: 'A hidden editor requested a GPU thumbnail',
            );
          });
        } finally {
          if (binding.lifecycleState == AppLifecycleState.paused) resume();
          FileManager.onDriveCommit = previous;
        }
        // The resumed frame and screenshot timer use the fake clock, while
        // the picture readback and file write progress on the real one.
        final timer = Stopwatch()..start();
        do {
          await tester.pump(const Duration(milliseconds: 16));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
        } while ((!preview.existsSync() ||
                preview.lengthSync() < 8 ||
                editor.savingState.value != SavingState.saved) &&
            timer.elapsed < const Duration(seconds: 3));
        await tester.runAsync(() async {
          expect(preview.existsSync(), isTrue, reason: 'No resumed preview');
          expect((await preview.readAsBytes()).take(4), [137, 80, 78, 71]);
          final reopened = await EditorCoreInfo.loadFromFilePath(path);
          expect(reopened.committedSnapshot?.version, 1);
          reopened.dispose();
        });
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
      timeout: const Timeout(Duration(seconds: 25)),
    );
  }

  for (final editAtExit in [false, true]) {
    testWidgets(
      editAtExit
          ? 'back includes a new stroke during the final queue write'
          : 'back waits for pending ink before leaving the editor',
      (tester) async {
        final directory = Directory.systemTemp.createTempSync(
          'saber-save-exit-',
        );
        addTearDown(() => directory.delete(recursive: true));
        setupMockPathProvider();
        setupMockFlutterSecureStorage();
        setupMockPrinting();
        setupMockWindowManager();
        FlavorConfig.setup();
        await FileManager.init(
          documentsDirectory: directory.path,
          shouldWatchRootDirectory: false,
        );
        const path = '/exit-save';
        final navigation = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          TranslationProvider(
            child: MaterialApp(
              navigatorKey: navigation,
              home: const Scaffold(body: Text('Library')),
            ),
          ),
        );
        final navigator = navigation.currentState!;
        final route = MaterialPageRoute<void>(
          builder: (_) => Editor(path: path),
        );
        unawaited(navigator.push<void>(route));
        await tester.pumpAndSettle();
        final editor = tester.state<EditorState>(find.byType(Editor));
        await tester.runAsync(() async {
          while (editor.coreInfo.filePath != path) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        });
        await tester.pumpAndSettle();
        final requested = <int>[];
        final previous = FileManager.onDriveCommit;
        addTearDown(() => FileManager.onDriveCommit = previous);
        FileManager.onDriveCommit =
            (snapshot, {required created, required urgent}) async {
              if (!urgent) return;
              requested.add(snapshot.version);
              if (editAtExit && requested.length == 1) editor.drawTestStroke();
            };
        editor.drawTestStroke();
        await tester.pump();
        await tester.runAsync(() async {
          expect(await navigator.maybePop(), isTrue);
          // Real file and SQLite work completes outside the fake frame clock.
          // Check the actual route, not a .then scheduled in the widget zone.
          final watch = Stopwatch()..start();
          while (route.isCurrent &&
              watch.elapsed < const Duration(seconds: 8)) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          expect(
            route.isCurrent,
            isFalse,
            reason: 'Exit did not commit $requested',
          );
          expect(requested, editAtExit ? [1, 2] : [1]);
          final saved = await EditorCoreInfo.loadFromFilePath(path);
          expect(saved.pages.first.strokes, hasLength(editAtExit ? 2 : 1));
          expect(saved.committedSnapshot?.version, editAtExit ? 2 : 1);
          saved.dispose();
          final preview = FileManager.getFile('$path${Editor.extension}.p');
          expect(
            preview.existsSync(),
            isTrue,
            reason: 'Missing library preview',
          );
          expect((await preview.readAsBytes()).take(8), [
            137,
            80,
            78,
            71,
            13,
            10,
            26,
            10,
          ]);
        });
        await tester.pumpAndSettle();
        expect(find.byType(Editor), findsNothing);
        expect(find.text('Library'), findsOneWidget);
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );
  }
}
