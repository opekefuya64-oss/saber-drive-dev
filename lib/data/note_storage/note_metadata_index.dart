import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';

part 'drive_catalog_index.dart';

typedef NoteLibrary = ({String account, String library});

enum NoteOutput { source, pdf }

typedef SyncKey = ({NoteLibrary library, String noteId, NoteOutput output});

class SyncClaim {
  new(
    this.key, {
    required this.version,
    required this.snapshot,
    required this.operationId,
    required this.lease,
    required this.attempts,
    required this.checkpoint,
  });

  final SyncKey key;
  final int version;
  final NoteSnapshot snapshot;
  final String operationId;
  final String lease;
  final int attempts;
  final Map<String, dynamic> checkpoint;
}

typedef RemoteNoteVersion = ({String id, String version, String? revision});

/// One connection per worker. Write transactions arbitrate across processes
/// and isolates. Network work takes place outside transactions.
class NoteMetadataIndex {
  new(File file) : _db = sqlite3.open(file.path) {
    try {
      _db.execute('PRAGMA busy_timeout = 1500');
      _db.execute('PRAGMA foreign_keys = ON');
      _db.execute('PRAGMA journal_mode = WAL');
      _db.execute('PRAGMA synchronous = FULL');
      _migrate();
    } catch (_) {
      _db.close();
      rethrow;
    }
  }

  static const _uuid = Uuid();
  static const debounce = Duration(seconds: 6);
  static const maxDebounce = Duration(seconds: 30);
  static const leaseTime = Duration(minutes: 2);
  final Database _db;

  void close() => _db.close();

  T _transaction<T>(T Function() action) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final result = action();
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _migrate() => _transaction(() {
    switch (_db.select('PRAGMA user_version').single.values.single as int) {
      case 0:
        _db.execute('''
          CREATE TABLE notes(
            account TEXT NOT NULL, library TEXT NOT NULL, id TEXT NOT NULL,
            path TEXT NOT NULL, store_id TEXT,
            local_version INTEGER NOT NULL DEFAULT 0,
            source_version INTEGER NOT NULL DEFAULT 0,
            pdf_version INTEGER NOT NULL DEFAULT 0,
            digest TEXT, snapshot TEXT,
            accessed_at INTEGER NOT NULL, modified_at INTEGER, synced_at INTEGER,
            PRIMARY KEY(account,library,id),
            UNIQUE(account,library,path), UNIQUE(account,library,store_id)
          );
          CREATE TABLE receipts(
            account TEXT NOT NULL, library TEXT NOT NULL,
            note_id TEXT NOT NULL, version INTEGER NOT NULL,
            digest TEXT NOT NULL, committed_at INTEGER NOT NULL,
            PRIMARY KEY(account,library,note_id,version),
            FOREIGN KEY(account,library,note_id) REFERENCES notes(account,library,id)
          );
          CREATE TABLE jobs(
            account TEXT NOT NULL, library TEXT NOT NULL, note_id TEXT NOT NULL,
            output TEXT NOT NULL CHECK(output IN ('source','pdf')),
            wanted INTEGER NOT NULL, wanted_snapshot TEXT NOT NULL,
            first_requested INTEGER NOT NULL, due INTEGER NOT NULL,
            active INTEGER, active_snapshot TEXT, operation TEXT,
            lease TEXT, lease_until INTEGER, attempts INTEGER NOT NULL DEFAULT 0,
            checkpoint TEXT, conflict INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(account,library,note_id,output),
            FOREIGN KEY(account,library,note_id) REFERENCES notes(account,library,id)
          );
          CREATE INDEX jobs_ready ON jobs(account,library,conflict,due);
          CREATE TABLE remote_files(
            account TEXT NOT NULL, library TEXT NOT NULL, note_id TEXT NOT NULL,
            output TEXT NOT NULL, file_id TEXT NOT NULL, version TEXT NOT NULL, revision TEXT,
            PRIMARY KEY(account,library,note_id,output),
            FOREIGN KEY(account,library,note_id) REFERENCES notes(account,library,id)
          );
          PRAGMA user_version = 1;
        ''');
        continue upgrade;
      upgrade:
      case 1:
        _db.execute('''
          ALTER TABLE notes ADD COLUMN keep_offline INTEGER NOT NULL DEFAULT 0;
          ALTER TABLE notes ADD COLUMN cloud_only INTEGER NOT NULL DEFAULT 0;
          ALTER TABLE jobs ADD COLUMN last_error TEXT;
          ALTER TABLE jobs ADD COLUMN delay_ms INTEGER NOT NULL DEFAULT 6000;
          ALTER TABLE remote_files ADD COLUMN path TEXT;
          ALTER TABLE remote_files ADD COLUMN verified TEXT;
          CREATE TABLE drive_folders(
            account TEXT NOT NULL, library TEXT NOT NULL,
            parent TEXT NOT NULL, name TEXT NOT NULL, role TEXT NOT NULL,
            file_id TEXT NOT NULL, confirmed INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(account,library,parent,name),
            UNIQUE(account, library, file_id)
          );
          PRAGMA user_version = 2;
        ''');
        continue catalog;
      catalog:
      case 2:
        _db.execute('''
          ALTER TABLE notes ADD COLUMN source_issue TEXT;
          ALTER TABLE notes ADD COLUMN pdf_issue TEXT;
          CREATE TABLE restores(
            account TEXT NOT NULL, library TEXT NOT NULL, note_id TEXT NOT NULL,
            store_id TEXT NOT NULL, ticket TEXT NOT NULL,
            state TEXT NOT NULL, lease_until INTEGER NOT NULL,
            last_error TEXT, PRIMARY KEY(account,library,note_id),
            FOREIGN KEY(account,library,note_id) REFERENCES notes(account,library,id)
          );
          PRAGMA user_version = 3;
        ''');
      case 3:
        return;
      default:
        throw StateError('Unsupported note index schema version');
    }
  });

