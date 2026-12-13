import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_lab.dart';

void main() {
  late Directory directory;
  late _DriveServer server;
  late DriveLab lab;

  DriveLab client(String account) => DriveLab(
    directory: directory,
    accountId: account,
    api: DriveApi(MockClient(server.handle), ({rejectedToken}) async {
      if (rejectedToken != null) server.refreshes++;
      return rejectedToken != null || server.refreshes > 0
          ? '$account-new'
          : account;
    }, pause: (_) async {}),
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('saber-drive-test-');
    server = _DriveServer();
    lab = client('first');
  });

  tearDown(() => directory.delete(recursive: true));

  test('repeated initialization and restart reuse the four folders', () async {
    final source = await lab.initialize();
    expect(await lab.initialize(), source);
    expect(await client('first').initialize(), source);
    expect(server.files, hasLength(4));
    expect(
      server.files.values.map((f) => f.name),
      unorderedEquals([
        'Saber Drive Dev Tests',
        'Saber_Notes',
        'Source',
        'PDF',
      ]),
    );
  });

  test('folder commit with lost response is idempotent', () async {
    server.loseFolderResponse = true;
    await lab.initialize();
    expect(server.files, hasLength(4));
    expect(server.reserved, 4);
  });

  test(
    'initial upload, repeated create and updates preserve file identity',
    () async {
      final first = await lab.upload(update: false);
      expect((await lab.upload(update: false)).version, first.version);
      final second = await lab.upload(update: true);
      final third = await lab.upload(update: true);
      expect([second.id, third.id], everyElement(first.id));
      expect([first.version, second.version, third.version], ['1', '2', '3']);
      expect(first.sha256Checksum, isNot(second.sha256Checksum));
      expect((await lab.verify()).sha256Checksum, third.sha256Checksum);
      expect(server.files, hasLength(5));
    },
  );

  test(
    'upload final response lost is reconciled by operation and digest',
    () async {
      server.loseCommitResponse = true;
      final uploaded = await lab.upload(update: false);
      expect(uploaded.version, '1');
      expect(server.commits, 1);
      expect((await lab.verify()).id, uploaded.id);
    },
  );

  test(
    'restart after lost chunk acknowledgement queries and resumes',
    () async {
      server.goOfflineAfterChunk = true;
      await expectLater(
        lab.upload(update: false),
        throwsA(
          isA<DriveFailure>().having(
            (e) => e.code,
            'code',
            DriveFailureCode.network,
          ),
        ),
      );
      server.offline = false;
      final uploaded = await client('first').upload(update: false);
      expect(server.offsets, [0, 1024 * 1024, 2 * 1024 * 1024]);
      expect(server.statusQueries, greaterThanOrEqualTo(1));
      expect(server.sessions, hasLength(1));
      expect((await lab.verify()).sha256Checksum, uploaded.sha256Checksum);
    },
  );

  test(
    'expired resumable session restarts with the reserved identity',
    () async {
      server.expireAfterChunk = true;
      final file = await lab.upload(update: false);
      expect(server.sessions.values.map((s) => s.id), everyElement(file.id));
      expect(server.sessions, hasLength(2));
      expect(server.reserved, 5);
      expect(server.commits, 1);
    },
  );

  test('download corruption fails and removes partial files', () async {
    await lab.upload(update: false);
    server.corruptDownload = true;
    await expectLater(
      lab.verify(),
      throwsA(
        isA<DriveFailure>().having(
          (e) => e.code,
          'code',
          DriveFailureCode.integrity,
        ),
      ),
    );
    expect(
      await directory.list(recursive: true).map((e) => e.path).toList(),
      everyElement(isNot(contains('.drive-download-'))),
    );
  });

  test(
    'manual pause only updates an existing sample and persists across restart',
    () async {
      await expectLater(lab.pauseSampleUpdate(), throwsA(isA<DriveFailure>()));
      await expectLater(lab.resumeSampleUpdate(), throwsA(isA<DriveFailure>()));
      expect(server.files, isEmpty);
      final first = await lab.upload(update: false);
      final pause = await lab.pauseSampleUpdate();
      expect(pause.received, 1024 * 1024);
      expect(pause.total, first.size);
      expect(server.commits, 1);
      expect(server.sessions, hasLength(2));
      await expectLater(lab.pauseSampleUpdate(), throwsA(isA<DriveFailure>()));
      await expectLater(
        client('second').resumeSampleUpdate(),
        throwsA(isA<DriveFailure>()),
      );
      expect(server.reserved, 5);
      server.offline = true;
      await expectLater(
        client('first').resumeSampleUpdate(),
        throwsA(isA<DriveFailure>()),
      );
      server.offline = false;
      final after = await client('first').resumeSampleUpdate();
      expect(after.file.id, first.id);
      expect(after.file.version, '2');
      expect(after.resumedAt, pause.received);
      expect(server.statusQueries, 1);
      expect(server.sessions, hasLength(2));
      expect(server.commits, 2);
      expect((await lab.verify()).sha256Checksum, after.file.sha256Checksum);
      await expectLater(lab.resumeSampleUpdate(), throwsA(isA<DriveFailure>()));
      expect(server.commits, 2);
    },
  );

  test(
    'manual resume trusts the current server range instead of old progress',
    () async {
      final first = await lab.upload(update: false);
      await lab.pauseSampleUpdate();
      server.sessions.values.last.bytes.length = 512 * 1024;
      final after = await client('first').resumeSampleUpdate();
      expect(after.file.id, first.id);
      expect(after.resumedAt, 512 * 1024);
      expect(server.offsets.skip(4), [512 * 1024, 1536 * 1024]);
      expect((await lab.verify()).sha256Checksum, after.file.sha256Checksum);
    },
  );

  test(
    'confirmed after a missing final response never claims a resumed upload',
    () async {
      final first = await lab.upload(update: false);
      await lab.pauseSampleUpdate();
      server.offlineAtCommit = true;
      await expectLater(lab.resumeSampleUpdate(), throwsA(isA<DriveFailure>()));
      expect(server.commits, 2);
      server.offline = false;
      final after = await client('first').resumeSampleUpdate();
      expect(after.resumedAt, isNull);
      expect(after.file.id, first.id);
      expect((await lab.verify()).version, '2');
      expect(server.sessions, hasLength(2));
      expect(server.commits, 2);
    },
  );

  test('an expired partial trial reports a full restart at zero', () async {
    final first = await lab.upload(update: false);
    await lab.pauseSampleUpdate();
    server.sessions.values.last.expired = true;
    final after = await client('first').resumeSampleUpdate();
    expect(after.file.id, first.id);
    expect(after.resumedAt, 0);
    expect(server.sessions, hasLength(3));
    expect(server.offsets.skip(4), [0, 1024 * 1024, 2048 * 1024]);
    expect((await lab.verify()).version, '2');
  });

  test('a foreign edit during the pause leaves both versions alone', () async {
    final first = await lab.upload(update: false);
    await lab.pauseSampleUpdate();
    final remote = server.files[first.id]!;
    remote.version++;
    remote.bytes = [23, 41];
    await expectLater(
      client('first').resumeSampleUpdate(),
      throwsA(
        isA<DriveFailure>().having(
          (e) => e.code,
          'code',
          DriveFailureCode.conflict,
        ),
      ),
    );
    expect(server.statusQueries, 0);
    expect(server.commits, 1);
    expect(remote.bytes, [23, 41]);
    expect(server.sessions.values.last.bytes, hasLength(1024 * 1024));
    expect(
      directory
          .listSync(recursive: true)
          .whereType<File>()
          .where((e) => e.path.endsWith('sample.bin'))
          .single
          .lengthSync(),
      first.size,
    );
  });

  test(
    'an expired session after an uncertain last PUT cannot be replaced',
    () async {
      final before = await lab.upload(update: false);
      server.expireDuringFinal = true;
      for (final peer in [lab, client('first')]) {
        await expectLater(
          peer.upload(update: true),
          throwsA(
            isA<DriveFailure>().having(
              (e) => e.code,
              'code',
              DriveFailureCode.conflict,
            ),
          ),
        );
      }
      expect(server.files[before.id]!.version, 1);
      expect(server.sessions, hasLength(2));
      expect(server.commits, 1);
    },
  );

  test('a changed remote checksum blocks the sample update even at a stale version', () async {
    final before = await lab.upload(update: false);
    server.files[before.id]!.bytes![3] ^= 1;
    await expectLater(
      client('first').upload(update: true),
      throwsA(
        isA<DriveFailure>().having(
          (e) => e.code,
          'code',
          DriveFailureCode.conflict,
        ),
      ),
    );
    expect(server.sessions, hasLength(1));
    expect(server.commits, 1);
  });

  test(
    'a 401 invalidates the rejected token and obtains a replacement',
    () async {
      server.rejectOldToken = true;
      await lab.initialize();
      expect(server.refreshes, 1);
      expect(server.files, hasLength(4));
    },
  );

  test('Drive quota errors retry and permission errors stop', () async {
    server.throttleNext = true;
    await lab.initialize();
    expect(server.reserved, 4);
    server.denyRequests = true;
    await expectLater(
      lab.initialize(),
      throwsA(
        isA<DriveFailure>().having(
          (e) => e.code,
          'code',
          DriveFailureCode.authorization,
        ),
      ),
    );
    expect(server.reserved, 4);
  });

  test('known remote changes and deletions block subsequent update', () async {
    final file = await lab.upload(update: false);
    server.files[file.id]!.version++;
    await expectLater(lab.upload(update: true), throwsA(isA<DriveFailure>()));
    server.files.remove(file.id);
    await expectLater(lab.upload(update: true), throwsA(isA<DriveFailure>()));
    await expectLater(lab.verify(), throwsA(isA<DriveFailure>()));
    expect(server.reserved, 5);
    expect(server.commits, 1);
  });

  test('weak ETags do not form an If-Match precondition', () async {
    final first = await lab.upload(update: false);
    server.weakEtags = true;
    final updated = await lab.upload(update: true);
    expect(updated.id, first.id);
    expect(updated.version, '2');
    expect(server.seenCondition, isNull);
  });

  test('two writers, final precondition enforced by mock server', () async {
    final file = await lab.upload(update: false);
    server.externalUpdateAtCommit = true;
    server.conditionalCommit = true;
    await expectLater(lab.upload(update: true), throwsA(isA<DriveFailure>()));
    expect(server.files[file.id]!.version, 2);
    expect(server.commits, 1);
    expect(server.seenCondition, '"1"');
  });

  test(
    'two writers, initiation condition alone leaves a final commit race',
    () async {
      final file = await lab.upload(update: false);
      server.externalUpdateAtCommit = true;
      final updated = await lab.upload(update: true);
      expect(updated.id, file.id);
      expect(updated.version, '3');
      expect(server.commits, 2);
      expect(server.seenCondition, '"1"');
    },
  );

  test(
    'accounts use distinct journal namespaces and remote resources',
    () async {
      final first = await lab.upload(update: false);
      final other = client('second');
      await expectLater(other.verify(), throwsA(isA<DriveFailure>()));
      final second = await other.upload(update: false);
      expect(second.id, isNot(first.id));
      expect((await client('first').verify()).id, first.id);
      expect((await client('second').verify()).id, second.id);
      expect(
        server.files.values.where((f) => f.account == 'first'),
        hasLength(5),
      );
      expect(
        server.files.values.where((f) => f.account == 'second'),
        hasLength(5),
      );
    },
  );

  DriveApi secondSession({
    String account = 'first',
    Future<http.Response> Function(http.Request)? handler,
  }) {
    final peer = DriveApi(
      MockClient(handler ?? server.handle),
      ({rejectedToken}) async => account,
      pause: (_) async {},
    );
    addTearDown(peer.close);
    return peer;
  }

  for (final protects in [true, false]) {
    test('isolated commit check with final precondition $protects', () async {
      final normal = await lab.upload(update: false);
      server.conditionalCommit = protects;
      final result = await lab.checkTwoSessions(secondSession());
      expect(result.sawStrongTag, isTrue);
      expect(result.observedPreconditionFailure, protects);
      expect(result.bothPublished, !protects);
      expect(result.rejection, protects ? 412 : null);
      expect(result.base.id, isNot(normal.id));
      expect(result.base.version, '1');
      expect(result.first.version, '2');
      expect(result.last.version, protects ? '2' : '3');
      expect(
        result.first.sha256Checksum == result.last.sha256Checksum,
        protects,
      );
      expect((await lab.verify()).version, normal.version);
      final parent = server.files[result.base.parents.single]!;
      expect(parent.name, 'Commit checks');
      expect(server.files[parent.parent]!.name, 'Saber Drive Dev Tests');
      final sessions = server.sessions.values.where(
        (s) => s.id == result.base.id,
      );
      expect(sessions.map((s) => s.ifMatch), [null, '"1"', '"1"']);
    });
  }

  test('weak tags do not make a rejection proof of a condition', () async {
    server.weakEtags = true;
    final trial = await lab.checkTwoSessions(secondSession());
    expect(trial.sawStrongTag, isFalse);
    expect(trial.observedPreconditionFailure, isFalse);
    expect(trial.bothPublished, isTrue);
    expect(server.seenCondition, isNull);
  });

  test('cross-account peer cannot issue an update', () async {
    await expectLater(
      lab.checkTwoSessions(secondSession(account: 'second')),
      throwsA(isA<DriveFailure>()),
    );
    expect(server.commits, 1);
    expect(server.sessions, hasLength(1));
  });

  test(
    'unrecognized change before the stale PUT aborts the experiment',
    () async {
      final peer = secondSession(
        handler: (request) async {
          if (server.commits == 2 && request.method == 'GET') {
            final remote = server.files[request.url.pathSegments.last]!;
            remote.bytes = [88, 99];
            remote.version++;
          }
          return server.handle(request);
        },
      );
      await expectLater(
        lab.checkTwoSessions(peer),
        throwsA(isA<DriveFailure>()),
      );
      expect(server.commits, 2);
      expect(server.files.values.singleWhere((f) => f.bytes != null).bytes, [
        88,
        99,
      ]);
    },
  );

  test(
    'ambiguous last response never causes another PUT on that object',
    () async {
      final peer = secondSession(
        handler: (request) async {
          if (request.method == 'PUT') server.loseCommitResponse = true;
          return server.handle(request);
        },
      );
      await expectLater(
        lab.checkTwoSessions(peer),
        throwsA(isA<DriveFailure>()),
      );
      expect(server.commits, 3);
      final firstId = server.files.values
          .singleWhere((f) => f.bytes != null)
          .id;
      final next = await lab.checkTwoSessions(secondSession());
      expect(next.last.id, isNot(firstId));
      expect(server.files[firstId]!.version, 3);
      expect(
        server.sessions.values.where((s) => s.id == firstId),
        hasLength(3),
      );
    },
  );

  test('reject an upload location outside the trusted Drive host', () {
    expect(
      () => DriveApi.uploadSession(
        'https://www.googleapis.com.attacker.test/upload/drive/v3/files?upload_id=evil',
      ),
      throwsA(isA<DriveFailure>()),
    );
  });
}

