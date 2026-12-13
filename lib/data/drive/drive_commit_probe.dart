part of 'drive_lab.dart';

/// Two independent resumable sessions. These observations apply only to this
/// run, not to future requests or to other Drive implementations.
class DriveCommitObservation {
  const new(this.base, this.first, this.last, this.rejection);

  final DriveFile base, first, last;
  final int? rejection;
  bool get sawStrongTag => base.etag != null;
  bool get bothPublished => rejection == null;
  bool get observedPreconditionFailure => sawStrongTag && rejection == 412;
}

extension DriveCommitProbe on DriveLab {
  /// This destructive interleaving is restricted to a new synthetic object.
  /// Never accepts a path, file ID, stored upload URI or a real note as input.
  /// No pending operation is resumed after an ambiguous response.
  Future<DriveCommitObservation> checkTwoSessions(DriveApi peer) => _exclusive((
    state,
  ) async {
    final wrapper = await _folder(
      state,
      'wrapper',
      'root',
      DriveLab._folders.wrapper,
    );
    final parent = await _folder(state, 'checks', wrapper, 'Commit checks');
    final id = await _api.reserveId();
    if (await _api.metadata(id) != null) throw DriveLab._changed;
    final seed = DriveLab._operationId();
    final a = DriveLab._operationId();
    final b = DriveLab._operationId();
    final name = 'saber-check-$seed.bin';
    const role = 'commitCheck';
    final content = {
      for (final operation in [seed, a, b])
        operation: utf8.encode('Saber synthetic commit check $operation'),
    };

    Future<DriveFile> read(DriveApi client, String operation) async {
      final file = await client.metadata(id);
      final bytes = content[operation]!;
      final expected = DriveFingerprint(
        bytes.length,
        sha256.convert(bytes).toString(),
        md5.convert(bytes).toString(),
      );
      if (file == null ||
          file.trashed ||
          file.id != id ||
          file.parents.length != 1 ||
          file.parents.single != parent ||
          file.name != name ||
          file.mimeType != 'application/octet-stream' ||
          file.properties['saberPhase1'] != role ||
          file.properties['saberOperation'] != operation ||
          !expected.matches(file)) {
        throw DriveLab._changed;
      }
      return file;
    }

    void unchanged(DriveFile before, DriveFile after) {
      if (before.version != after.version ||
          before.revision != after.revision ||
          before.etag != after.etag) {
        throw DriveLab._changed;
      }
    }

    void nextVersion(DriveFile before, DriveFile after) {
      final from = int.tryParse(before.version);
      final to = int.tryParse(after.version);
      if (from == null || to == null || to != from + 1) {
        throw DriveLab._changed;
      }
    }

    Future<Uri> start(DriveApi client, String operation, [DriveFile? base]) =>
        client.startUpload(
          id: id,
          parent: parent,
          name: name,
          operationId: operation,
          size: content[operation]!.length,
          role: role,
          previous: base,
        );

    Future<void> finish(DriveApi client, Uri session, String operation) async {
      final bytes = content[operation]!;
      final offset = await client.uploadPart(
        session,
        bytes.length,
        bytes: bytes,
      );
      if (offset != null) {
        throw const DriveFailure(
          DriveFailureCode.protocol,
          'Incomplete commit check',
        );
      }
    }

    await finish(_api, await start(_api, seed), seed);
    final base = await read(_api, seed);
    final peerBase = await read(peer, seed);
    unchanged(base, peerBase);
    // Use the normal PATCH If-Match behavior. Both sessions open before A
    // publishes, and B's last preflight GET also observes the initial file.
    final sessionA = await start(_api, a, base);
    final sessionB = await start(peer, b, peerBase);
    if (sessionA == sessionB) throw DriveLab._changed;
    unchanged(base, await read(peer, seed));
    await finish(_api, sessionA, a);
    final first = await read(_api, a);
    nextVersion(base, first);
    // Only proceed over this run's own A bytes. Never continue if an
    // unrelated edit, deletion, move or unrelated writer is visible.
    unchanged(first, await read(peer, a));
    int? rejected;
    try {
      await finish(peer, sessionB, b);
    } on DriveFailure catch (error) {
      if (error.code != DriveFailureCode.conflict || error.status == null)
        rethrow;
      rejected = error.status;
    }
    final last = await read(_api, rejected == null ? b : a);
    if (rejected == null) {
      nextVersion(first, last);
    } else {
      unchanged(first, last);
    }
    return DriveCommitObservation(base, first, last, rejected);
  });
}
