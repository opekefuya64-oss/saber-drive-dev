import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_authorization.dart';
import 'package:saber/data/drive/drive_library.dart';
import 'package:saber/data/drive/drive_run_queue.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/editor/editor_exporter.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/prefs.dart';
import 'package:saber/data/tools/stroke_properties.dart';

const drivePublishTask = 'saber-drive-pair';
typedef ScheduleDrive = Future<void> Function(
  DriveWorkspace space,
  Duration after,
);

/// The Android entry point always uses the platform defaults. Standalone
/// probes can supply a synthetic account and transport without putting
/// credentials, clients or test flags into WorkManager input data.
typedef DriveWorkerServices = ({
  DriveAuthorization auth,
  DriveApi Function(DriveToken) createClient,
  Future<List<ConnectivityResult>> Function() network,
});

/// Coordinates one signed-in account. No interactive auth is requested from
/// startup, background work or save callbacks. Tokens stay in the Google SDK.
class DriveRuntime {
  new _(this.support, this.identity, this.workspace, this._services);
  final DriveWorkerServices _services;
  static final DriveWorkerServices _platform = (
    auth: _auth,
    createClient: DriveApi.authenticated,
    network: Connectivity().checkConnectivity,
  );

  final Directory support;
  final String identity;
  final DriveWorkspace workspace;
  final changes = ValueNotifier(0);
  Timer? _timer;
  StreamSubscription<List<ConnectivityResult>>? _network;
  var _stopped = false;
  var _armGeneration = 0;
  late final _queue = DriveRunQueue(_sync);
  String? issue;

  static final _auth = DriveAuthorization.instance;
  static ScheduleDrive? schedule;
  static DriveRuntime? current;
  static Future<void>? _resuming;
  static StreamSubscription<List<ConnectivityResult>>? _reconnect;
  static var _sessionGeneration = 0;
  bool get _active =>
      !_stopped &&
      _services.auth.storageIdentity == identity &&
      workspace.active &&
      (workspace.space == .sample || FileManager.useLocalNoteGroups);

  static Future<DriveRuntime> attach(Directory support, String identity) async {
    if (_auth.storageIdentity != identity)
      throw const DriveFailure(
        DriveFailureCode.authorization,
        'Account changed',
      );
    final old = current;
    if (old != null && old.identity == identity && !old._stopped) return old;
    disconnect();
    final generation = _sessionGeneration;
    final space = personalDriveAccepted
        ? DriveWorkspace.personal(support, identity, FileManager.noteGroups)
        : DriveWorkspace.sample(support, identity);
    await space.prepare();
    if (_auth.storageIdentity != identity || generation != _sessionGeneration) {
      throw const DriveFailure(
        DriveFailureCode.authorization,
        'Account changed',
      );
    }
    final session = DriveRuntime._(support, identity, space, _platform);
    current = session;
    bindEditor(support);
    session._network = Connectivity().onConnectivityChanged.listen(
      (links) {
        if (space.options.allows(links)) unawaited(session.arm());
      },
      onError: (_) {
        session._notify('network');
      },
    );
    await session.replay();
    return session;
  }

  static void disconnect() {
    _sessionGeneration++;
    unawaited(_reconnect?.cancel());
    _reconnect = null;
    final old = current;
    current = null;
    FileManager.onDriveCommit = null;
    FileManager.accountForNewNote = null;
    old?._stop();
  }

  void _stop() {
    _stopped = true;
    _queue.close();
    _timer?.cancel();
    unawaited(_network?.cancel());
  }

  static Future<void> resume() {
    if (!Platform.isAndroid) return Future.value();
    return _resuming ??= _restore().whenComplete(() => _resuming = null);
  }