class _Remote {
  new(
    this.account,
    this.id,
    Map<String, dynamic> metadata, {
    required String parent,
  }) : name = metadata['name'] as String,
       mime = metadata['mimeType'] as String? ?? 'application/octet-stream',
       parent = (metadata['parents'] as List?)?.single as String? ?? parent,
       properties = Map<String, String>.from(metadata['appProperties'] as Map);

  final String account;
  final String id;
  final String name;
  final String mime;
  final String parent;
  Map<String, String> properties;
  List<int>? bytes;
  var version = 1;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'mimeType': mime,
    'parents': [parent],
    'appProperties': properties,
    'trashed': false,
    'version': '$version',
    if (bytes case final media?) ...{
      'size': '${media.length}',
      'sha256Checksum': sha256.convert(media).toString(),
      'md5Checksum': md5.convert(media).toString(),
      'headRevisionId': 'r$version',
    },
  };
}

class _Session {
  new(this.id, this.account, this.metadata, this.ifMatch);
  final String id;
  final String account;
  final Map<String, dynamic> metadata;
  final String? ifMatch;
  final bytes = <int>[];
  var complete = false;
  var expired = false;
}

class _DriveServer {
  final files = <String, _Remote>{};
  final sessions = <String, _Session>{};
  final offsets = <int>[];
  var reserved = 0;
  var commits = 0;
  var refreshes = 0;
  var statusQueries = 0;
  var loseFolderResponse = false;
  var loseCommitResponse = false;
  var offlineAtCommit = false;
  var goOfflineAfterChunk = false;
  var expireAfterChunk = false;
  var expireDuringFinal = false;
  var offline = false;
  var corruptDownload = false;
  var rejectOldToken = false;
  var throttleNext = false;
  var denyRequests = false;
  var weakEtags = false;
  var externalUpdateAtCommit = false;
  var conditionalCommit = false;
  String? seenCondition;

