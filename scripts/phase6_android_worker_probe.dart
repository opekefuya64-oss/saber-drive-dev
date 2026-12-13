// Standalone, synthetic Android harness. The Gradle target has its own
// applicationId. The ordinary app never imports this file or these fakes.
import 'dart:io';
import 'dart:typed_data';

import 'package:bson/bson.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:saber/data/drive/drive_account_binding.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_catalog.dart';
import 'package:saber/data/drive/drive_restore.dart';
import 'package:saber/data/drive/drive_runtime.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/tools/stroke_properties.dart';
import 'package:workmanager/workmanager.dart';

import '../test/utils/drive_fixture.dart';
import '../test/utils/drive_headless_platform.dart';
import '../test/utils/drive_ink_probe.dart';
import '../test/utils/simulated_drive.dart';

const _vault = AndroidDriveBindingVault();
const _package = 'com.adilhanney.saber.drivedev.workerprobe';
const _project = DriveProbePlatform.project;
const _prepareProbe = bool.fromEnvironment('SABER_PREPARATION_PROBE');
const _restoreProbe = bool.fromEnvironment('SABER_RESTORE_CHECK_PROBE');

void _require(bool value, String stage) {
  if (!value) {
    debugPrint('SABER_PROBE failed check=$stage');
    throw StateError('Worker probe failed at $stage');
  }
}

Future<Directory> _support() async {
  final dir = await getApplicationSupportDirectory();
  _require(
    Platform.isAndroid &&
        dir.parent.path.endsWith('/$_package') &&
        !personalDriveAccepted &&
        const String.fromEnvironment('SABER_DRIVE_WEB_CLIENT_ID').isEmpty,
    'isolation',
  );
  return Directory('${dir.path}/drive-phase-1').create(recursive: true);
}

Directory _deliveries(DriveWorkspace workspace) =>
    Directory('${workspace.store.directory.path}/deliveries');

// Set up the durable state of a stopped producer. WorkManager must actually
// wait out the lease and recover the interrupted job in its own engine.
Future<void> _seedPreparation(DriveWorkspace workspace) async {
  final db = workspace.openIndex();
  try {
    final now = DateTime.now().millisecondsSinceEpoch;
    final claim = db.claim(workspace.library, now, output: NoteOutput.source)!;
    _require(
      db.checkpoint(claim, {'draft': true, 'prepareLease': claim.lease}, now),
      'lease',
    );
    final directory = await Directory(
      '${_deliveries(workspace).path}/prepare-${claim.operationId}-${claim.lease}',
    ).create(recursive: true);
    final file = File('${directory.path}/prepared');
    await file.writeAsBytes(Uint8List(1024 * 1024), flush: true);
    _require(db.claim(workspace.library, now) == null, 'live lease');
    debugPrint(
      'SABER_PROBE seededBytes=${await file.length()} '
      'activeBlocked=true leaseSeconds=${NoteMetadataIndex.leaseTime.inSeconds}',
    );
  } finally {
    db.close();
  }
}