  static Future<void> _restore() async {
    final generation = _sessionGeneration;
    try {
      final active = await QueuedDriveSample.activeAccount();
      if (active == null || generation != _sessionGeneration) return;
      if (current case final session?
          when session.workspace.library.account == active) {
        await session.replay();
        return;
      }
      if (personalDriveAccepted && FileManager.useLocalNoteGroups) {
        final writer = DriveWorkspace.boundWriter(
          await _supportDirectory(),
          FileManager.noteGroups,
        );
        if (writer != null && writer.options.automatic) {
          await writer.replay();
          await _scheduleOffline(writer);
        }
      }
      if (generation != _sessionGeneration) return;
      // After a cold start offline there is no account-bound session to
      // receive network events yet. Only a previously active account can
      // install this listener. Disconnect cancels it before signing out.
      _reconnect ??= Connectivity().onConnectivityChanged.listen((links) {
        if (current == null && links.any((v) => v != ConnectivityResult.none)) {
          unawaited(resume());
        }
      }, onError: (_) {});
      final links = await Connectivity().checkConnectivity();
      if (!links.any((v) => v != ConnectivityResult.none) ||
          generation != _sessionGeneration)
        return;
      final restored = await _silentSession(active, _auth);
      if (restored != null && generation == _sessionGeneration) {
        await attach(restored.$1, restored.$2);
      }
    } catch (_) {
      // A foreground sign-in can renew a grant. Never log auth details.
      current?._notify('authorization');
    }
  }

  static Future<Directory> _supportDirectory() async => Directory(
    p.join((await getApplicationSupportDirectory()).path, 'drive-phase-1'),
  );

  static Future<void> configureEditor() async {
    if (!personalDriveAccepted || !Platform.isAndroid) return;
    try {
      bindEditor(await _supportDirectory());
    } catch (_) {
      // No validated ownership means the editor remains local-only.
    }
  }

  static Future<(Directory, String)?> _silentSession(
    String account,
    DriveAuthorization auth,
  ) async {
    if (await QueuedDriveSample.activeAccount() != account) return null;
    final support = await _supportDirectory();
    final clientId = await File(p.join(support.path, 'web-client-id'))
        .readAsString();
    await auth.configure(clientId.trim());
    if (!await auth.restore(account)) return null;
    final id = auth.storageIdentity;
    if (id == null ||
        QueuedDriveSample.identityHash(id) != account ||
        !await auth.hasDriveAccess() ||
        await QueuedDriveSample.activeAccount() != account)
      return null;
    return (support, id);
  }

  static Future<bool> runWorker(
    Map<String, dynamic>? data, {
    DriveWorkerServices? services,
  }) async {
    final environment = services ?? _platform;
    final account = data?['account'];
    if (account is! String ||
        data?['space'] !=
            (personalDriveAccepted
                ? DriveSpace.personal.key
                : DriveSpace.sample.key))
      return true;
    DriveApi? api;
    try {
      if (await QueuedDriveSample.activeAccount() != account) return true;
      if (!(await environment.network()).any(
        (v) => v != ConnectivityResult.none,
      ))
        return false;
      final session = await _silentSession(account, environment.auth);
      if (session == null) return true;
      FlavorConfig.setupFromEnvironment();
      StrokeOptionsExtension.setDefaults();
      if (personalDriveAccepted) {
        await Future.wait([
          stows.username.waitUntilRead(),
          stows.ncPassword.waitUntilRead(),
          stows.encPassword.waitUntilRead(),
          stows.customDataDir.waitUntilRead(),
        ]);
        await FileManager.init(shouldWatchRootDirectory: false);
        if (!FileManager.useLocalNoteGroups) return true;
      }
      final space = personalDriveAccepted
          ? DriveWorkspace.personal(
              session.$1,
              session.$2,
              FileManager.noteGroups,
            )
          : DriveWorkspace.sample(session.$1, session.$2);
      if (!space.active || !space.options.automatic) return true;
      if (!space.options.allows(await environment.network())) return false;
      final run = DriveRuntime._(session.$1, session.$2, space, environment);
      api = run.client();
      await space.prepare();
      await space.replay();
      final pending = await space.pump(
        api,
        allowed: () => run._active,
        foreground: false,
      );
      return !pending;
    } on DriveFailure catch (failure) {
      return failure.code != .network;
    } on Exception {
      return false;
    } finally {
      api?.close();
    }
  }

  DriveApi client() {
    final credentials = _services.auth.tokenProvider();
    return _services.createClient(({rejectedToken}) async {
      if (!_active)
        throw const DriveFailure(
          DriveFailureCode.authorization,
          'Account changed',
        );
      if (!workspace.options.allows(await _services.network())) {
        throw const DriveFailure(DriveFailureCode.network, 'Network policy');
      }
      final token = await credentials(rejectedToken: rejectedToken);
      if (!_active)
        throw const DriveFailure(
          DriveFailureCode.authorization,
          'Account changed',
        );
      return token;
    });
  }

