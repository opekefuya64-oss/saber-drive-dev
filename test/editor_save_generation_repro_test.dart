import 'dart:io';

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
import 'package:saber/pages/editor/editor.dart';

import 'utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('upstream reproducer: save marks a newer unsaved stroke as saved', () async {
    final directory = await Directory.systemTemp.createTemp('saber-save-race-');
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
      editor.savingState.value = SavingState.waitingToSave;
    }

    drawStroke(20);
    final previousLevel = Logger.root.level;
    Logger.root.level = Level.FINE;
    var injected = false;
    final writeListener = FileManager.log.onRecord.listen((record) {
      // The main file write begins after saveToBinary has captured the data.
      if (injected || record.message != 'Writing to $path${Editor.extension}') {
        return;
      }
      injected = true;
      drawStroke(100);
    });
    try {
      await editor.saveToFile();
      expect(injected, isTrue);
      final bytes = await FileManager.readFile(path + Editor.extension);
      final saved = await EditorCoreInfo.loadFromFileContents(
        path: path,
        bsonBytes: bytes!,
        onlyFirstPage: true,
      );
      expect(saved.pages.first.strokes, hasLength(1));
      expect(page.strokes, hasLength(2));
      // Characterize the upstream bug. After fixing it, invert this expectation
      // and assert that the next commit actually contains both strokes.
      expect(editor.history.isCurrentStateSaved, isTrue);
    } finally {
      await writeListener.cancel();
      Logger.root.level = previousLevel;
    }
  }, timeout: const Timeout(Duration(seconds: 30)));
}
