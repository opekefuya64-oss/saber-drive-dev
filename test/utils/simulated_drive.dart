import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saber/data/drive/drive_api.dart';

/// A transport fixture, never a source of claims about Google's behavior.
/// Its only network boundary is http/testing MockClient.
class SimFile {
  new(this.id, this.name, this.parent, this.mime, this.tags, this.bytes);
  final String id;
  String name, parent, mime;
  Map<String, String> tags;
  Uint8List bytes;
  int version = 1;
  bool trashed = false;

  String get etag => '"$id-$version"';
  Map<String, dynamic> get metadata => {
    'id': id,
    'name': name,
    'parents': [parent],
    'mimeType': mime,
    'appProperties': tags,
    'trashed': trashed,
    'version': '$version',
    'headRevisionId': 'r$version',
    if (mime != driveFolderMime) ...{
      'size': '${bytes.length}',
      'sha256Checksum': sha256.convert(bytes).toString(),
      'md5Checksum': md5.convert(bytes).toString(),
    },
  };
}

class _Session {
  new(this.target, this.total, this.prior);
  final SimFile target;
  final int total;
  final int? prior;
  final bytes = BytesBuilder(copy: false);
  bool complete = false;
}

class SimDrive {
  final files = <String, SimFile>{};
  final _sessions = <String, _Session>{};
  int requests = 0,
      reserved = 0,
      sessions = 0,
      chunks = 0,
      probes = 0,
      commits = 0,
      downloads = 0,
      patches = 0;
  int pageLength = 2;
  bool loseFinal = false,
      dropFinal = false,
      loseChunk = false,
      loseFolder = false,
      expire = false,
      incomplete = false,
      corruptDownload = false,
      offline = false,
      enforceFinal = false;
  int? retrySeconds;
  String? quotaReason;
  FutureOr<void> Function()? beforeFinal;
  FutureOr<void> Function()? duringDownload;
  Completer<void>? pauseFinal;
  final starts = <int>[];

  Iterable<SimFile> get managed =>
      files.values.where((f) => f.tags.containsKey('saberNote'));
  SimFile get source =>
      managed.singleWhere((f) => f.tags['saberPhase1'] == 'noteSource');
  SimFile get pdf =>
      managed.singleWhere((f) => f.tags['saberPhase1'] == 'notePdf');

  DriveApi client() => DriveApi(
    MockClient(handle),
    ({rejectedToken}) async => 'test-only',
    pause: (_) async {},
    chunkSize: 256 * 1024,
  );

  http.Response _json(Object data, {String? etag, int status = 200}) =>
      http.Response.bytes(
        utf8.encode(jsonEncode(data)),
        status,
        headers: {'etag': ?etag, 'content-type': 'application/json'},
      );