  static http.Response _json(Object value, {int status = 200, String? etag}) =>
      http.Response(
        jsonEncode(value),
        status,
        headers: {
          'content-type': 'application/json; charset=utf-8',
          'etag': ?etag,
        },
      );

  Future<http.Response> handle(http.Request request) async {
    if (offline) throw http.ClientException('offline');
    if (throttleNext || denyRequests) {
      final reason = throttleNext ? 'userRateLimitExceeded' : 'forbidden';
      throttleNext = false;
      return _json({
        'error': {
          'errors': [
            {'reason': reason},
          ],
        },
      }, status: 403);
    }
    final authorization = request.headers['authorization']!;
    if (rejectOldToken && !authorization.endsWith('-new')) {
      return http.Response('', 401);
    }
    final account = authorization
        .substring('Bearer '.length)
        .replaceFirst(RegExp(r'-new$'), '');
    final root = '${account}_root';
    final path = request.url.path;
    final method = request.method;

    _Remote? lookup(String id) {
      final result = files[id];
      return result?.account == account ? result : null;
    }

    if (path.endsWith('/generateIds'))
      return _json({
        'ids': ['id${++reserved}'],
      });
    if (path == '/drive/v3/files' && method == 'GET') {
      final query = request.url.queryParameters['q']!;
      final parent = RegExp(r"^'([^']+)' in parents")
          .firstMatch(query)!
          .group(1);
      final role = RegExp(r"value='([^']+)'").firstMatch(query)!.group(1);
      final matching = [
        for (final file in files.values)
          if (file.account == account &&
              file.parent == (parent == 'root' ? root : parent) &&
              file.properties['saberPhase1'] == role)
            file.toJson(),
      ];
      return _json({if (matching.isNotEmpty) 'files': matching});
    }
    if (path == '/drive/v3/files' && method == 'POST') {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final id = body['id'] as String;
      if (lookup(id) != null) return http.Response('', 409);
      files[id] = _Remote(account, id, body, parent: root);
      if (loseFolderResponse) {
        loseFolderResponse = false;
        throw http.ClientException('folder reply lost');
      }
      return _json({'id': id});
    }
    if (path.startsWith('/drive/v3/files/') && method == 'GET') {
      final remote = lookup(request.url.pathSegments.last);
      if (remote == null) return http.Response('', 404);
      if (request.url.queryParameters['alt'] == 'media') {
        return http.Response.bytes(
          corruptDownload
              ? [remote.bytes!.first ^ 1, ...remote.bytes!.skip(1)]
              : remote.bytes!,
          200,
        );
      }
      return _json(
        remote.toJson(),
        etag: '${weakEtags ? 'W/' : ''}"${remote.version}"',
      );
    }
    if (path.startsWith('/upload/drive/v3/files') && method != 'PUT') {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final id = method == 'POST'
          ? body['id'] as String
          : request.url.pathSegments.last;
      final remote = lookup(id);
      final precondition = request.headers['if-match'];
      if (method == 'POST' && remote != null) return http.Response('', 409);
      if (method == 'PATCH' && remote == null) return http.Response('', 404);
      if (method == 'PATCH' &&
          precondition != (weakEtags ? null : '"${remote!.version}"')) {
        return http.Response('', 412);
      }
      seenCondition = precondition;
      final sessionId = '${sessions.length + 1}';
      sessions[sessionId] = _Session(id, account, body, precondition);
      return http.Response(
        '',
        200,
        headers: {
          'location': 'https://www.googleapis.com$path?upload_id=$sessionId',
        },
      );
    }
    if (method == 'PUT') {
      final session = sessions[request.url.queryParameters['upload_id']];
      if (session == null || session.account != account || session.expired) {
        return http.Response('', 404);
      }
      final range = request.headers['content-range']!;
      http.Response status() => http.Response(
        '',
        308,
        headers: {
          if (session.bytes.isNotEmpty)
            'range': 'bytes=0-${session.bytes.length - 1}',
        },
      );
      if (range.startsWith('bytes */')) {
        statusQueries++;
        return session.complete ? http.Response('', 200) : status();
      }
      final rangeMatch = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$')
          .firstMatch(range)!;
      final start = int.parse(rangeMatch.group(1)!);
      final end = int.parse(rangeMatch.group(2)!);
      final total = int.parse(rangeMatch.group(3)!);
      expect(start, session.bytes.length);
      expect(end - start + 1, request.bodyBytes.length);
      offsets.add(start);
      session.bytes.addAll(request.bodyBytes);
      if (goOfflineAfterChunk) {
        goOfflineAfterChunk = false;
        offline = true;
        throw http.ClientException('chunk reply lost');
      }
      if (expireAfterChunk) {
        expireAfterChunk = false;
        session.expired = true;
        return http.Response('', 410);
      }
      if (session.bytes.length < total) return status();
      if (expireDuringFinal) {
        expireDuringFinal = false;
        session.expired = true;
        throw http.ClientException('final reply missing');
      }
      final remote = lookup(session.id);
      if (externalUpdateAtCommit) {
        externalUpdateAtCommit = false;
        remote!.version++;
      }
      if (remote != null &&
          conditionalCommit &&
          session.ifMatch != '"${remote.version}"') {
        return http.Response('', 412);
      }
      final committed =
          remote ??
          _Remote(account, session.id, session.metadata, parent: root);
      if (remote != null) committed.version++;
      committed.bytes = session.bytes;
      committed.properties = Map<String, String>.from(
        session.metadata['appProperties'] as Map,
      );
      files[committed.id] = committed;
      session.complete = true;
      commits++;
      if (offlineAtCommit) {
        offlineAtCommit = false;
        offline = true;
        throw http.ClientException('offline before acknowledgement');
      }
      if (loseCommitResponse) {
        loseCommitResponse = false;
        throw http.ClientException('commit reply lost');
      }
      return _json(committed.toJson());
    }
    throw StateError('Unexpected request $method $path');
  }
}
