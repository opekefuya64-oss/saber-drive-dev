import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path/path.dart' as p;
import 'package:saber/data/drive/drive_file_path.dart';
import 'package:saber_file_digest/saber_file_digest.dart';

const driveScope = 'https://www.googleapis.com/auth/drive.file';
const driveFolderMime = 'application/vnd.google-apps.folder';
const _fields =
    'id,name,mimeType,parents,trashed,version,headRevisionId,size,'
    'md5Checksum,sha256Checksum,appProperties';

enum DriveFailureCode {
  authorization,
  network,
  conflict,
  integrity,
  protocol,
  storage,
}

class DriveFailure implements Exception {
  const new(this.code, this.operation, {this.status, this.retryAfter});

  final DriveFailureCode code;
  final String operation;
  final int? status;
  final Duration? retryAfter;

  @override
  String toString() =>
      '${code.name}: $operation${status == null ? '' : ' (HTTP $status)'}';
}

class DriveDownloadCancelled implements Exception {
  const new();
}

class DriveFile {
  new fromJson(Map<String, dynamic> json, {this.etag})
    : id = json['id'] as String,
      name = json['name'] as String,
      mimeType = json['mimeType'] as String,
      parents = List<String>.from(json['parents'] as List? ?? const []),
      trashed = json['trashed'] == true,
      version = json['version'] as String,
      revision = json['headRevisionId'] as String?,
      size = int.tryParse(json['size'] as String? ?? ''),
      md5Checksum = json['md5Checksum'] as String?,
      sha256Checksum = json['sha256Checksum'] as String?,
      properties = Map<String, String>.from(
        json['appProperties'] as Map? ?? const {},
      );

  final String id;
  final String name;
  final String mimeType;
  final List<String> parents;
  final bool trashed;
  final String version;
  final String? revision;
  final int? size;
  final String? md5Checksum;
  final String? sha256Checksum;
  final Map<String, String> properties;
  final String? etag;
}

class _DigestSink implements Sink<Digest> {
  Digest? digest;
  @override
  void add(Digest data) => digest = data;
  @override
  void close() {}
}

class DriveFingerprint {
  const new(this.size, this.sha256Hex, this.md5Hex);

  final int size;
  final String sha256Hex;
  final String md5Hex;

  static Future<DriveFingerprint> ofFile(String path) async {
    final native = await androidFileDigest(File(path), withMd5: true);
    if (native != null) {
      return DriveFingerprint(native.size, native.sha256, native.md5!);
    }
    return Isolate.run(() => DriveFingerprint.read(File(path).openRead()));
  }

  static Future<DriveFingerprint> read(Stream<List<int>> bytes) async {
    final shaResult = _DigestSink();
    final md5Result = _DigestSink();
    final shaInput = sha256.startChunkedConversion(shaResult);
    final md5Input = md5.startChunkedConversion(md5Result);
    var size = 0;
    await for (final chunk in bytes) {
      size += chunk.length;
      shaInput.add(chunk);
      md5Input.add(chunk);
    }
    shaInput.close();
    md5Input.close();
    return DriveFingerprint(
      size,
      shaResult.digest.toString(),
      md5Result.digest.toString(),
    );
  }

  bool matches(DriveFile remote) =>
      size == remote.size &&
      (remote.sha256Checksum != null || remote.md5Checksum != null) &&
      (remote.sha256Checksum == null || remote.sha256Checksum == sha256Hex) &&
      (remote.md5Checksum == null || remote.md5Checksum == md5Hex);
}

typedef DriveToken = Future<String> Function({String? rejectedToken});
typedef _Request = http.BaseRequest Function();

/// The HTTP client belongs to one authenticated account for its entire lifetime.
class DriveApi {
  /// Never inherit the optional certificate exceptions of a self-hosted
  /// Nextcloud server from the application's global HttpOverrides.
  new authenticated(DriveToken token)
    : this(IOClient(HttpClient()..badCertificateCallback = null), token);

  new(
    this._client,
    this._token, {
    Future<void> Function(Duration)? pause,
    this.chunkSize = 1024 * 1024,
  }) : _pause = pause ?? Future<void>.delayed {
    if (chunkSize <= 0 || chunkSize % (256 * 1024) != 0) {
      throw ArgumentError.value(chunkSize, 'chunkSize');
    }
  }

