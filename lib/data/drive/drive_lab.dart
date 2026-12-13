import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:saber/data/drive/drive_api.dart';

part 'drive_commit_probe.dart';

enum _SampleAction { create, update, pause, resume }

typedef _SampleStep = ({DriveFile? file, int? offset});

/// Durable state for the deliberately isolated, single-writer Phase 1 lab.
class DriveLab {
  new({
    required Directory directory,
    required String accountId,
    required this._api,
  }) : _directory = Directory(
         '${directory.path}/${sha256.convert(utf8.encode(accountId))}',
       );

  static const _sampleName = 'saber-phase1-synthetic.bin';
  static const _sampleSize = 2 * 1024 * 1024 + 37;
  static const _changed = DriveFailure(
    DriveFailureCode.conflict,
    'Remote file changed, disappeared or could not be confirmed',
  );
  static const _folders = (
    wrapper: 'Saber Drive Dev Tests',
    root: 'Saber_Notes',
    source: 'Source',
    pdf: 'PDF',
  );

  final Directory _directory;
  final DriveApi _api;
  static final _activeDirectories = <String>{};

  File get _journal => File('${_directory.path}/journal.json');
  File get _replacement => File('${_directory.path}/journal.json.tmp');
  File get _sample => File('${_directory.path}/sample.bin');

  Future<Map<String, dynamic>> _load() async {
    await _directory.create(recursive: true);
    if (!_journal.existsSync()) return {};
    try {
      return jsonDecode(await _journal.readAsString()) as Map<String, dynamic>;
    } on FormatException {
      throw const DriveFailure(
        DriveFailureCode.storage,
        'Saved test state could not be read',
      );
    }
  }

  Future<void> _save(Map<String, dynamic> state) async {
    await _replacement.writeAsString(jsonEncode(state), flush: true);
    await _replacement.rename(_journal.path);
  }

  Future<T> _exclusive<T>(
    Future<T> Function(Map<String, dynamic> state) execute,
  ) async {
    if (!_activeDirectories.add(_directory.path)) {
      throw const DriveFailure(
        DriveFailureCode.storage,
        'Test already running',
      );
    }
    try {
      return await execute(await _load());
    } on FileSystemException {
      throw const DriveFailure(DriveFailureCode.storage, 'Local test storage');
    } finally {
      _activeDirectories.remove(_directory.path);
    }
  }

  Future<String> _folder(
    Map<String, dynamic> state,
    String role,
    String parent,
    String name,
  ) async {
    final entry = state[role] as Map<String, dynamic>?;
    final candidates = await _api.findTestEntries(parent, role, folders: true);
    if (candidates.length > 1) throw _changed;
    final candidate = candidates.singleOrNull;
    final id =
        (entry?['id'] as String?) ?? candidate?.id ?? await _api.reserveId();
    if (candidate != null && candidate.id != id) throw _changed;
    if (entry == null) {
      state[role] = {'id': id, 'confirmed': false};
      await _save(state);
    }
    var file = await _api.metadata(id);
    if (file == null && entry?['confirmed'] != true) {
      await _api.createFolder(id, parent, name, role);
      file = await _api.metadata(id);
    }
    final expectedParent = (entry?['parent'] as String?) ?? parent;
    if (file == null ||
        file.trashed ||
        file.mimeType != driveFolderMime ||
        file.name != name ||
        file.parents.length != 1 ||
        (expectedParent != 'root' && file.parents.single != expectedParent) ||
        file.properties['saberPhase1'] != role) {
      throw _changed;
    }
    if (entry?['confirmed'] != true) {
      state[role] = {
        'id': id,
        'parent': file.parents.single,
        'confirmed': true,
      };
      await _save(state);
    }
    return id;
  }

  Future<String> _initialize(Map<String, dynamic> state) async {
    final wrapper = await _folder(state, 'wrapper', 'root', _folders.wrapper);
    final root = await _folder(state, 'root', wrapper, _folders.root);
    final source = await _folder(state, 'source', root, _folders.source);
    await _folder(state, 'pdf', root, _folders.pdf);
    return source;
  }

  Future<String> initialize() => _exclusive(_initialize);