  static List<Object?> _library(NoteLibrary library) => [
    library.account,
    library.library,
  ];

  static List<Object?> _key(SyncKey key) => [
    ..._library(key.library),
    key.noteId,
    key.output.name,
  ];

  static const _jobKey = 'account=? AND library=? AND note_id=? AND output=?';

  /// Preserve existing UUIDs for unadopted, local-only legacy notes too.
  /// Published groups are rebound by record(), which also updates the queue.
  void renameUnadopted(NoteLibrary library, String from, String to) =>
      _transaction(() {
        _db.execute(
          '''
          UPDATE notes SET path=? || substr(path,length(?)+1)
          WHERE account=? AND library=? AND instr(path,?)=1
          AND store_id IS NULL AND local_version=0 AND cloud_only=0
          AND source_version=0 AND pdf_version=0
        ''',
          [to, from, ..._library(library), '$from/'],
        );
      });

  void moveRegisteredPath(NoteLibrary library, String from, String to) =>
      _db.execute(
        'UPDATE notes SET path=? WHERE account=? AND library=? AND path=? '
        'AND store_id IS NULL AND local_version=0 AND cloud_only=0 '
        'AND source_version=0 AND pdf_version=0',
        [to, ..._library(library), from],
      );

  /// Explicitly released local identities remain as historical receipts.
  /// A tombstone is not a legal note path. Reusing the original name must
  /// never reuse the old ID or turn an old completion into a new save.
  void retireLocalPath(
    NoteLibrary local,
    String path,
    String? storeId, {
    NoteLibrary? owner,
  }) => _transaction(() {
    final row = noteAt(local, path);
    if (row != null) {
      if ((row['store_id'] != null && row['store_id'] != storeId) ||
          row['source_version'] != 0 ||
          row['pdf_version'] != 0 ||
          row['cloud_only'] != 0) {
        throw StateError('Cannot release a different note');
      }
      final args = [..._library(local), row['id']];
      _db.execute(
        "UPDATE notes SET path='retired:' || id WHERE account=? AND library=? AND id=?",
        args,
      );
      _db.execute(
        'DELETE FROM jobs WHERE account=? AND library=? AND note_id=?',
        args,
      );
    }
    // Stop the owner's outstanding transfers without changing any cloud
    // receipt. No remote delete or conversion to a virtual note occurs.
    if (owner == null || storeId == null) return;
    final cloud = noteAt(owner, path);
    if (cloud == null || cloud['store_id'] != storeId) return;
    final args = [..._library(owner), cloud['id']];
    _db.execute(
      "UPDATE notes SET source_issue='local_removed' WHERE account=? AND library=? AND id=?",
      args,
    );
    _db.execute(
      "UPDATE jobs SET conflict=1,last_error='local_removed',lease=NULL,lease_until=NULL "
      'WHERE account=? AND library=? AND note_id=?',
      args,
    );
  });

