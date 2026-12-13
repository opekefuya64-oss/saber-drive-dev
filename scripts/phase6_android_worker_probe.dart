// Standalone, synthetic Android harness. The Gradle target has its own
// applicationId. The ordinary app never imports this file or these fakes.
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:saber/data/drive/drive_account_binding.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_runtime.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/tools/stroke_properties.dart';
import 'package:workmanager/workmanager.dart';

import '../test/utils/drive_headless_platform.dart';
import '../test/utils/drive_ink_probe.dart';
import '../test/utils/simulated_drive.dart';

const _vault = AndroidDriveBindingVault();
const _package = 'com.adilhanney.saber.drivedev.workerprobe';
const _project = DriveProbePlatform.project;

void _require(bool value, String stage) {
  if (!value) throw StateError('Worker probe failed at $stage');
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
    initialDelay: const Duration(seconds: 25),
  );
  debugPrint('SABER_PROBE armed pid=$pid jobs=2 delay=25s');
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
