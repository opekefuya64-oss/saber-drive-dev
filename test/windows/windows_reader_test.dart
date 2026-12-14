import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/pages/windows/windows_pdf_reader.dart';

import '../utils/drive_course.dart';
import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late File handout;
  late PdfDocument document;
  setUpAll(() async {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    await pdfrxFlutterInitialize();
    temp = await Directory.systemTemp.createTemp('saber-reader-');
    handout = File(p.join(temp.path, '课件.pdf'));
    writeCoursePdf(handout, 4);
    document = await PdfDocument.openFile(
      handout.path,
      useProgressiveLoading: true,
    );
  });
  tearDownAll(() async {
    await document.dispose();
    await temp.delete(recursive: true);
  });

  testWidgets('Ctrl+F opens Find even with a PDF surface, Escape closes it', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: WindowsPdfReader(document: document, title: '课件.pdf'),
      ),
    );
    await tester.pump();
    expect(find.text('课件.pdf'), findsOneWidget);
    expect(find.text('新建批注副本'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.byType(TextField), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(TextField), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.f3);
    await tester.pump();
    expect(find.byType(TextField), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f3);
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets(
    'a user-picked handout alone offers copy, with no implicit import',
    (tester) async {
      var called = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: WindowsPdfReader(
            document: document,
            title: '课件.pdf',
            annotate: (page, count) async {
              called++;
              throw const FileSystemException('test only');
            },
          ),
        ),
      );
      await tester.pump();
      expect(find.text('新建批注副本'), findsOneWidget);
      expect(called, 0);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
}
