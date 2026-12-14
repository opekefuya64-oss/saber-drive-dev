import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:bson/bson.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/components/canvas/image/editor_image.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:saber/data/tools/stroke_properties.dart';
import 'package:saber/data/windows/windows_export.dart';
import 'package:saber/data/windows/windows_import.dart';
import 'package:saber/data/windows/windows_pdf_note.dart';

import '../utils/drive_course.dart';
import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root, output;
  late File source;
  late FileStat opened;
  late NoteFileGroupStore store;
  const path = '/课程 · 批注';
  setUpAll(() async {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
    await pdfrxFlutterInitialize();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('sbr-pdf-');
    output = await Directory(p.join(root.path, '输出')).create();
    source = File(p.join(root.path, '课程.PDF'));
    writeCoursePdf(source, 4);
    opened = source.statSync();
    await FileManager.init(
      documentsDirectory: p.join(root.path, 'Notes'),
      shouldWatchRootDirectory: false,
    );
    store = FileManager.noteGroups;
  });
  tearDown(() => root.delete(recursive: true));

  Future<NoteSnapshot> copy({
    int current = 3,
    int count = 4,
    void Function()? check,
    String title = path,
  }) => createWindowsPdfNote(
    input: source,
    opened: opened,
    pageNumber: current,
    pageCount: count,
    store: store,
    path: title,
    check: check ?? () {},
    installed: FileManager.acceptRestoredNote,
  );

  test('immutable PDF copy retains page, rotated crops, one attachment and searchable text after source disappears', () async {
    final before = source.readAsBytesSync();
    final first = await copy();
    expect(first.enrolledAccount, isNull);
    expect(first.version, 1);
    expect(first.members, hasLength(2));
    expect(first.members[1].length, before.length);
    expect(source.readAsBytesSync(), before);
    final bytes = store.member(first, 0).readAsBytesSync();
    expect(BsonCodec.deserialize(BsonBinary.from(bytes))['c'], 2);
    await source.rename(p.join(root.path, '更名后的原件.pdf'));
    final info = await EditorCoreInfo.loadFromFilePath(path);
    try {
      expect(info.readOnly, isFalse);
      expect(info.initialPageIndex, 2);
      expect(info.pages.length, greaterThanOrEqualTo(4));
      for (var i = 0; i < 4; i++) {
        final page = info.pages[i];
        final image = page.backgroundImage! as PdfEditorImage;
        expect(image.pdfPage, i);
        final geometry = i.isEven ? const Size(440, 300) : const Size(300, 440);
        expect(image.naturalSize, geometry);
        expect(page.size.aspectRatio, closeTo(geometry.aspectRatio, 0.00001));
      }
    } finally {
      info.dispose();
      await info.assetCache.pdfDocumentCache.released;
    }
    final doc = await SnapshotDocument.open(store, first);
    expect(doc.pages, hasLength(4));
    await doc.validateForRestore();
    final result = (await WindowsExport().write(
      store: store,
      versions: [first],
      folder: output,
      pdf: true,
    )).single;
    final pdf = await PdfDocument.openFile(
      result.path,
      useProgressiveLoading: false,
    );
    try {
      expect(pdf.pages, hasLength(4));
      for (final (i, page) in pdf.pages.indexed) {
        expect(
          (await page.loadText())!.fullText,
          contains('Topic ${i + 1} vector text'),
        );
        expect(
          page.size,
          i.isEven ? const Size(440, 300) : const Size(300, 440),
        );
      }
    } finally {
      await pdf.dispose();
    }
  });

  test('input changed before or during capture, invalid page and library change do not publish', () async {
    await expectLater(copy(current: 0), throwsFormatException);
    await expectLater(copy(count: 5), throwsA(isA<PdfInputChanged>()));
    var calls = 0;
    await expectLater(
      copy(
        check: () {
          if (++calls == 3) throw StateError('reader gone');
        },
      ),
      throwsStateError,
    );
    expect(await store.open(path), isNull);
    calls = 0;
    await expectLater(
      copy(
        check: () {
          if (++calls == 2) source.writeAsStringSync('different file');
        },
      ),
      throwsA(isA<PdfInputChanged>()),
    );
    await expectLater(copy(), throwsA(isA<PdfInputChanged>()));
    expect(await store.open(path), isNull);
    expect(File(p.join(store.root.path, '课程 · 批注.sbn2')).existsSync(), isFalse);
  });

  test(
    'repeated imports reuse one blob and never replace an earlier note',
    () async {
      final a = await copy();
      await expectLater(copy(), throwsStateError);
      final b = await copy(title: '$path (2)', current: 4);
      expect(b.noteId, isNot(a.noteId));
      expect(b.members.last, a.members.last);
      expect(b.digest, isNot(a.digest));
      expect((await store.open(path))!.digest, a.digest);
      await store.verifyInstalled(a);
      await store.verifyInstalled(b);
    },
  );

  if (Platform.isWindows && const bool.fromEnvironment('WINDOWS_PDF_METRICS')) {
    for (final (mib, count) in [(20, 100), (100, 200), (200, 300)]) {
      test('local Windows course $mib MiB $count pages', () async {
        writeCoursePdf(source, count, imagesMiB: mib);
        opened = source.statSync();
        final export = WindowsExport();
        final startWrites = _WindowsIo.written;
        final run = Stopwatch()..start();
        final note = await copy(current: count, count: count);
        final create = run.elapsedMilliseconds;
        final createWrites = _WindowsIo.written - startWrites;
        expect(note.members, hasLength(2));
        expect(note.members.last.length, opened.size);
        int size(Directory folder) => folder
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .fold(0, (all, f) => all + f.lengthSync());
        final installedSize = size(store.root);
        final info = await EditorCoreInfo.loadFromFilePath(path);
        late NoteSnapshot edited;
        late int inkTime, inkWrites;
        try {
          expect(info.initialPageIndex, count - 1);
          final ink = makeCourse(source, [0]);
          try {
            // Add a pen stroke to the first page, retaining the actual
            // captured attachment and all other imported PDF pages.
            info.pages.first.strokes.add(ink.pages.first.strokes.removeLast());
            final beforeInk = _WindowsIo.written;
            run.reset();
            edited = await commitCourse(
              store,
              info,
              expected: note,
              path: path,
            );
            inkTime = run.elapsedMilliseconds;
            inkWrites = _WindowsIo.written - beforeInk;
          } finally {
            ink.dispose();
          }
        } finally {
          info.dispose();
          await info.assetCache.pdfDocumentCache.released;
        }
        expect(edited.members.last, note.members.last);
        expect(edited.version, 2);
        final changedSize = size(store.root);
        final beforePack = _WindowsIo.written;
        run.reset();
        final sba = (await export.write(
          store: store,
          versions: [edited],
          folder: output,
          pdf: false,
        )).single;
        final packTime = run.elapsedMilliseconds;
        final beforePdf = _WindowsIo.written;
        run.reset();
        final pdf = (await export.write(
          store: store,
          versions: [edited],
          folder: output,
          pdf: true,
        )).single;
        final pdfTime = run.elapsedMilliseconds;
        final afterPdf = _WindowsIo.written;
        final open = await PdfDocument.openFile(
          pdf.path,
          useProgressiveLoading: false,
        );
        try {
          expect(open.pages, hasLength(count));
          expect(
            (await open.pages.last.loadText())!.fullText,
            contains('Topic $count vector text'),
          );
        } finally {
          await open.dispose();
        }
        run.reset();
        final recovered = await importWindowsArchive(
          archive: sba,
          path: '/Recovered',
          store: NoteFileGroupStore(Directory(p.join(root.path, 'Reader'))),
          check: () {},
          installed: (_) async {},
        );
        final restoreTime = run.elapsedMilliseconds;
        expect(recovered.digest, edited.digest);
        expect(output.listSync(), hasLength(2));
        final values = <String, int>{
          'MiB': mib,
          'pages': count,
          'input_B': opened.size,
          'import_ms': create,
          'stored_B': installedSize,
          'import_io_B': createWrites,
          'ink_ms': inkTime,
          'net_growth_B': changedSize - installedSize,
          'ink_io_B': inkWrites,
          'sba_ms': packTime,
          'sba_B': sba.lengthSync(),
          'sba_io_B': beforePdf - beforePack,
          'pdf_ms': pdfTime,
          'pdf_B': pdf.lengthSync(),
          'pdf_io_B': afterPdf - beforePdf,
          'restore_ms': restoreTime,
          'process_maxRSS_B': ProcessInfo.maxRss,
        };
        // ignore: avoid_print
        print('DESKTOP_COURSE ${jsonEncode(values)}');
      }, timeout: const Timeout(Duration(minutes: 6)));
    }
  }
}

// Process-wide logical write transfer count, including non-file I/O.
// Neither a physical disk counter nor a measurement of flash writes.
abstract final class _WindowsIo {
  static final _kernel = DynamicLibrary.open('kernel32.dll');
  static final _current = _kernel
      .lookupFunction<IntPtr Function(), int Function()>('GetCurrentProcess');
  static final _counters = _kernel
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Uint64>),
        int Function(int, Pointer<Uint64>)
      >('GetProcessIoCounters');

  static int get written => using((arena) {
    final data = arena<Uint64>(6);
    if (_counters(_current(), data) == 0)
      throw StateError('Process I/O unavailable');
    return data[4];
  });
}
