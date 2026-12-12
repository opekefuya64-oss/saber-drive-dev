import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';

/// Linux-only process test of the file/SQLite boundary. All files are
/// synthetic. A separate parent SIGKILLs only the child it has just spawned.
/// Run with dart run scripts/phase4_process_probe.dart from the checkout.
const _library = (account: 'simulated', library: 'restore');
const _note = 'b4a57252-7487-4767-9654-4da51d9ff48d';
const _path = '/folder/test';
const _content = ['test note body', 'test asset 1', 'test asset 2'];
final _parts = [
  for (final text in _content)
    (
      digest: sha256.convert(utf8.encode(text)).toString(),
      length: utf8.encode(text).length,
    ),
];
String get _group => NoteSnapshot.groupDigest(_parts);

NoteMetadataIndex _index(Directory root) =>
    NoteMetadataIndex(File('${root.path}/probe.sqlite'));

Future<void> _child(Directory root, String phase) async {
  if (!File('${root.path}/process-test').existsSync())
    throw StateError('Missing fixture');
  Future<void> checkpoint(String name) async {
    if (phase != name) return;
    stdout.writeln('checkpoint:$name');
    await stdout.flush();
    await stdin.drain<void>();
    throw StateError('Test controller disconnected');
  }

  final files = NoteFileGroupStore(
    root,
    afterStage: (stage) => checkpoint(stage.name),
  );
  final db = _index(root);
  final ticket = db.beginRestore(_library, _note, 100);
  await checkpoint('reserved');
  final snapshot = await files.installRestore(
    path: _path,
    storeId: ticket.storeId,
    version: 7,
    expectedDigest: _group,
    parts: [
      for (int i = 0; i < _content.length; i++) File('${root.path}/scratch-$i'),
    ],
    beforeCommit: () => db.renewRestore(ticket, 101, installing: true),
  );
  await checkpoint('installed');
  await files.verifyInstalled(snapshot);
  db.finishRestore(ticket, snapshot, 102);
  await checkpoint('receipt');
  throw StateError('Not interrupted at $phase');
}

Future<void> _verify(String phase) async {
  final root = await Directory.systemTemp.createTemp('phase4-process-');
  try {
    File('${root.path}/process-test').createSync();
    for (final (i, text) in _content.indexed) {
      File('${root.path}/scratch-$i').writeAsStringSync(text, flush: true);
    }
    final db = _index(root);
    db.reconcileCatalog(_library, [
      (
        id: _note,
        path: _path,
        source: <String, dynamic>{
          'id': 'drive-object',
          'path': _path,
          'group': _group,
          'noteVersion': 7,
          'version': '9',
        },
        pdf: null,
      ),
    ], 50);
    db.close();
    final child = await Process.start(Platform.resolvedExecutable, [
      'run',
      Platform.script.toFilePath(),
      'child',
      root.path,
      phase,
    ]);
    final errors = child.stderr.transform(utf8.decoder).join();
    var interrupted = false;
    try {
      await for (final line
          in child.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 90))) {
        if (line == 'checkpoint:$phase') {
          interrupted = child.kill(ProcessSignal.sigkill);
        }
      }
      final code = await child.exitCode;
      if (!interrupted || code != -9)
        throw StateError('Child $code at $phase: ${await errors}');
    } finally {
      if (!interrupted) child.kill();
      await child.exitCode;
    }
    final files = NoteFileGroupStore(root);
    final reopened = _index(root);
    try {
      final state = reopened.readNote(_library, _note)!;
      final installed = await files.open(_path);
      final previous = state['local_version'];
      if (previous != (phase == 'receipt' ? 7 : 0))
        throw StateError('Premature receipt at $phase');
      if (phase == 'reserved') {
        if (installed != null || reopened.restores(_library).length != 1)
          throw StateError('Uncommitted data exposed');
        reopened.beginRestore(_library, _note, 200000);
      } else {
        if (installed == null ||
            installed.digest != _group ||
            installed.version != 7)
          throw StateError('Group not recovered at $phase');
        await files.verifyInstalled(installed);
        if (phase != 'receipt') {
          final row = reopened.restores(_library).single;
          reopened.finishRestore(
            (
              library: _library,
              id: _note,
              ticket: row['ticket'] as String,
              storeId: row['store_id'] as String,
            ),
            installed,
            200,
          );
        }
        if (reopened.restores(_library).isNotEmpty ||
            reopened.readNote(_library, _note)!['local_version'] != 7 ||
            reopened.readNote(_library, _note)!['cloud_only'] != 0)
          throw StateError('Recovery failed at $phase');
      }
      if (reopened.queue(_library).isNotEmpty)
        throw StateError('Restore queued an upload');
      stdout.writeln('PASS SIGKILL $phase  receipt before recovery=$previous');
    } finally {
      reopened.close();
    }
  } finally {
    await root.delete(recursive: true);
  }
}

Future<void> main(List<String> args) async {
  if (!Platform.isLinux)
    throw UnsupportedError('Run inside the Linux test environment');
  if (args.length == 3 && args.first == 'child') {
    await _child(Directory(args[1]), args[2]);
    return;
  }
  for (final name in [
    'reserved',
    ...NoteCommitStage.values.map((e) => e.name),
    'installed',
    'receipt',
  ]) {
    await _verify(name);
  }
}