  Future<void> _writeSample(String operationId) async {
    final output = await _sample.open(mode: FileMode.writeOnly);
    try {
      // Deterministic bytes let a restarted process reconstruct pending media.
      final random = Random(int.parse(operationId.substring(0, 8), radix: 16));
      var remaining = _sampleSize;
      while (remaining > 0) {
        final block = Uint8List(min(remaining, 64 * 1024));
        for (var i = 0; i < block.length; i++) {
          block[i] = random.nextInt(256);
        }
        await output.writeFrom(block);
        remaining -= block.length;
      }
      await output.flush();
    } finally {
      await output.close();
    }
  }

  static String _operationId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  static void _validateSample(DriveFile file, String parent) {
    if (file.trashed ||
        file.name != _sampleName ||
        file.mimeType != 'application/octet-stream' ||
        file.parents.singleOrNull != parent ||
        file.properties['saberPhase1'] != 'sample') {
      throw _changed;
    }
  }

  /// Calling either test action resumes an operation already in the journal.
  Future<DriveFile> upload({required bool update}) async =>
      (await _transfer(update ? .update : .create)).file!;

  /// Make the interruption reproducible even on a fast connection. Only an
  /// existing, previously verified synthetic sample can be updated here.
  Future<({int received, int total})> pauseSampleUpdate() async {
    final step = await _transfer(.pause);
    if (step.file != null || step.offset == null) {
      throw const DriveFailure(
        DriveFailureCode.protocol,
        'No partial upload observed',
      );
    }
    return (received: step.offset!, total: _sampleSize);
  }

  /// null means a prior commit was confirmed without sending more bytes.
  /// Zero means the media restarted. Only a positive server offset provides
  /// evidence of a partial upload on this particular attempt.
  Future<({DriveFile file, int? resumedAt})> resumeSampleUpdate() async {
    final step = await _transfer(.resume);
    return (file: step.file!, resumedAt: step.offset);
  }

