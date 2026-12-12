part of 'note_metadata_index.dart';

typedef CatalogItem = ({
  String id,
  String path,
  Map<String, dynamic> source,
  Map<String, dynamic>? pdf,
});
typedef RestoreTicket = ({
  NoteLibrary library,
  String id,
  String ticket,
  String storeId,
});

class RestoreInProgress implements Exception {
  const new();
}

extension DriveCatalogIndex on NoteMetadataIndex {
  static List<Object?> _scope(NoteLibrary library) =>
      NoteMetadataIndex._library(library);
  static const _row = 'account=? AND library=? AND note_id=?';

  /// Accept a complete enumeration in one SQLite transaction. A missing or
  /// externally changed object is never interpreted as a local delete.
  void reconcileCatalog(
    NoteLibrary library,
    List<CatalogItem> items,
    int now,
  ) => _transaction(() {
    final seen = <String>{};
    for (final item in items) {
      if (!seen.add(item.id)) throw const FormatException('Duplicate cloud ID');
      final row = readNote(library, item.id);
      if (row == null) {
        if (noteAt(library, item.path) != null) {
          throw const FormatException('Path belongs to another note');
        }
        _db.execute(
          '''
          INSERT INTO notes(account,library,id,path,accessed_at,source_version,
            pdf_version,cloud_only,digest)
          VALUES(?,?,?,?,?,?,?,1,?)
        ''',
          [
            ..._scope(library),
            item.id,
            item.path,
            now,
            item.source['noteVersion'],
            item.pdf?['noteVersion'] ?? 0,
            item.source['group'],
          ],
        );
        _bindRemote(library, item.id, .source, item.source);
        if (item.pdf != null) _bindRemote(library, item.id, .pdf, item.pdf!);
        continue;
      }
      final inUse = _busy(library, item.id);
      if (inUse) continue;
      for (final output in NoteOutput.values) {
        final old = verified((
          library: library,
          noteId: item.id,
          output: output,
        ));
        final found = output == .source ? item.source : item.pdf;
        final isVirtual = row['cloud_only'] == 1;
        final canAdvance =
            isVirtual &&
            found != null &&
            row['path'] == item.path &&
            (old == null ||
                (old['id'] == found['id'] &&
                    old['parent'] == found['parent'] &&
                    old['operation'] != found['operation'] &&
                    (old['noteVersion'] as int) <
                        (found['noteVersion'] as int)));
        if (canAdvance) {
          _bindRemote(library, item.id, output, found);
          final version = output == .source ? 'source_version' : 'pdf_version';
          _db.execute(
            'UPDATE notes SET $version=?,${output.name}_issue=NULL,'
            'digest=COALESCE(?,digest) WHERE account=? AND library=? AND id=?',
            [
              found['noteVersion'],
              if (output == .source) found['group'] else null,
              ..._scope(library),
              item.id,
            ],
          );
          continue;
        }
        final changed = old == null
            ? found != null
            : found == null || old.keys.any((key) => old[key] != found[key]);
        _flag(
          library,
          item.id,
          output,
          changed ? (found == null ? 'missing' : 'changed') : null,
        );
      }
    }
    for (final row in notes(library)) {
      final id = row['id'] as String;
      if (!seen.contains(id) &&
          (row['source_version'] as int) > 0 &&
          !_busy(library, id)) {
        _flag(library, id, .source, 'missing');
      }
    }
  });

  bool _busy(NoteLibrary library, String id) {
    final args = [..._scope(library), id];
    return _db
            .select('SELECT 1 FROM jobs WHERE $_row LIMIT 1', args)
            .isNotEmpty ||
        _db
            .select(
              "SELECT 1 FROM restores WHERE $_row AND state IN ('downloading','installing')",
              args,
            )
            .isNotEmpty;
  }

  void _flag(NoteLibrary library, String id, NoteOutput output, String? issue) {
    _db.execute(
      'UPDATE notes SET ${output.name}_issue=? WHERE account=? AND library=? AND id=?',
      [issue, ..._scope(library), id],
    );
  }

  void _bindRemote(
    NoteLibrary library,
    String id,
    NoteOutput output,
    Map<String, dynamic> file,
  ) {
    _db.execute(
      '''
      INSERT INTO remote_files(account,library,note_id,output,file_id,version,revision,path,verified)
      VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(account,library,note_id,output) DO UPDATE SET
        file_id=excluded.file_id,version=excluded.version,revision=excluded.revision,
        path=excluded.path,verified=excluded.verified
    ''',
      [
        ..._scope(library),
        id,
        output.name,
        file['id'],
        file['version'],
        file['revision'],
        file['path'],
        jsonEncode(file),
      ],
    );
  }

