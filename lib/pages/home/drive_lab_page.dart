import 'dart:async';
import 'dart:io';

import 'package:google_sign_in/google_sign_in.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_authorization.dart';
import 'package:saber/data/drive/drive_lab.dart';
import 'package:saber/data/drive/drive_runtime.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/main.dart' show scheduleQueuedDriveSample;
import 'package:saber/pages/home/drive_device_panel.dart';
import 'package:saber/pages/home/drive_self_check.dart';
import 'package:saber/pages/home/drive_workspace_panel.dart';
import 'package:saber/pages/home/note_storage_panel.dart';

class DriveLabPage extends StatefulWidget {
  const new({super.key});

  @override
  State<DriveLabPage> createState() => _DriveLabPageState();
}

class _DriveLabPageState extends State<DriveLabPage> {
  final _clientId = TextEditingController(
    text: const String.fromEnvironment('SABER_DRIVE_WEB_CLIENT_ID'),
  );
  final _authorization = DriveAuthorization.instance;
  final _logs = <String>[];
  Directory? _storage;
  DriveApi? _api;
  DriveLab? _lab;
  QueuedDriveSample? _queuedSample;
  Timer? _sourceWake;
  AppLifecycleListener? _sourceLifecycle;
  var _busy = true;
  var _access = false;

  @override
  void initState() {
    super.initState();
    _sourceLifecycle = AppLifecycleListener(onResume: _requestSourceWake);
    _setup();
  }

  File get _clientIdFile => File('${_storage!.path}/web-client-id');