  String registerPath(NoteLibrary library, String path, int now) =>
      _transaction(() => _registerPath(library, path, now));

  String _registerPath(NoteLibrary library, String path, int now) {
    final key = _library(library);
    _db.execute(
      '''
      INSERT INTO notes(account,library,id,path,accessed_at) VALUES(?,?,?,?,?)
      ON CONFLICT(account,library,path) DO NOTHING
      ''',
      [...key, _uuid.v4(), path, now],
    );
    return _db.select(
          'SELECT id FROM notes WHERE account=? AND library=? AND path=?',
          [...key, path],
        ).single['id']
        as String;
  }

  Row? readNote(NoteLibrary library, String id) => _db.select(
    'SELECT * FROM notes WHERE account=? AND library=? AND id=?',
    [..._library(library), id],
  ).singleOrNull;

  Row? noteAt(NoteLibrary library, String path) => _db.select(
    'SELECT * FROM notes WHERE account=? AND library=? AND path=?',
    [..._library(library), path],
  ).singleOrNull;

  List<Row> notes(NoteLibrary library) => _db.select(
    "SELECT * FROM notes WHERE account=? AND library=? AND path NOT LIKE 'retired:%' ORDER BY path",
    _library(library),
  );

  List<Row> queue(NoteLibrary library) => _db.select(
    'SELECT note_id,output,wanted,active,due,lease_until,attempts,conflict,last_error '
    'FROM jobs WHERE account=? AND library=? ORDER BY due',
    _library(library),
  );

  Row? folder(NoteLibrary library, String parent, String name) => _db.select(
    'SELECT * FROM drive_folders WHERE account=? AND library=? AND parent=? AND name=?',
    [..._library(library), parent, name],
  ).singleOrNull;

  /// Persist a generated id before POST. A racing process must use the
  /// winner's reservation, even if Drive list does not yet show the folder.
  String reserveFolder(
    NoteLibrary library,
    String parent,
    String name,
    String role,
    String id,
  ) => _transaction(() {
    _db.execute(
      '''
      INSERT INTO drive_folders(account,library,parent,name,role,file_id)
      VALUES(?,?,?,?,?,?) ON CONFLICT(account,library,parent,name) DO NOTHING
    ''',
      [..._library(library), parent, name, role, id],
    );
    final saved = folder(library, parent, name)!;
    if (saved['role'] != role) throw StateError('Folder role mismatch');
    return saved['file_id'] as String;
  });

  void confirmFolder(NoteLibrary library, String id) => _db.execute(
    'UPDATE drive_folders SET confirmed=1 WHERE account=? AND library=? AND file_id=?',
    [..._library(library), id],
  );

  Map<String, dynamic>? verified(SyncKey key) {
    final json =
        _db
                .select(
                  'SELECT verified FROM remote_files WHERE $_jobKey',
                  _key(key),
                )
                .singleOrNull?['verified']
            as String?;
    return json == null ? null : jsonDecode(json) as Map<String, dynamic>;
  }

