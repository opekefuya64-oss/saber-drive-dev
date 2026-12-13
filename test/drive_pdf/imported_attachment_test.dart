import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saber/components/canvas/image/editor_image.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/pages/editor/editor.dart';

import '../utils/drive_course.dart';
import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupMockPathProvider();
  setupMockFlutterSecureStorage();
  FlavorConfig.setup();

  for (final change in ['missing', 'reused path']) {
    test(
      'the first save freezes the imported PDF even if the picker file is $change',
      () async {
        final root = await Directory.systemTemp.createTemp('saber-picker-');
        addTearDown(() => root.delete(recursive: true));
        await FileManager.init(
          documentsDirectory: root.path,
          shouldWatchRootDirectory: false,
        );
        final picked = File('${root.path}/picker.pdf');
        writeCoursePdf(picked, 4);
        final info = makeCourse(picked, [0, 1, null, 2, 3]);
        addTearDown(info.dispose);
        final editor = EditorState()
          ..coreInfo = info
          ..filenameTextEditingController.text = 'course';
        addTearDown(editor.filenameTextEditingController.dispose);
        editor.history.recordUntrackedChange();
        await editor.saveToFile();
        final original = info.committedSnapshot!;
        final blob = FileManager.noteGroups.member(original, 1);
        expect(original.members, hasLength(2));
        if (change == 'missing') {
          await picked.delete();
        } else {
          writeCoursePdf(picked, 8);
        }
        info.lineHeight += 4;
        editor.history.recordUntrackedChange();
        final (_, assets) = info.saveToBinary(currentPageIndex: 1);
        expect(assets.length, 1);
        expect(assets.source(0).file?.path, blob.path);
        final copy = (info.pages.first.backgroundImage! as PdfEditorImage)
            .copy();
        addTearDown(copy.dispose);
        expect(copy.toJson(assets)['a'], 0);
        expect(assets.length, 1);
        await editor.saveToFile();
        final latest = info.committedSnapshot!;
        expect(latest.version, 2);
        expect(latest.members[1], original.members[1]);
        expect(latest.members.first, isNot(original.members.first));
        expect(editor.history.isCurrentStateSaved, isTrue);
        await FileManager.noteGroups.verify(latest);
      },
    );
  }
}