  List<Row> restores(NoteLibrary library) => _db.select(
    'SELECT * FROM restores WHERE account=? AND library=?',
    _scope(library),
  );

  RestoreTicket beginRestore(NoteLibrary library, String id, int now) =>
      _transaction(() {
        final note = readNote(library, id);
        if (note == null ||
            note['cloud_only'] != 1 ||
            note['source_issue'] != null ||
            note['local_version'] != 0 ||
            (note['source_version'] as int) < 1) {
          throw const FormatException('Note is not available for restore');
        }
        final previous = _db.select('SELECT * FROM restores WHERE $_row', [
          ..._scope(library),
          id,
        ]).singleOrNull;
        if (previous != null && (previous['lease_until'] as int) > now) {
          throw const RestoreInProgress();
        }
        final storeId =
            previous?['store_id'] as String? ?? NoteMetadataIndex._uuid.v4();
        final ticket = NoteMetadataIndex._uuid.v4();
        _db.execute(
          '''
      INSERT INTO restores(account,library,note_id,store_id,ticket,state,lease_until)
      VALUES(?,?,?,?,?,'downloading',?)
      ON CONFLICT(account,library,note_id) DO UPDATE SET ticket=excluded.ticket,
        state='downloading',lease_until=excluded.lease_until,last_error=NULL
    ''',
          [
            ..._scope(library),
            id,
            storeId,
            ticket,
            now + NoteMetadataIndex.leaseTime.inMilliseconds,
          ],
        );
        return (library: library, id: id, storeId: storeId, ticket: ticket);
      });

  void renewRestore(RestoreTicket ticket, int now, {bool installing = false}) {
    _db.execute(
      '''
      UPDATE restores SET lease_until=?, state=? WHERE $_row AND ticket=? AND lease_until>?
    ''',
      [
        now + NoteMetadataIndex.leaseTime.inMilliseconds,
        if (installing) 'installing' else 'downloading',
        ..._scope(ticket.library),
        ticket.id,
        ticket.ticket,
        now,
      ],
    );
    if (_db.updatedRows != 1) throw const RestoreInProgress();
  }

  void suspendRestore(RestoreTicket ticket, String error) {
    _db.execute(
      "UPDATE restores SET lease_until=0,state='paused',last_error=? WHERE $_row AND ticket=?",
      [error, ..._scope(ticket.library), ticket.id, ticket.ticket],
    );
  }

  /// A receipt is committed only after the grouped file journal has a
  /// verified head. Also works if a restart found an installed group.
  void finishRestore(RestoreTicket ticket, NoteSnapshot snapshot, int now) =>
      _transaction(() {
        final scope = _scope(ticket.library);
        final note = readNote(ticket.library, ticket.id);
        if (note == null ||
            note['path'] != snapshot.path ||
            note['cloud_only'] != 1 ||
            note['source_issue'] != null ||
            note['source_version'] != snapshot.version ||
            note['digest'] != snapshot.digest ||
            snapshot.noteId != ticket.storeId) {
          throw const FormatException(
            'Restored group does not match the catalog',
          );
        }
        _db.execute(
          'DELETE FROM restores WHERE $_row AND ticket=? AND store_id=?',
          [...scope, ticket.id, ticket.ticket, ticket.storeId],
        );
        if (_db.updatedRows != 1) throw const RestoreInProgress();
        _db.execute(
          '''
        UPDATE notes SET store_id=?,local_version=?,snapshot=?,cloud_only=0,
          accessed_at=?,modified_at=? WHERE account=? AND library=? AND id=?
      ''',
          [
            snapshot.noteId,
            snapshot.version,
            jsonEncode(snapshot.toJson()),
            now,
            snapshot.committedAt,
            ...scope,
            ticket.id,
          ],
        );
        _db.execute(
          '''
        INSERT INTO receipts(account,library,note_id,version,digest,committed_at)
        VALUES(?,?,?,?,?,?)
      ''',
          [
            ...scope,
            ticket.id,
            snapshot.version,
            snapshot.digest,
            snapshot.committedAt,
          ],
        );
      });
}