  int? versionForStore(NoteLibrary library, String storeId) =>
      _db.select(
            'SELECT local_version FROM notes WHERE account=? AND library=? AND store_id=?',
            [..._library(library), storeId],
          ).singleOrNull?['local_version']
          as int?;

  /// The caller supplies a published snapshot. Updating the index and the
  /// outbox together makes an interrupted metadata commit replayable.
  String record(
    NoteLibrary library,
    NoteSnapshot snapshot, {
    required int now,
    bool enqueueSource = false,
    bool enqueueReadingCopy = false,
    Duration delay = debounce,
  }) => _transaction(() {
    final libraryKey = _library(library);
    final byStore = _db.select(
      'SELECT * FROM notes WHERE account=? AND library=? AND store_id=?',
      [...libraryKey, snapshot.noteId],
    ).singleOrNull;
    final id =
        byStore?['id'] as String? ?? _registerPath(library, snapshot.path, now);
    final current = byStore ?? readNote(library, id)!;
    if ((current['path'] as String).startsWith('retired:') ||
        current['source_issue'] == 'local_removed')
      return id;
    if (current['cloud_only'] == 1 ||
        (current['store_id'] != null &&
            current['store_id'] != snapshot.noteId)) {
      throw StateError('This path already belongs to a different note');
    }
    final previous = current['local_version'] as int;
    if (previous > snapshot.version) return id;
    if (previous == snapshot.version && current['digest'] != snapshot.digest) {
      throw StateError('Two different snapshots claim the same version');
    }
    final encoded = jsonEncode(snapshot.toJson());
    _db.execute(
      '''
      UPDATE notes SET path=?,store_id=?,local_version=?,digest=?,snapshot=?,
        accessed_at=?,modified_at=? WHERE account=? AND library=? AND id=?
      ''',
      [
        snapshot.path,
        snapshot.noteId,
        snapshot.version,
        snapshot.digest,
        encoded,
        if (previous == snapshot.version) current['accessed_at'] else now,
        snapshot.committedAt,
        ...libraryKey,
        id,
      ],
    );
    _db.execute(
      '''
      INSERT OR IGNORE INTO receipts(account,library,note_id,version,digest,committed_at)
      VALUES(?,?,?,?,?,?)
      ''',
      [
        ...libraryKey,
        id,
        snapshot.version,
        snapshot.digest,
        snapshot.committedAt,
      ],
    );
    final moved = current['path'] != snapshot.path;
    if (enqueueSource &&
        ((current['source_version'] as int) < snapshot.version || moved)) {
      _enqueue(
        (library: library, noteId: id, output: .source),
        snapshot,
        encoded,
        now,
        delay,
      );
    }
    if (enqueueReadingCopy &&
        ((current['pdf_version'] as int) < snapshot.version || moved)) {
      _enqueue(
        (library: library, noteId: id, output: .pdf),
        snapshot,
        encoded,
        now,
        delay,
      );
    }
    return id;
  });

  void enqueuePdf(
    NoteLibrary library,
    String id,
    NoteSnapshot snapshot,
    int now,
  ) => _transaction(
    () => _enqueue(
      (library: library, noteId: id, output: .pdf),
      snapshot,
      jsonEncode(snapshot.toJson()),
      now,
      debounce,
    ),
  );

