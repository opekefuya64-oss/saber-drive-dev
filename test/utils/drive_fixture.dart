import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/drive/paired_note_publisher.dart';
import 'package:saber/data/note_storage/local_note_index.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';

import 'drive_course.dart';
import 'simulated_drive.dart';

class DriveFixture {
  new(this.root, {SimDrive? server, String account = 'synthetic-account'})
    : store = NoteFileGroupStore(root),
      server = server ?? SimDrive(),
      library = (account: account, library: DriveSpace.sample.key) {
    noteIndexFile(store).parent.createSync(recursive: true);
    index = open();
    client = this.server.client();
  }
  final Directory root;
  final NoteFileGroupStore store;
  final NoteLibrary library;
  final SimDrive server;
  late final DriveApi client;
  late NoteMetadataIndex index;

  var now = 10000;
  var active = true;
  var path = '/线性代数/第一讲';
  late String noteId;
  NoteMetadataIndex open() => NoteMetadataIndex(noteIndexFile(store));
  NoteSyncCoordinator coordinator({bool foreground = true}) =>
      NoteSyncCoordinator(
        foreground: foreground,
        openIndex: open,
        library: library,
        canPublish: () => active,
        output: null,
        clock: () => now,
        publish: PairedNotePublisher(
          api: client,
          library: library,
          space: DriveSpace.sample,
          store: store,
          openIndex: open,
          accountActive: () => active,
          foreground: foreground,
        ).publish,
      );
  DriveTree get tree => DriveTree(
    api: client,
    index: index,
    library: library,
    space: DriveSpace.sample,
    check: () {
      if (!active) throw const LostNoteSyncLease();
    },
  );
  void reopen() {
    index.close();
    index = open();
  }

  void dispose() {
    index.close();
    client.close();
  }

  Future<NoteSnapshot> save({int imageMiB = 0, bool urgent = true}) async {
    final input = File('${root.path}/test-course.pdf');
    if (!input.existsSync()) writeCoursePdf(input, 4, imagesMiB: imageMiB);
    final prior = await store.open(path);
    final info = makeCourse(input, [0, 1, 2, 3]);
    try {
      info.pages.first.strokes.last.addPoint(
        Offset(700 + (prior?.version ?? 0) * 40, 150),
      );
      final next = await commitCourse(store, info, expected: prior, path: path);
      record(next, urgent: urgent);
      return next;
    } finally {
      info.dispose();
    }
  }

  void record(NoteSnapshot snapshot, {bool urgent = true}) {
    noteId = index.record(
      library,
      snapshot,
      now: now,
      enqueueSource: true,
      enqueueReadingCopy: true,
      delay: sourceDelay(snapshot),
    );
    if (urgent) index.requestNow(library, noteId, now);
  }

  Future<bool> run() async {
    final job = coordinator();
    try {
      return await job.runOne();
    } finally {
      job.dispose();
    }
  }

  Future<void> drain() async {
    for (int i = 0; i < 10; i++) {
      if (!await run()) return;
    }
    throw StateError('Unexpected retry loop');
  }

  Object? value(String field) => index.readNote(library, noteId)?[field];
  List<Map<String, dynamic>> get jobs => index.queue(library);
}