  Future<void> _setup() async {
    try {
      final appStorage = await getApplicationSupportDirectory();
      if (!mounted) return;
      _storage = await Directory('${appStorage.path}/drive-phase-1').create();
      if (!mounted) return;
      if (_clientIdFile.existsSync()) {
        final saved = (await _clientIdFile.readAsString()).trim();
        if (!mounted) return;
        if (saved.isNotEmpty) _clientId.text = saved;
      }
      if (_clientId.text.isEmpty) return;
      final active = await QueuedDriveSample.activeAccount();
      if (!mounted || active == null) return;
      await _authorization.configure(_clientId.text.trim());
      if (await _authorization.restore(active)) await _refresh();
    } on GoogleSignInException catch (error) {
      _record('Restore login: ${error.code.name}');
    } on DriveFailure catch (error) {
      _record(error.toString());
    } on Exception {
      _record('Could not open the test environment');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _record(String text) {
    if (!mounted) return;
    setState(() {
      _logs.insert(0, text);
      if (_logs.length > 18) _logs.removeLast();
    });
  }

  Future<void> _refresh({bool interactive = false}) async {
    _sourceWake?.cancel();
    _api?.close();
    _api = null;
    _lab = null;
    _queuedSample = null;
    _access = false;
    final id = _authorization.storageIdentity;
    if (id == null || !await _authorization.hasDriveAccess() || !mounted)
      return;
    final queued = QueuedDriveSample(_storage!, id);
    if (interactive) {
      await _authorization.remember();
      if (!mounted || _authorization.storageIdentity != id) return;
      await queued.activate();
    }
    if (!queued.isActive || !mounted) return;
    await DriveRuntime.attach(_storage!, id);
    if (!mounted || !queued.isActive || _authorization.storageIdentity != id)
      return;
    _access = true;
    final api = DriveApi.authenticated(_authorization.tokenProvider());
    _api = api;
    _lab = DriveLab(directory: _storage!, accountId: id, api: api);
    _queuedSample = queued;
    _requestSourceWake();
  }

  void _requestSourceWake() {
    _sourceWake?.cancel();
    if (!mounted || _queuedSample == null) return;
    _sourceWake = Timer(const Duration(seconds: 6), () async {
      if (_busy) {
        _requestSourceWake();
        return;
      }
      final queued = _queuedSample;
      final api = _api;
      if (queued == null || api == null) return;
      try {
        if (await queued.pump(api) && mounted && identical(api, _api)) {
          _requestSourceWake();
        }
      } on DriveFailure catch (error) {
        if (!mounted || !identical(api, _api)) return;
        _record('Queued source: $error');
        if (error.code == .network) _requestSourceWake();
      } on Exception {
        if (!mounted || !identical(api, _api)) return;
        _record('Queued source could not run');
      }
    });
  }

  Future<void> _queueSyntheticSource(DriveLab lab) async {
    final queued = _queuedSample!;
    final version = await queued.enqueue((version) {
      final sample = EditorCoreInfo.fromJson(
        {'v': EditorCoreInfo.sbnVersion, 'l': 32 + version % 100},
        filePath: '/synthetic-ink',
        onlyFirstPage: true,
      );
      try {
        return sample.saveToBinary(currentPageIndex: 0).$1;
      } finally {
        sample.dispose();
      }
    });
    _record('Synthetic source v$version saved in the test queue');
    await queued.configureSourceFolder(await lab.initialize());
    await scheduleQueuedDriveSample(queued.account);
    _requestSourceWake();
  }

  Future<void> _run(String label, Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      _record('$label complete');
    } on GoogleSignInException catch (error) {
      _record('$label: ${error.code.name}');
    } on DriveFailure catch (error) {
      _record('$label: $error');
      if (error.code == DriveFailureCode.authorization && error.status != 403) {
        _access = false;
      }
    } on Exception {
      _record('$label: unexpected test failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _checkTwoSessions(DriveLab lab) async {
    final peer = DriveApi.authenticated(_authorization.tokenProvider());
    try {
      final trial = await lab.checkTwoSessions(peer);
      final tag = trial.sawStrongTag
          ? '两次 PATCH 使用同一强 ETag'
          : '没有强 ETag，无法验证条件覆盖';
      final outcome = trial.bothPublished
          ? '两个会话均能提交，较晚的提交覆盖了前一次'
          : trial.observedPreconditionFailure
          ? '本次旧会话收到 HTTP 412，已核对首个版本仍在'
          : '旧会话收到 HTTP ${trial.rejection}，不足以确认条件保护';
      for (final file in [trial.base, trial.first, trial.last]) {
        _file(file);
      }
      _record(
        '$tag。$outcome。版本 ${trial.base.version} → ${trial.first.version} → ${trial.last.version}。'
        '本次结果仅限测试样本，仍须保持单台设备写入。',
      );
    } finally {
      peer.close();
    }
  }

  void _file(DriveFile file) {
    _record(
      'fileId ${file.id} · version ${file.version}'
      '${file.revision == null ? '' : ' · revision ${file.revision}'}',
    );
    _record(
      '${file.size} bytes · '
      '${file.sha256Checksum == null ? 'MD5 ${file.md5Checksum}' : 'SHA-256 ${file.sha256Checksum}'}',
    );
  }

  @override
  void dispose() {
    _sourceWake?.cancel();
    _sourceLifecycle?.dispose();
    _api?.close();
    _clientId.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final account = _authorization.accountId;
    final lab = _access ? _lab : null;
    final ready = !_busy && _storage != null;
    return Scaffold(
      appBar: AppBar(title: const Text('Google Drive')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (!personalDriveAccepted)
            const Text(
              '开发验证只使用 Saber Drive Dev Tests 和程序生成的样本。'
              '真实云端验收前，个人笔记不会自动上传。自动卸载已关闭。',
            ),
          const SizedBox(height: 12),
          const DriveSelfCheck(),
          const Wrap(
            spacing: 10,
            children: [NoteStoragePanel(), DriveDevicePanel()],
          ),
          const SizedBox(height: 16),
          Text(
            '连接 Google Drive',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          TextField(
            controller: _clientId,
            decoration: const InputDecoration(labelText: 'Web OAuth client ID'),
            enabled: ready && account == null,
            autocorrect: false,
          ),
          Text(switch ((account != null, _access)) {
            (false, _) => 'Google account not connected',
            (true, false) => '已记录账号 · 仍需核验 Drive 授权',
            (true, true) => 'Connected · drive.file authorized',
          }),
          if (_authorization.accountLabel case final label?) Text(label),
          if (_busy) const LinearProgressIndicator(),
          Wrap(
            spacing: 8,
            children: [
              OutlinedButton(
                onPressed: ready && account == null
                    ? () => _run('Google login', () async {
                        _logs.clear();
                        final id = _clientId.text.trim();
                        DriveAuthorization.validateClientId(id);
                        await _clientIdFile.writeAsString(id, flush: true);
                        await _authorization.configure(id);
                        await _authorization.signIn();
                        await _refresh(interactive: true);
                      })
                    : null,
                child: const Text('Google login'),
              ),
              OutlinedButton(
                onPressed: ready && account != null
                    ? () => _run('Authorize Drive', () async {
                        await _authorization.grantDriveAccess();
                        await _refresh(interactive: true);
                      })
                    : null,
                child: const Text('Authorize Drive'),
              ),
              OutlinedButton(
                onPressed: ready && account != null
                    ? () => _run('Sign out', () async {
                        _logs.clear();
                        _sourceWake?.cancel();
                        _api?.close();
                        _api = null;
                        _access = false;
                        DriveRuntime.disconnect();
                        final id = _authorization.storageIdentity;
                        try {
                          if (id != null) {
                            await QueuedDriveSample(_storage!, id).deactivate();
                          }
                        } finally {
                          try {
                            await _authorization.signOut();
                          } finally {
                            await _refresh();
                          }
                        }
                      })
                    : null,
                child: const Text('Sign out'),
              ),
              if (lab != null && ready) ...[
                OutlinedButton(
                  onPressed: () => _run('Create test folders', () async {
                    final source = await lab.initialize();
                    _record('Test Source folder ID $source');
                  }),
                  child: const Text('Create test folders'),
                ),
                OutlinedButton(
                  onPressed: () => _run('Upload sample', () async {
                    _file(await lab.upload(update: false));
                  }),
                  child: const Text('Upload sample'),
                ),
                OutlinedButton(
                  onPressed: () => _run('Update sample', () async {
                    _file(await lab.upload(update: true));
                  }),
                  child: const Text('Update sample'),
                ),
                OutlinedButton(
                  onPressed: () => _run('Download and verify', () async {
                    _file(await lab.verify());
                    _record('Downloaded size and checksum verified');
                  }),
                  child: const Text('Download and verify'),
                ),
                OutlinedButton(
                  onPressed: () => _run('样本暂停检查', () async {
                    final step = await lab.pauseSampleUpdate();
                    _record(
                      '服务端已收 ${step.received} / ${step.total} 字节。'
                      '已暂停，可退出重开后点“续传并下载校验”。',
                    );
                  }),
                  child: const Text('分块更新样本并暂停'),
                ),
                OutlinedButton(
                  onPressed: () => _run('样本续传检查', () async {
                    final step = await lab.resumeSampleUpdate();
                    _file(step.file);
                    _record(switch (step.resumedAt) {
                      null => '已核对上次提交，无需重新发送。',
                      0 => '从第 0 字节重传。本次未验证断点续传。',
                      final offset => '服务端确认从第 $offset 字节继续传输。',
                    });
                    await lab.verify();
                    _record('已下载，样本长度和摘要一致。');
                  }),
                  child: const Text('续传并下载校验'),
                ),
                OutlinedButton(
                  onPressed: () => _run(
                    'Queue synthetic source',
                    () => _queueSyntheticSource(lab),
                  ),
                  child: const Text('Queue synthetic source'),
                ),
                OutlinedButton(
                  onPressed: () => _run('Resume source queue', () async {
                    final queued = _queuedSample!;
                    await queued.configureSourceFolder(await lab.initialize());
                    await scheduleQueuedDriveSample(queued.account);
                    if (await queued.pump(_api!)) _requestSourceWake();
                  }),
                  child: const Text('Resume source queue'),
                ),
                OutlinedButton(
                  onPressed: () =>
                      _run('双会话提交检查', () => _checkTwoSessions(lab)),
                  child: const Text('测试双会话提交（新建独立样本）'),
                ),
              ],
            ],
          ),
          if (DriveRuntime.current case final session? when _access)
            DriveWorkspacePanel(
              key: ValueKey(session.identity),
              session: session,
            ),
          const SizedBox(height: 12),
          for (final entry in _logs) SelectableText(entry),
        ],
      ),
    );
  }
}