  void _enqueue(
    SyncKey key,
    NoteSnapshot snapshot,
    String encoded,
    int now,
    Duration delay,
  ) {
    final delayMs = delay.inMilliseconds;
    final maximum = max(maxDebounce.inMilliseconds, delayMs * 3);
    const corrected =
        "jobs.last_error='local_format' AND jobs.active IS NULL "
        'AND jobs.lease IS NULL AND excluded.wanted>jobs.wanted';
    _db.execute(
      '''
      INSERT INTO jobs(account,library,note_id,output,wanted,wanted_snapshot,first_requested,due,delay_ms)
      VALUES(?,?,?,?,?,?,?,?,?)
      ON CONFLICT(account,library,note_id,output) DO UPDATE SET
        wanted=excluded.wanted,wanted_snapshot=excluded.wanted_snapshot,
        conflict=CASE WHEN $corrected THEN 0 ELSE jobs.conflict END,
        last_error=CASE WHEN $corrected THEN NULL ELSE jobs.last_error END,
        delay_ms=excluded.delay_ms,
        first_requested=CASE WHEN jobs.active_snapshot=jobs.wanted_snapshot OR ($corrected)
          THEN excluded.first_requested ELSE jobs.first_requested END,
        due=CASE WHEN $corrected THEN excluded.due
          WHEN jobs.active IS NOT NULL THEN jobs.due
          ELSE MIN(excluded.due,jobs.first_requested+?) END
      WHERE excluded.wanted>jobs.wanted OR
        (excluded.wanted=jobs.wanted AND excluded.wanted_snapshot<>jobs.wanted_snapshot)
      ''',
      [
        ..._key(key),
        snapshot.version,
        encoded,
        now,
        now + delayMs,
        delayMs,
        maximum,
      ],
    );
  }

  void requestNow(NoteLibrary library, String noteId, int now) => _db.execute(
    '''
    UPDATE jobs SET due=MIN(due,?),delay_ms=0
    WHERE account=? AND library=? AND note_id=? AND attempts=0
    ''',
    [now, ..._library(library), noteId],
  );

  /// A manual retry can follow new authorization or additional storage.
  /// Do not override a server backoff, integrity error or uncertain commit.
  void requestLibraryNow(NoteLibrary library, int now) => _db.execute(
    '''
    UPDATE jobs SET due=MIN(due,?),delay_ms=0
    WHERE account=? AND library=? AND conflict=0 AND
      (attempts=0 OR last_error IN ('authorization','storage','interrupted'))
    ''',
    [now, ..._library(library)],
  );

  void setPinned(
    NoteLibrary library,
    String id, {
    required bool pinned,
  }) => _db.execute(
    'UPDATE notes SET keep_offline=? WHERE account=? AND library=? AND id=?',
    [if (pinned) 1 else 0, ..._library(library), id],
  );

  void touch(NoteLibrary library, String id, int now) => _db.execute(
    'UPDATE notes SET accessed_at=MAX(accessed_at,?) WHERE account=? AND library=? AND id=?',
    [now, ..._library(library), id],
  );

  int? nextWake(
    NoteLibrary library, {
    NoteOutput? output,
    bool foreground = true,
  }) =>
      _db
              .select(
                '''
    SELECT MIN(MAX(due,COALESCE((
      SELECT MAX(b.lease_until) FROM jobs b
      WHERE b.account=j.account AND b.library=j.library
    ),0))) AS due
    FROM jobs j WHERE account=? AND library=? AND conflict=0 AND (? IS NULL OR output=?)
    AND (? OR last_error IS NOT 'foreground')
    ''',
                [
                  ..._library(library),
                  output?.name,
                  output?.name,
                  if (foreground) 1 else 0,
                ],
              )
              .single['due']
          as int?;

  static bool isUnsentDraft(Map<String, dynamic> state) =>
      state['draft'] == true &&
      state.keys.every(const {'id', 'parent', 'draft'}.contains);

  /// Block this malformed local version. No session, prepared file, or
  /// remote mutation may be discarded. Only a later commit may try again.
  bool rejectInvalidDraft(SyncClaim claim, int now) => _transaction(() {
    final job = _leased(claim, now);
    if (job == null) return false;
    final state = jsonDecode(
      job['checkpoint'] as String? ?? '{}',
    ) as Map<String, dynamic>;
    if (!isUnsentDraft(state)) return false;
    state.remove('parent');
    // A newer save may have arrived during the attachment check itself.
    // Preserve an allocated id and the newer version's debounce in that case.
    _db.execute(
      '''
      UPDATE jobs SET conflict=(wanted=active),
        last_error=CASE WHEN wanted=active THEN 'local_format' ELSE NULL END,
        active=NULL,active_snapshot=NULL,operation=NULL,lease=NULL,
        lease_until=NULL,attempts=0,checkpoint=?,due=first_requested+delay_ms
      WHERE $_jobKey
      ''',
      [jsonEncode(state), ..._key(claim.key)],
    );
    return true;
  });