  Future<_SampleStep> _transfer(_SampleAction action) => _exclusive((
    state,
  ) async {
    final saved = state['sample'] as Map<String, dynamic>?;
    final version = saved?['version'] as String?;
    var pending = saved?['pending'] as Map<String, dynamic>?;
    if (action == .resume && pending?['pauseTrial'] != true) {
      throw const DriveFailure(
        DriveFailureCode.storage,
        'No paused sample for this account',
      );
    }
    if (action == .pause && pending != null) {
      throw const DriveFailure(
        DriveFailureCode.storage,
        'Finish the pending sample first',
      );
    }
    if (action == .pause && _api.chunkSize >= _sampleSize) {
      throw const DriveFailure(
        DriveFailureCode.protocol,
        'Sample must span multiple chunks',
      );
    }
    if (pending == null && action != .create && version == null) {
      throw const DriveFailure(
        DriveFailureCode.storage,
        'Upload a sample first',
      );
    }
    final parent = await _initialize(state);
    final id = (saved?['id'] as String?) ?? await _api.reserveId();
    if (saved == null) {
      final candidates = await _api.findTestEntries(parent, 'sample');
      if (candidates.isNotEmpty) throw _changed;
    }
    var remote = await _api.metadata(id);
    if (remote != null) _validateSample(remote, parent);
    void checkBase(DriveFile? current) {
      if (current?.version != version) throw _changed;
      if (current == null) return;
      if (current.size != _sampleSize ||
          (saved?['sha256'] != null &&
              current.sha256Checksum != null &&
              current.sha256Checksum != saved?['sha256']) ||
          (saved?['md5'] != null &&
              current.md5Checksum != null &&
              current.md5Checksum != saved?['md5']) ||
          (current.sha256Checksum == null && current.md5Checksum == null)) {
        throw _changed;
      }
    }

    int? resumedAt;
    _SampleStep completed(DriveFile file) => (file: file, offset: resumedAt);
    if (pending == null) {
      checkBase(remote);
      if (action == .create && remote != null) return completed(remote);
      pending = {
        'operation': _operationId(),
        'finalSent': false,
        if (action == .pause) 'pauseTrial': true,
      };
      state['sample'] = {
        ...?saved,
        'id': id,
        'version': version,
        'pending': pending,
      };
      await _save(state);
    }
    final operation = pending['operation'] as String;
    await _writeSample(operation);
    final expected = await DriveFingerprint.ofFile(_sample.path);
    if (pending['payload'] != null &&
        pending['payload'] != expected.sha256Hex) {
      throw const DriveFailure(
        DriveFailureCode.integrity,
        'Sample changed while paused',
      );
    }

    Future<DriveFile?> reconcile() async {
      final current = await _api.metadata(id);
      if (current != null) {
        _validateSample(current, parent);
        if (current.properties['saberOperation'] == operation) {
          if (!expected.matches(current)) {
            throw const DriveFailure(
              DriveFailureCode.integrity,
              'Uploaded sample does not match',
            );
          }
          state['sample'] = {
            'id': id,
            'version': current.version,
            'sha256': expected.sha256Hex,
            'md5': expected.md5Hex,
          };
          await _save(state);
          await _sample.delete();
          return current;
        }
      }
      checkBase(current);
      remote = current;
      return null;
    }

    final alreadyCommitted = await reconcile();
    if (alreadyCommitted != null) return completed(alreadyCommitted);

    for (var recovery = 0; recovery < 4; recovery++) {
      final savedSession = pending['session'] as String?;
      late Uri session;
      try {
        session = savedSession == null
            ? await _api.startUpload(
                id: id,
                parent: parent,
                name: _sampleName,
                operationId: operation,
                size: expected.size,
                previous: remote,
              )
            : DriveApi.uploadSession(savedSession);
        if (savedSession == null) {
          pending['payload'] = expected.sha256Hex;
          pending['session'] = session.toString();
          await _save(state);
        }

        var offset = savedSession == null
            ? 0
            : await _api.uploadPart(session, expected.size);
        resumedAt ??= offset;
        while (offset != null) {
          final start = offset;
          final end = min(start + _api.chunkSize, expected.size);
          if (end == expected.size) {
            // A preflight narrows conflicts; it cannot fence the final commit.
            final committed = await reconcile();
            if (committed != null) return completed(committed);
          }
          final input = await _sample.open();
          late final Uint8List bytes;
          try {
            await input.setPosition(start);
            bytes = await input.read(end - start);
          } finally {
            await input.close();
          }
          if (bytes.length != end - start) {
            throw const DriveFailure(
              DriveFailureCode.storage,
              'Sample truncated',
            );
          }
          if (end == expected.size && pending['finalSent'] != true) {
            pending['finalSent'] = true;
            await _save(state);
          }
          offset = await _api.uploadPart(
            session,
            expected.size,
            start: start,
            bytes: bytes,
          );
          if (offset != null && (offset <= start || offset > end)) {
            throw const DriveFailure(
              DriveFailureCode.network,
              'Upload offset needs recovery',
            );
          }
          if (action == .pause && offset != null) {
            return (file: null, offset: offset);
          }
        }

        final committed = await reconcile();
        if (committed != null) return completed(committed);
        throw const DriveFailure(
          DriveFailureCode.network,
          'Upload acknowledged but metadata unavailable',
        );
      } on DriveFailure catch (error) {
        if (error.code != DriveFailureCode.network &&
            error.status != 404 &&
            error.status != 410 &&
            error.status != 409 &&
            error.status != 412) {
          rethrow;
        }
        final committed = await reconcile();
        if (committed != null) return completed(committed);
        if (error.status == 412 || recovery == 3) rethrow;
        if (error.status == 404 || error.status == 410) {
          // A missing session does not disprove a delayed final PUT. Legacy
          // journals do not carry this marker and must also fail closed.
          if (pending['finalSent'] != false) throw _changed;
          pending.remove('session');
          resumedAt = 0;
          await _save(state);
        }
      }
    }
    throw StateError('Upload recovery exhausted');
  });

  Future<DriveFile> verify() => _exclusive((state) async {
    final parent = await _initialize(state);
    final sample = state['sample'] as Map<String, dynamic>?;
    final id = sample?['id'] as String?;
    final version = sample?['version'] as String?;
    if (id == null || version == null || sample?['pending'] != null) {
      throw const DriveFailure(
        DriveFailureCode.storage,
        'Complete an upload first',
      );
    }
    final file = await _api.metadata(id);
    if (file == null || file.version != version) throw _changed;
    _validateSample(file, parent);
    final destination = File(
      '${_directory.path}/verified-${_operationId()}.bin',
    );
    final downloaded = await _api.download(file, destination);
    await destination.delete();
    if (downloaded.sha256Hex != sample?['sha256']) {
      throw const DriveFailure(
        DriveFailureCode.integrity,
        'Download does not match the original sample',
      );
    }
    return file;
  });
}