  Future<http.Response> handle(http.Request r) async {
    requests++;
    if (r.headers['Authorization'] != 'Bearer test-only')
      return _json({}, status: 401);
    if (offline) throw http.ClientException('Offline');
    if (retrySeconds != null)
      return http.Response('', 429, headers: {'retry-after': '$retrySeconds'});
    if (quotaReason != null)
      return _json({
        'error': {
          'errors': [
            {'reason': quotaReason},
          ],
        },
      }, status: 403);
    final params = r.url.queryParameters;
    final id = r.url.pathSegments.last;
    final existing = files[id];
    if (r.method == 'GET') {
      if (id == 'generateIds')
        return _json({
          'ids': ['drive${++reserved}'],
        });
      if (id == 'files') {
        final q = params['q']!;
        final parent = q.split("'")[1];
        final role = RegExp("value='([^']+)'").firstMatch(q)?.group(1);
        final hits = files.values
            .where(
              (file) =>
                  !file.trashed &&
                  file.parent == parent &&
                  (!q.contains('mimeType =') || file.mime == driveFolderMime) &&
                  (role == null || file.tags['saberPhase1'] == role),
            )
            .toList();
        final skip = int.parse(params['pageToken'] ?? '0');
        return _json({
          'incompleteSearch': incomplete,
          'files': hits
              .skip(skip)
              .take(pageLength)
              .map((e) => e.metadata)
              .toList(),
          if (skip + pageLength < hits.length)
            'nextPageToken': '${skip + pageLength}',
        });
      }
      if (existing == null) return _json({}, status: 404);
      if (params['alt'] == 'media') {
        downloads++;
        final data = Uint8List.fromList(existing.bytes);
        if (corruptDownload) data[0] ^= 1;
        await duringDownload?.call();
        return http.Response.bytes(data, 200);
      }
      return _json(existing.metadata, etag: existing.etag);
    }
    if (r.method == 'PUT') {
      final session = _sessions[params['upload_id']];
      if (session == null || expire) return _json({}, status: 410);
      final target = session.target;
      final range = r.headers['Content-Range']!;
      if (range.startsWith('bytes *')) {
        probes++;
        if (session.complete) return _json(files[target.id]!.metadata);
      } else {
        final start = int.parse(range.substring(6).split('-').first);
        if (dropFinal && start + r.bodyBytes.length == session.total) {
          dropFinal = false;
          throw http.ClientException('Connection ended before final receipt');
        }
        if (start != session.bytes.length) return _json({}, status: 400);
        starts.add(start);
        chunks++;
        session.bytes.add(r.bodyBytes);
        if (session.bytes.length == session.total) {
          await beforeFinal?.call();
          await pauseFinal?.future;
          final previous = files[target.id]?.version;
          if (previous != session.prior &&
              (enforceFinal || session.prior == null)) {
            return _json({}, status: 412);
          }
          target.bytes = session.bytes.takeBytes();
          target.version = (previous ?? 0) + 1;
          files[target.id] = target;
          session.complete = true;
          commits++;
          if (loseFinal) {
            loseFinal = false;
            throw http.ClientException('Lost final response');
          }
          return _json(target.metadata);
        }
        if (loseChunk) {
          loseChunk = false;
          throw http.ClientException('Lost intermediate response');
        }
      }
      return http.Response(
        '',
        308,
        headers: {
          if (session.bytes.isNotEmpty)
            'range': 'bytes=0-${session.bytes.length - 1}',
        },
      );
    }
    if (!['POST', 'PATCH'].contains(r.method))
      throw StateError('No delete route');
    final body = jsonDecode(utf8.decode(r.bodyBytes)) as Map;
    if (r.method == 'PATCH') {
      if (existing == null) return _json({}, status: 404);
      if (r.headers['If-Match'] != existing.etag) return _json({}, status: 412);
      patches++;
    }
    final remoteId = body['id'] as String? ?? id;
    if (r.method == 'POST' && files.containsKey(remoteId))
      return _json({}, status: 409);
    final previous = files[remoteId];
    final file = SimFile(
      remoteId,
      body['name'] as String? ?? previous!.name,
      params['addParents'] ??
          (body['parents'] as List?)?.single as String? ??
          previous?.parent ??
          'root',
      body['mimeType'] as String? ?? previous!.mime,
      Map<String, String>.from(body['appProperties'] as Map),
      previous?.bytes ?? Uint8List(0),
    );
    if (params['uploadType'] == 'resumable') {
      final sid = 's${++sessions}';
      _sessions[sid] = _Session(
        file,
        int.parse(r.headers['X-Upload-Content-Length']!),
        previous?.version,
      );
      return http.Response(
        '',
        200,
        headers: {
          'location':
              'https://www.googleapis.com/upload/drive/v3/files?upload_id=$sid',
        },
      );
    }
    if (previous != null) file.version = previous.version + 1;
    files[remoteId] = file;
    if (loseFolder) {
      loseFolder = false;
      throw http.ClientException('Lost folder response');
    }
    return _json(file.metadata);
  }
}