  /// Only the publisher can declare an unsent draft. A live/expired lease,
  /// a legacy checkpoint or any unknown field keeps its original operation.
  /// The caller holds BEGIN IMMEDIATE across selection and reassignment.
  bool _releaseSupersededDraft(Row job) {
    if (job['lease'] != null ||
        job['active'] == null ||
        job['active_snapshot'] == job['wanted_snapshot'] ||
        (job['last_error'] != 'network' && job['last_error'] != 'foreground')) {
      return false;
    }
    final state = jsonDecode(
      job['checkpoint'] as String? ?? '{}',
    ) as Map<String, dynamic>;
    if (!isUnsentDraft(state)) return false;
    // Carry forward the preallocated ID. The new snapshot may have moved,
    // so the publisher must resolve its parent and validate the base again.
    state.remove('parent');
    _db.execute(
      '''
      UPDATE jobs SET active=NULL,active_snapshot=NULL,operation=NULL,
        checkpoint=?,due=MAX(due,first_requested+delay_ms)
      WHERE $_jobKey
      ''',
      [
        jsonEncode(state),
        job['account'],
        job['library'],
        job['note_id'],
        job['output'],
      ],
    );
    return true;
  }

  SyncClaim? claim(
    NoteLibrary library,
    int now, {
    NoteOutput? output,
    bool foreground = true,
  }) => _transaction(() {
    Row? ready() => _db
        .select(
          '''
      SELECT * FROM jobs j WHERE account=? AND library=? AND conflict=0 AND due<=?
      AND (? IS NULL OR output=?)
      AND (? OR last_error IS NOT 'foreground')
      AND NOT EXISTS (SELECT 1 FROM jobs b WHERE b.account=j.account
          AND b.library=j.library AND b.lease_until>?)
      ORDER BY due,note_id,output DESC LIMIT 1
      ''',
          [
            ..._library(library),
            now,
            output?.name,
            output?.name,
            if (foreground) 1 else 0,
            now,
          ],
        )
        .singleOrNull;
    var row = ready();
    // A newer edit may still be debouncing. Re-select so it cannot
    // hold back another eligible note or output.
    while (row != null && _releaseSupersededDraft(row)) {
      row = ready();
    }
    if (row == null) return null;
    final key = (
      library: library,
      noteId: row['note_id'] as String,
      output: NoteOutput.values.byName(row['output'] as String),
    );
    final snapshot =
        row['active_snapshot'] as String? ?? row['wanted_snapshot'] as String;
    final version = row['active'] as int? ?? row['wanted'] as int;
    final operation = row['operation'] as String? ?? _uuid.v4();
    final lease = _uuid.v4();
    _db.execute(
      '''
      UPDATE jobs SET active=?,active_snapshot=?,operation=?,lease=?,lease_until=?
      WHERE $_jobKey
      ''',
      [
        version,
        snapshot,
        operation,
        lease,
        now + leaseTime.inMilliseconds,
        ..._key(key),
      ],
    );
    return SyncClaim(
      key,
      version: version,
      snapshot: NoteSnapshot.fromJson(
        jsonDecode(snapshot) as Map<String, dynamic>,
      ),
      operationId: operation,
      lease: lease,
      attempts: row['attempts'] as int,
      checkpoint: jsonDecode(
        row['checkpoint'] as String? ?? '{}',
      ) as Map<String, dynamic>,
    );
  });

