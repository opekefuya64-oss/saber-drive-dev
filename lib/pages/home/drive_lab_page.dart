import 'dart:io';

import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_authorization.dart';
import 'package:saber/data/drive/drive_lab.dart';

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
  var _busy = true;
  var _access = false;

  @override
  void initState() {
    super.initState();
    _setup();
  }

  File get _clientIdFile => File('${_storage!.path}/web-client-id');

  Future<void> _setup() async {
    try {
      final appStorage = await getApplicationSupportDirectory();
      if (!mounted) return;
      _storage = await Directory('${appStorage.path}/drive-phase-1').create();
      if (!mounted) return;
      if (_clientId.text.isEmpty && _clientIdFile.existsSync()) {
        final saved = await _clientIdFile.readAsString();
        if (!mounted) return;
        _clientId.text = saved;
      }
      if (_clientId.text.isEmpty) return;
      await _authorization.configure(_clientId.text.trim());
      await _authorization.restore();
      await _refresh();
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

  Future<void> _refresh() async {
    _api?.close();
    _api = null;
    _lab = null;
    _access = false;
    final id = _authorization.storageIdentity;
    if (id == null || !await _authorization.hasDriveAccess() || !mounted)
      return;
    _access = true;
    final api = DriveApi(http.Client(), _authorization.tokenProvider());
    _api = api;
    _lab = DriveLab(directory: _storage!, accountId: id, api: api);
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
      appBar: AppBar(title: const Text('Google Drive test')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            'Uses Saber Drive Dev Tests and a generated sample. '
            'Saber notes stay on this device.',
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _clientId,
            decoration: const InputDecoration(labelText: 'Web OAuth client ID'),
            enabled: ready && account == null,
            autocorrect: false,
          ),
          Text(switch ((account != null, _access)) {
            (false, _) => 'Google account not connected',
            (true, false) => 'Connected · Drive permission needed',
            (true, true) => 'Connected · drive.file authorized',
          }),
          if (_busy) const LinearProgressIndicator(),
          Wrap(
            spacing: 8,
            children: [
              OutlinedButton(
                onPressed: ready && account == null
                    ? () => _run('Google login', () async {
                        final id = _clientId.text.trim();
                        DriveAuthorization.validateClientId(id);
                        await _clientIdFile.writeAsString(id, flush: true);
                        await _authorization.configure(id);
                        await _authorization.signIn();
                        await _refresh();
                      })
                    : null,
                child: const Text('Google login'),
              ),
              OutlinedButton(
                onPressed: ready && account != null
                    ? () => _run('Authorize Drive', () async {
                        await _authorization.grantDriveAccess();
                        await _refresh();
                      })
                    : null,
                child: const Text('Authorize Drive'),
              ),
              OutlinedButton(
                onPressed: ready && account != null
                    ? () => _run('Sign out', () async {
                        await _authorization.signOut();
                        await _refresh();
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
              ],
            ],
          ),
          const SizedBox(height: 12),
          for (final entry in _logs) SelectableText(entry),
        ],
      ),
    );
  }
}