  final http.Client _client;
  final DriveToken _token;
  final Future<void> Function(Duration) _pause;
  final int chunkSize;
  static const _timeout = Duration(seconds: 30);
  static const _driveHost = 'www.googleapis.com';
  static final _allowedId = RegExp(r'^[A-Za-z0-9_-]+$');

  void close() => _client.close();

  static Uri _url(String path, [Map<String, String>? query]) =>
      Uri.https(_driveHost, path, query);

  static String _id(String id) {
    if (!_allowedId.hasMatch(id)) {
      throw const DriveFailure(DriveFailureCode.protocol, 'Invalid Drive ID');
    }
    return id;
  }

  static Uri uploadSession(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != _driveHost ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        !uri.path.startsWith('/upload/drive/v3/files') ||
        !(uri.queryParameters['upload_id']?.isNotEmpty ?? false)) {
      throw const DriveFailure(
        DriveFailureCode.protocol,
        'Invalid upload session',
      );
    }
    return uri;
  }

  static bool _retryable(int status) =>
      status == 408 || status == 429 || status >= 500;

  static DriveFailure _failed(String operation, int status) => DriveFailure(
    switch (status) {
      401 || 403 => DriveFailureCode.authorization,
      404 || 409 || 410 || 412 => DriveFailureCode.conflict,
      _ when _retryable(status) => DriveFailureCode.network,
      _ => DriveFailureCode.protocol,
    },
    operation,
    status: status,
  );

  Future<http.StreamedResponse> _send(
    String operation,
    _Request create, {
    bool retry = true,
  }) async {
    var token = await _token();
    var refreshed = false;
    for (var attempt = 0; ; attempt++) {
      try {
        final request = create()
          ..followRedirects = false
          ..headers['Authorization'] = 'Bearer $token';
        final response = await _client.send(request).timeout(_timeout);
        if (response.statusCode == 401 && !refreshed) {
          await response.stream.drain<void>().timeout(_timeout);
          token = await _token(rejectedToken: token);
          refreshed = true;
          continue;
        }
        final serverDelay = _retryAfter(response.headers['retry-after']);
        var throttled = false;
        if (response.statusCode == 403) {
          final error = await http.Response.fromStream(response)
              .timeout(_timeout);
          try {
            final details = _json(error)['error'];
            if (details case {'errors': final List<dynamic> reasons}) {
              if (reasons.any(
                (reason) =>
                    reason is Map && reason['reason'] == 'storageQuotaExceeded',
              )) {
                throw const DriveFailure(
                  DriveFailureCode.storage,
                  'Drive storage full',
                  status: 403,
                );
              }
              throttled = reasons.any(
                (reason) =>
                    reason is Map &&
                    (reason['reason'] == 'rateLimitExceeded' ||
                        reason['reason'] == 'userRateLimitExceeded'),
              );
            }
          } on FormatException {
            // A proxy can return a non-JSON permission error.
          } on TypeError {
            // Treat unexpected error bodies as ordinary permission errors.
          }
          if (!throttled) {
            return http.StreamedResponse(
              Stream.value(error.bodyBytes),
              error.statusCode,
              headers: error.headers,
            );
          }
          if (!retry || attempt >= 3 || (serverDelay?.inSeconds ?? 0) > 30) {
            throw DriveFailure(
              DriveFailureCode.network,
              operation,
              status: response.statusCode,
              retryAfter: serverDelay,
            );
          }
        }
        if (_retryable(response.statusCode) &&
            serverDelay != null &&
            (!retry || attempt >= 3 || serverDelay.inSeconds > 30)) {
          await response.stream.drain<void>().timeout(_timeout);
          throw DriveFailure(
            DriveFailureCode.network,
            operation,
            status: response.statusCode,
            retryAfter: serverDelay,
          );
        }
        if (!throttled &&
            (!retry || !_retryable(response.statusCode) || attempt >= 3)) {
          return response;
        }
        if (!throttled) {
          await response.stream.drain<void>().timeout(_timeout);
        }
        await _pause(
          serverDelay ??
              Duration(milliseconds: (250 << attempt) + Random().nextInt(150)),
        );
        token = await _token();
        continue;
      } on IOException {
        if (!retry || attempt >= 3) break;
      } on http.ClientException {
        if (!retry || attempt >= 3) break;
      } on TimeoutException {
        if (!retry || attempt >= 3) break;
      }
      await _pause(Duration(milliseconds: (250 << attempt)));
      token = await _token();
    }
    throw DriveFailure(DriveFailureCode.network, operation);
  }

  static Duration? _retryAfter(String? header) {
    if (header == null) return null;
    final seconds = int.tryParse(header);
    if (seconds != null && seconds >= 0) {
      return Duration(seconds: min(seconds, 31536000));
    }
    try {
      final delay = HttpDate.parse(header).difference(DateTime.now());
      return delay.isNegative ? Duration.zero : delay;
    } on HttpException {
      return null;
    }
  }

  Future<http.Response> _request(
    String operation,
    String method,
    Uri uri, {
    Map<String, dynamic>? json,
    Map<String, String> headers = const {},
    List<int>? bytes,
    bool retry = true,
  }) async {
    final response = await _send(operation, () {
      final request = http.Request(method, uri)..headers.addAll(headers);
      if (json != null) {
        request.headers['Content-Type'] = 'application/json; charset=utf-8';
        request.body = jsonEncode(json);
      } else if (bytes != null) {
        request.bodyBytes = bytes;
      }
      return request;
    }, retry: retry);
    try {
      return await http.Response.fromStream(response).timeout(_timeout);
    } on IOException {
      throw DriveFailure(DriveFailureCode.network, operation);
    } on http.ClientException {
      throw DriveFailure(DriveFailureCode.network, operation);
    } on TimeoutException {
      throw DriveFailure(DriveFailureCode.network, operation);
    }
  }

  static Map<String, dynamic> _json(http.Response response) =>
      jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;

  DriveFile _file(http.Response response) {
    final etag = response.headers['etag'];
    return DriveFile.fromJson(
      _json(response),
      etag: etag?.startsWith('"') == true ? etag : null,
    );
  }

  /// Before touching any file, verify who owns this new authorization. In
  /// particular, Android's account selector uses email rather than the stable
  /// Google subject. The durable binding also checks Drive's permission ID.
  Future<String> permissionFor(String expectedEmail) async {
    final user = await account();
    if (user.email.isEmpty ||
        user.email.toLowerCase() != expectedEmail.toLowerCase()) {
      throw const DriveFailure(
        DriveFailureCode.authorization,
        'Verify Drive account',
      );
    }
    return user.permission;
  }

  /// Drive's stable per-user ID binds a Desktop token without requiring
  /// an extra Google identity scope. Android still validates the email.
  Future<({String email, String permission})> account() async {
    const operation = 'Verify Drive account';
    final response = await _request(
      operation,
      'GET',
      _url('/drive/v3/about', {'fields': 'user(emailAddress,permissionId)'}),
    );
    if (response.statusCode != 200)
      throw _failed(operation, response.statusCode);
    final user = _json(response)['user'];
    if (user case {'permissionId': final String permission}
        when permission.isNotEmpty && permission.length <= 256) {
      return (
        email: user['emailAddress'] is String
            ? user['emailAddress'] as String
            : '',
        permission: permission,
      );
    }
    throw const DriveFailure(DriveFailureCode.authorization, operation);
  }

  Future<String> reserveId() async {
    const operation = 'Reserve file ID';
    final response = await _request(
      operation,
      'GET',
      _url('/drive/v3/files/generateIds', {'count': '1', 'space': 'drive'}),
    );
    if (response.statusCode != 200)
      throw _failed(operation, response.statusCode);
    return _id((_json(response)['ids'] as List).single as String);
  }

  Future<DriveFile?> metadata(String id) async {
    const operation = 'Read file metadata';
    final response = await _request(
      operation,
      'GET',
      _url('/drive/v3/files/${_id(id)}', {'fields': _fields}),
    );
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200)
      throw _failed(operation, response.statusCode);
    final file = _file(response);
    if (file.id != id)
      throw const DriveFailure(DriveFailureCode.protocol, operation);
    return file;
  }

  Future<List<DriveFile>> findTestEntries(
    String parent,
    String role, {
    bool folders = false,
  }) async {
    return listEntries(parent, role: role, folders: folders, limit: 2);
  }

  /// Enumerates only files visible with drive.file. Treat incomplete searches
  /// and pagination loops as conflicts, never as an empty library.
  Future<List<DriveFile>> listEntries(
    String parent, {
    String? role,
    bool folders = false,
    int? limit,
  }) async {
    const operation = 'List managed entries';
    final found = <DriveFile>[];
    final seen = <String>{};
    String? pageToken;
    do {
      if (pageToken != null && !seen.add(pageToken)) {
        throw const DriveFailure(DriveFailureCode.protocol, operation);
      }
      final response = await _request(
        operation,
        'GET',
        _url('/drive/v3/files', {
          'q':
              "'${_id(parent)}' in parents and trashed = false "
              "${folders ? "and mimeType = '$driveFolderMime' " : ''}"
              "${role == null ? '' : "and appProperties has { key='saberPhase1' and value='${_id(role)}' }"}",
          'spaces': 'drive',
          'pageSize': '1000',
          'fields': 'nextPageToken,incompleteSearch,files($_fields)',
          'pageToken': ?pageToken,
        }),
      );
      if (response.statusCode != 200)
        throw _failed(operation, response.statusCode);
      final data = _json(response);
      if (data['incompleteSearch'] == true) {
        throw const DriveFailure(DriveFailureCode.conflict, operation);
      }
      found.addAll(
        (data['files'] as List? ?? const []).map(
          (dynamic json) => DriveFile.fromJson(json as Map<String, dynamic>),
        ),
      );
      pageToken = data['nextPageToken'] as String?;
    } while (pageToken != null && (limit == null || found.length < limit));
    return found;
  }

  Future<void> createFolder(
    String id,
    String parent,
    String name,
    String role,
  ) async {
    const operation = 'Create managed folder';
    final response = await _request(
      operation,
      'POST',
      _url('/drive/v3/files', {'fields': 'id'}),
      json: {
        'id': _id(id),
        'name': name,
        'mimeType': driveFolderMime,
        if (parent != 'root') 'parents': [_id(parent)],
        'appProperties': {'saberPhase1': role},
      },
    );
    if (response.statusCode != 200 &&
        response.statusCode != 201 &&
        response.statusCode != 409) {
      throw _failed(operation, response.statusCode);
    }
  }

  Future<Uri> startUpload({
    required String id,
    required String parent,
    required String name,
    required String operationId,
    required int size,
    String role = 'sample',
    DriveFile? previous,
    String mimeType = 'application/octet-stream',
    Map<String, String> properties = const {},
    bool updateLocation = false,
  }) async {
    const operation = 'Open resumable upload';
    final response = await _request(
      operation,
      previous == null ? 'POST' : 'PATCH',
      _url(
        previous == null
            ? '/upload/drive/v3/files'
            : '/upload/drive/v3/files/${_id(id)}',
        {
          'uploadType': 'resumable',
          'fields': _fields,
          if (updateLocation && previous != null) ..._move(previous, parent),
        },
      ),
      json: {
        if (previous == null) ...{
          'id': _id(id),
          'name': name,
          'parents': [_id(parent)],
          if (properties.isNotEmpty) 'mimeType': mimeType,
        },
        if (previous != null && updateLocation) 'name': name,
        'appProperties': {
          ...properties,
          'saberPhase1': role,
          'saberOperation': operationId,
        },
      },
      headers: {
        'X-Upload-Content-Type': mimeType,
        'X-Upload-Content-Length': '$size',
        'If-Match': ?previous?.etag,
      },
      // A later reconciliation handles an ambiguous initiation.
      retry: false,
    );
    if (response.statusCode != 200 && response.statusCode != 201) {
      throw _failed(operation, response.statusCode);
    }
    return uploadSession(response.headers['location'] ?? '');
  }

  static Map<String, String> _move(DriveFile old, String parent) {
    if (old.parents.length != 1) {
      throw const DriveFailure(DriveFailureCode.conflict, 'Unexpected parent');
    }
    if (old.parents.single == parent) return const {};
    return {
      'addParents': _id(parent),
      'removeParents': _id(old.parents.single),
    };
  }

  Future<void> relocate(
    DriveFile previous, {
    required String parent,
    required String name,
    required Map<String, String> properties,
  }) async {
    const operation = 'Move managed file';
    final result = await _request(
      operation,
      'PATCH',
      _url('/drive/v3/files/${_id(previous.id)}', {
        'fields': _fields,
        ..._move(previous, parent),
      }),
      headers: {'If-Match': ?previous.etag},
      json: {'name': name, 'appProperties': properties},
      retry: false,
    );
    if (result.statusCode != 200) throw _failed(operation, result.statusCode);
  }

  /// Returns null when Drive confirms the media commit.
  Future<int?> uploadPart(
    Uri session,
    int total, {
    int start = 0,
    List<int> bytes = const [],
    String? mimeType,
  }) async {
    const operation = 'Send or check upload data';
    final range = bytes.isEmpty
        ? 'bytes */$total'
        : 'bytes $start-${start + bytes.length - 1}/$total';
    final response = await _request(
      operation,
      'PUT',
      uploadSession(session.toString()),
      headers: {'Content-Range': range, 'Content-Type': ?mimeType},
      bytes: bytes,
      // On a lost response the caller queries the persisted session offset.
      retry: bytes.isEmpty,
    );
    if (response.statusCode == 200 || response.statusCode == 201) return null;
    if (response.statusCode != 308)
      throw _failed(operation, response.statusCode);
    final received = response.headers['range'];
    if (received == null) return 0;
    final match = RegExp(r'^bytes=0-(\d+)$').firstMatch(received);
    final last = match == null ? null : int.tryParse(match.group(1)!);
    if (last == null || last + 1 >= total) {
      throw const DriveFailure(DriveFailureCode.protocol, operation);
    }
    return last + 1;
  }

  Future<DriveFingerprint> download(
    DriveFile expected,
    File destination, {
    bool Function()? cancelled,
    void Function(int received, int total)? progress,
  }) async {
    const operation = 'Download and verify';
    void check() {
      if (cancelled?.call() ?? false) throw const DriveDownloadCancelled();
    }

    check();
    final total = expected.size;
    if (total == null || total < 0) {
      throw const DriveFailure(DriveFailureCode.integrity, operation);
    }
    int received = 0;
    // A dedicated directory makes concurrent temporary names independent.
    final scratch = await driveScratch(destination.parent.path)
        .createTemp('.drive-download-');
    final part = File(p.join(scratch.path, 'media'));
    try {
      final response = await _send(
        operation,
        () => http.Request(
          'GET',
          _url('/drive/v3/files/${_id(expected.id)}', {'alt': 'media'}),
        )..headers.addAll({'If-Match': ?expected.etag}),
      );
      if (response.statusCode != 200) {
        await response.stream.drain<void>().timeout(_timeout);
        throw _failed(operation, response.statusCode);
      }
      final output = await part.open(mode: FileMode.writeOnly);
      try {
        // Await each disk write so a fast connection cannot buffer the file.
        await for (final chunk in response.stream.timeout(_timeout)) {
          check();
          received += chunk.length;
          if (received > total) {
            throw const DriveFailure(DriveFailureCode.integrity, operation);
          }
          await output.writeFrom(chunk);
          progress?.call(received, total);
        }
        await output.flush();
      } finally {
        await output.close();
      }
      check();
      // Verify the actual staged bytes off the UI isolate.
      final result = await DriveFingerprint.ofFile(part.path);
      check();
      if (!result.matches(expected)) {
        throw const DriveFailure(DriveFailureCode.integrity, operation);
      }
      final latest = await metadata(expected.id);
      if (latest == null ||
          latest.trashed ||
          latest.version != expected.version) {
        throw const DriveFailure(DriveFailureCode.conflict, operation);
      }
      check();
      if (destination.existsSync()) {
        throw const DriveFailure(
          DriveFailureCode.storage,
          'Destination exists',
        );
      }
      await part.rename(destination.path);
      return result;
    } on http.ClientException {
      throw const DriveFailure(DriveFailureCode.network, operation);
    } on TimeoutException {
      throw const DriveFailure(DriveFailureCode.network, operation);
    } finally {
      if (part.existsSync()) await part.delete();
      await scratch.delete();
    }
  }
}