  bool checkpoint(SyncClaim claim, Map<String, dynamic> fields, int now) {
    _db.execute(
      '''
      UPDATE jobs SET checkpoint=?,lease_until=?
      WHERE $_jobKey AND lease=? AND active=? AND lease_until>?
      ''',
      [
        jsonEncode(fields),
        now + leaseTime.inMilliseconds,
        ..._key(claim.key),
        claim.lease,
        claim.version,
        now,
      ],
    );
    return _db.updatedRows == 1;
  }

  RemoteNoteVersion? remote(SyncKey key) {
    final row = _db
        .select('SELECT * FROM remote_files WHERE $_jobKey', _key(key))
        .singleOrNull;
    return row == null
        ? null
        : (
            id: row['file_id'] as String,
            version: row['version'] as String,
            revision: row['revision'] as String?,
          );
  }

  bool finish(SyncClaim claim, RemoteNoteVersion remote, int now) =>
      _transaction(() {
        final current = _leased(claim, now);
        if (current == null) return false;
        final key = claim.key;
        final column = key.output == .source ? 'source_version' : 'pdf_version';
        _db.execute(
          '''
      UPDATE notes SET $column=MAX($column,?),synced_at=?
      WHERE account=? AND library=? AND id=?
      ''',
          [claim.version, now, ..._library(key.library), key.noteId],
        );
        _db.execute(
          '''
      INSERT INTO remote_files(account,library,note_id,output,file_id,version,revision,path,verified)
      VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(account,library,note_id,output) DO UPDATE SET
        file_id=excluded.file_id,version=excluded.version,revision=excluded.revision,
        path=excluded.path, verified=excluded.verified
      ''',
          [
            ..._key(key),
            remote.id,
            remote.version,
            remote.revision,
            claim.snapshot.path,
            _verifiedCheckpoint(current),
          ],
        );
        if (current['wanted_snapshot'] == current['active_snapshot']) {
          _db.execute('DELETE FROM jobs WHERE $_jobKey', _key(key));
        } else {
          _db.execute(
            '''
        UPDATE jobs SET active=NULL,active_snapshot=NULL,operation=NULL,lease=NULL,
          lease_until=NULL,checkpoint=NULL,attempts=0,last_error=NULL,
          due=MAX(?,first_requested+delay_ms) WHERE $_jobKey
        ''',
            [now, ..._key(key)],
          );
        }
        return true;
      });

  String? _verifiedCheckpoint(Row row) {
    final state = jsonDecode(row['checkpoint'] as String? ?? '{}') as Map;
    return state['verified'] == null ? null : jsonEncode(state['verified']);
  }

  /// Keep this operation's ID, snapshot and checkpoint. Only the current
  /// lease can yield the job. Surface loss consumes no network retry.
  bool deferUntilForeground(SyncClaim claim, int now) {
    _db.execute(
      '''
      UPDATE jobs SET lease=NULL,lease_until=NULL,last_error='foreground'
      WHERE $_jobKey AND lease=? AND active=? AND lease_until>?
      ''',
      [..._key(claim.key), claim.lease, claim.version, now],
    );
    return _db.updatedRows == 1;
  }

  bool fail(
    SyncClaim claim,
    int now, {
    bool conflict = false,
    String? error,
    Duration? retryAfter,
  }) => _transaction(() {
    if (_leased(claim, now) == null) return false;
    final wait = min(6 * 60 * 60, 2 << min(claim.attempts, 14));
    final waitMs = max(wait * 1000, retryAfter?.inMilliseconds ?? 0);
    _db.execute(
      '''
      UPDATE jobs SET lease=NULL,lease_until=NULL,attempts=attempts+1,due=?,conflict=?,last_error=?
      WHERE $_jobKey
      ''',
      [now + waitMs, if (conflict) 1 else 0, error, ..._key(claim.key)],
    );
    return true;
  });

  Row? _leased(SyncClaim claim, int now) => _db
      .select(
        '''
    SELECT * FROM jobs WHERE $_jobKey AND lease=? AND active=? AND lease_until>?
    ''',
        [..._key(claim.key), claim.lease, claim.version, now],
      )
      .singleOrNull;
}