  /// Separate durable editor intent from a live OAuth session. The disabled
  /// deployment never registers either hook. No token is needed for capture.
  static void bindEditor(Directory support) {
    if (!personalDriveAccepted) return;
    FileManager.accountForNewNote = (store) {
      if (!FileManager.useLocalNoteGroups) return null;
      final writer = DriveWorkspace.boundWriter(support, store);
      if (writer == null || !writer.options.automatic) return null;
      return writer.library.account;
    };
    FileManager.onDriveCommit =
        (
          NoteSnapshot snapshot, {
          required bool created,
          required bool urgent,
        }) async {
          if (!FileManager.useLocalNoteGroups) return;
          final writer = DriveWorkspace.boundWriter(
            support,
            FileManager.noteGroups,
          );
          if (writer == null) return;
          final enrolled = await writer.editorCommit(
            snapshot,
            created: created,
            urgent: urgent,
          );
          if (!enrolled || !writer.active || !writer.options.automatic) return;
          final session = current;
          if (session != null &&
              session._active &&
              session.workspace.library == writer.library &&
              session.workspace.database.path == writer.database.path) {
            unawaited(session.arm());
          } else {
            unawaited(_scheduleOffline(writer));
          }
        };
  }

  static Future<void> _scheduleOffline(DriveWorkspace writer) async {
    try {
      final due = await writer.nextWake(foreground: false);
      if (due == null || !writer.active || !writer.options.automatic) return;
      final delay = Duration(
        milliseconds: due - DateTime.now().millisecondsSinceEpoch,
      );
      await schedule?.call(writer, delay.isNegative ? Duration.zero : delay);
    } catch (_) {
      current?._notify('schedule');
    }
  }

  DriveLibrary get library => DriveLibrary(
    workspace: workspace.space == .sample
        ? DriveWorkspace.sample(support, identity, reader: true)
        : workspace,
    createClient: client,
    isCurrent: () => identical(current, this) && _active,
  );

  Future<DriveLibrary> openLibrary() async {
    if (workspace.space == .personal) {
      if (!FileManager.useLocalNoteGroups)
        throw const DriveFailure(
          DriveFailureCode.conflict,
          'Nextcloud already owns the library',
        );
      await workspace.bindOwner();
    }
    final reader = library;
    reader.check();
    return reader;
  }

  Future<void> replay() async {
    if (!_active) return;
    try {
      final reader = library;
      if (reader.workspace.database.existsSync()) {
        try {
          await reader.recover();
        } catch (_) {
          _notify('storage');
        }
      }
      await workspace.replay();
      await arm();
    } on Exception {
      _notify('storage');
    }
  }

  void _notify([String? problem]) {
    if (_stopped) return;
    issue = problem;
    changes.value++;
  }

  Future<void> arm({bool background = true}) async {
    final generation = ++_armGeneration;
    _timer?.cancel();
    if (!_active || !workspace.options.automatic) return;
    try {
      final due = await workspace.nextWake(
        foreground: EditorExporter.canRasterize,
      );
      if (generation != _armGeneration ||
          !_active ||
          due == null ||
          !workspace.options.automatic)
        return;
      final delay = Duration(
        milliseconds: due - DateTime.now().millisecondsSinceEpoch,
      );
      final after = delay.isNegative ? Duration.zero : delay;
      _timer?.cancel();
      _timer = Timer(after, () => unawaited(sync()));
      if (background) await schedule?.call(workspace, after);
    } on Exception {
      _notify('schedule');
    }
  }

  Future<void> sync({bool manual = false}) => _queue.request(manual: manual);

  Future<void> _sync({required bool manual}) async {
    if (!_active || (!manual && !workspace.options.automatic)) return;
    _armGeneration++;
    _timer?.cancel();
    DriveApi? api;
    try {
      if (manual) {
        await workspace.replay();
        await workspace.requestNow();
      }
      if (!workspace.options.allows(await Connectivity().checkConnectivity())) {
        _notify('network');
        if (workspace.options.automatic)
          await schedule?.call(workspace, Duration.zero);
        return;
      }
      api = client();
      final pending = await workspace.pump(
        api,
        allowed: () => _active,
        manual: manual,
        foreground: EditorExporter.canRasterize,
      );
      _notify();
      if (pending) await arm();
    } on DriveFailure catch (error) {
      _notify(error.code.name);
    } catch (_) {
      _notify('interrupted');
    } finally {
      api?.close();
    }
  }
}