/// Use the service fixture in this worker to independently restore v1 and
/// v3 from two empty databases. No production file ids or credentials.
Future<void> _verifyRecovery(
  DriveWorkspace workspace,
  SimDrive remote,
  Future<bool> Function() run,
) async {
  final store = workspace.store;
  const path = DriveWorkspace.demoPath;
  final first = (await store.open(path))!;
  final noteId = remote.source.tags['saberNote']!;
  final ids = [remote.source.id, remote.pdf.id];
  final bytes = remote.source.bytes.toList();
  final requests = remote.requests;
  Future<void> restore(String digest) async {
    final temp = await Directory.systemTemp.createTemp('saber-reinstall-');
    try {
      final reader = DriveFixture(
        temp,
        server: remote,
        account: workspace.library.account,
      );
      try {
        _require(reader.index.notes(reader.library).isEmpty, 'fresh index');
        _require(
          await DriveCatalog(tree: reader.tree).refresh() == 1,
          'one entry',
        );
        final opened = await DriveRestore(
          tree: reader.tree,
          store: reader.store,
        ).open(noteId);
        await reader.store.verifyInstalled(opened);
        _require(opened.digest == digest, 'restored group');
      } finally {
        reader.dispose();
      }
    } finally {
      await temp.delete(recursive: true);
    }
  }

  // Change only the page reference to page two of the one-page fixture.
  final bson = BsonCodec.deserialize(
    BsonBinary.from(await store.member(first, 0).readAsBytes()),
  );
  bson['z'][0]['b']['pdfi'] = 1;
  final invalid = await store.commit(path, [
    (bytes: BsonCodec.serialize(bson).byteList, file: null),
    for (var i = 1; i < first.members.length; i++)
      (bytes: null, file: store.member(first, i)),
  ], expected: first);
  await store.verify(invalid);
  await workspace.replay();
  await workspace.requestNow();
  _require(await run(), 'park rejected outputs');
  final blocked = await workspace.status();
  _require(
    blocked.jobs.length == 2 &&
        blocked.jobs.every(
          (j) => j['last_error'] == 'local_format' && j['conflict'] == 1,
        ) &&
        blocked.notes.single['source_version'] == 1 &&
        blocked.notes.single['pdf_version'] == 1 &&
        blocked.notes.single['local_version'] == 2 &&
        remote.requests == requests &&
        remote.commits == 2 &&
        listEquals(bytes, remote.source.bytes),
    'old version protected',
  );
  await restore(first.digest);
  debugPrint(
    'SABER_PROBE rejected=2 blocked=2 mediaRequests=0 firstRestored=true',
  );
  final valid = await workspace.generate();
  await workspace.requestNow();
  _require(await run(), 'corrected outputs');
  final updated = await workspace.status();
  _require(
    valid.version == 3 &&
        updated.jobs.isEmpty &&
        updated.notes.single['source_version'] == 3 &&
        updated.notes.single['pdf_version'] == 3 &&
        listEquals(ids, [remote.source.id, remote.pdf.id]) &&
        remote.sessions == 4 &&
        remote.commits == 4,
    'corrected version',
  );
  await restore(valid.digest);
  await store.verify(first);
  await store.verify(invalid);
  await store.verify(valid);
  _require(
    await _deliveries(workspace).list(followLinks: false).isEmpty,
    'scratch released',
  );
  debugPrint(
    'SABER_PROBE corrected=3 sameIds=true restored=true pending=0 commits=4 groups=3',
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (const bool.fromEnvironment('SABER_INK_PROBE')) {
    return runInkProbe(await _support());
  }
  runApp(
    const MaterialApp(
      home: Scaffold(
        body: Center(child: Text('Saber Worker Probe · isolated test')),
      ),
    ),
  );
  final support = await _support();
  FlavorConfig.setupFromEnvironment();
  StrokeOptionsExtension.setDefaults();
  final subject = 'probe-${DateTime.now().microsecondsSinceEpoch}';
  final id = '$_project:$subject';
  final account = QueuedDriveSample(support, id);
  final hint = DriveAccountBinding(subject, DriveProbePlatform.email)
    ..permission = DriveProbePlatform.permission;
  await _vault.write(hint.encode(_project));
  await File('${support.path}/web-client-id')
      .writeAsString(_project, flush: true);
  await account.activate();
  final workspace = DriveWorkspace.sample(support, id);
  await workspace.generate();
  await workspace.requestNow();
  _require((await workspace.status()).jobs.length == 2, 'outbox');
  var delay = const Duration(seconds: 25);
  if (_prepareProbe) {
    await _seedPreparation(workspace);
    delay = NoteMetadataIndex.leaseTime + const Duration(seconds: 10);
  }
  final work = Workmanager();
  await work.initialize(_dispatch);
  await work.registerOneOffTask(
    'saber-probe-${account.account}',
    drivePublishTask,
    inputData: {
      'account': account.account,
      'space': DriveSpace.sample.key,
      'sender': pid,
    },
    initialDelay: delay,
  );
  debugPrint('SABER_PROBE armed pid=$pid jobs=2 delay=${delay.inSeconds}s');
}

@pragma('vm:entry-point')
void _dispatch() {
  Workmanager().executeTask((name, input) async {
    try {
      final support = await _support();
      _require(name == drivePublishTask && input != null, 'input');
      final payload = input!;
      final remote = SimDrive();
      final os = DriveProbePlatform();
      final auth = os.install(_vault);
      var connected = false;
      final DriveWorkerServices services = (
        auth: auth,
        createClient: (grant) => DriveApi(MockClient(remote.handle), grant),
        network: () async => [
          if (connected) ConnectivityResult.wifi else ConnectivityResult.none,
        ],
      );
      // A previous installation of the probe can have a pending job for a
      // different synthetic account. Its success criterion is an inert
      // completion, not an offline retry. Exercise the actual worker for it.
      if (payload['account'] != await QueuedDriveSample.activeAccount()) {
        final done = await DriveRuntime.runWorker(payload, services: services);
        _require(
          done &&
              os.scopes == 0 &&
              os.prompts == 0 &&
              os.identities == 0 &&
              remote.requests == 0,
          'retired fixture',
        );
        debugPrint('SABER_PROBE retired=true prompts=0 requests=0');
        return true;
      }
      debugPrint(
        'SABER_PROBE dispatched pid=$pid separate=${pid != payload["sender"]}',
      );
      final retry = await DriveRuntime.runWorker(payload, services: services);
      _require(!retry && os.scopes == 0 && remote.requests == 0, 'offline');
      connected = true;
      final wrong = await DriveRuntime.runWorker({
        ...payload,
        'account': 'foreign',
      }, services: services);
      _require(wrong && os.scopes == 0 && remote.requests == 0, 'foreign');
      final result = await DriveRuntime.runWorker(payload, services: services);
      _require(auth.storageIdentity != null, 'encrypted account');
      final workspace = DriveWorkspace.sample(support, auth.storageIdentity!);
      final state = await workspace.status();
      final note = state.notes.single;
      debugPrint(
        'SABER_PROBE completed=$result pending=${state.jobs.length} '
        'source=${note["source_version"]} pdf=${note["pdf_version"]} '
        'commits=${remote.commits} prompts=${os.prompts} scopes=${os.scopes} identities=${os.identities}',
      );
      for (final job in state.jobs) {
        debugPrint(
          'SABER_PROBE pending output=${job["output"]} error=${job["last_error"]}',
        );
      }
      _require(
        result &&
            state.jobs.isEmpty &&
            note['source_version'] == 1 &&
            note['pdf_version'] == 1 &&
            remote.commits == 2 &&
            os.scopes >= 2 &&
            os.identities == os.scopes &&
            os.prompts == 0,
        'verified outputs',
      );
      _require(
        remote.pdf.bytes.length > 1000 && remote.source.bytes.length > 1000,
        'payloads',
      );
      if (_prepareProbe) {
        final head = await workspace.store.open(DriveWorkspace.demoPath);
        await workspace.store.verify(head!);
        _require(
          head.digest == remote.source.tags['saberGroup'] &&
              head.digest == remote.pdf.tags['saberGroup'] &&
              await _deliveries(workspace).list(followLinks: false).isEmpty,
          'partial preparation recovery',
        );
        debugPrint('SABER_PROBE scratchEmpty=true groupVerified=true');
      }
      if (_restoreProbe) {
        await _verifyRecovery(
          workspace,
          remote,
          () => DriveRuntime.runWorker(payload, services: services),
        );
        _require(os.prompts == 0, 'no UI');
      }
      await _vault.clear();
      _require(await _vault.read() == null, 'logout');
      debugPrint(
        'SABER_PROBE PASS simulated service only '
        'sourceBytes=${remote.source.bytes.length} pdfBytes=${remote.pdf.bytes.length} '
        'offlineRetry=true foreignBlocked=true logout=true',
      );
      return true;
    } catch (e, stack) {
      debugPrint(
        'SABER_PROBE FAIL type=${e.runtimeType} frame=${stack.toString().split("\n").first}',
      );
      return false;
    }
  });
}
