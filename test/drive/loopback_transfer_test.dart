import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:saber/data/drive/drive_api.dart';

/// Real TCP sockets with a synthetic, local-only endpoint. The production
/// client still validates its HTTPS origin. No OAuth token is used.
class _Loopback extends http.BaseClient {
  new(this.port);
  final int port;
  final _transport = IOClient(HttpClient()..findProxy = (_) => 'DIRECT');

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    expect(request.url.origin, 'https://www.googleapis.com');
    expect(request.headers['Authorization'], 'Bearer fixture');
    final local = request.url.replace(
      scheme: 'http',
      host: '127.0.0.1',
      port: port,
    );
    final wire = http.Request(request.method, local)
      ..followRedirects = false
      ..headers.addAll(request.headers)
      ..bodyBytes = await request.finalize().toBytes();
    return _transport.send(wire);
  }

  @override
  void close() => _transport.close();
}

void main() {
  late HttpServer server;
  late DriveApi api;
  late Directory temp;
  const chunk = 256 * 1024;
  final payload = Uint8List.fromList(
    List.generate(chunk * 2 + 271, (i) => i % 241),
  );
  final session = Uri.https('www.googleapis.com', '/upload/drive/v3/files', {
    'upload_id': 'local',
  });
  final network = throwsA(
    isA<DriveFailure>().having(
      (e) => e.code,
      'failure',
      DriveFailureCode.network,
    ),
  );

  DriveApi transport() => DriveApi(
    _Loopback(server.port),
    ({String? rejectedToken}) async => 'fixture',
    chunkSize: chunk,
    pause: (_) async {},
  );

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    api = transport();
    temp = await Directory.systemTemp.createTemp('saber-tcp-');
  });
  tearDown(() async {
    api.close();
    await server.close(force: true);
    await temp.delete(recursive: true);
  });

  test(
    'restart queries the committed offset after TCP drops two upload replies',
    () async {
      final stored = BytesBuilder();
      final requests = <String>[];
      server.listen((request) async {
        final range = request.headers.value('Content-Range')!;
        requests.add(range);
        final bytes = await request.fold(
          BytesBuilder(),
          (sink, list) => sink..add(list),
        );
        if (bytes.isNotEmpty) {
          stored.add(bytes.takeBytes());
          if (stored.length == chunk || stored.length == payload.length) {
            (await request.response.detachSocket(writeHeaders: false))
                .destroy();
            return;
          }
        }
        if (stored.length < payload.length) {
          request.response.statusCode = 308;
          request.response.headers.set('Range', 'bytes=0-${stored.length - 1}');
        }
        await request.response.close();
      });
      final total = payload.length;
      await expectLater(
        api.uploadPart(session, total, bytes: payload.sublist(0, chunk)),
        network,
      );
      api.close();
      api = transport();
      final offset = await api.uploadPart(session, total);
      expect(offset, chunk);
      final next = await api.uploadPart(
        session,
        total,
        start: offset!,
        bytes: payload.sublist(offset, chunk * 2),
      );
      expect(next, chunk * 2);
      await expectLater(
        api.uploadPart(
          session,
          total,
          start: next!,
          bytes: payload.sublist(next),
        ),
        network,
      );
      api.close();
      api = transport();
      expect(await api.uploadPart(session, total), isNull);
      expect(requests, [
        'bytes 0-262143/$total',
        'bytes */$total',
        'bytes 262144-524287/$total',
        'bytes 524288-${total - 1}/$total',
        'bytes */$total',
      ]);
      expect(stored.takeBytes(), payload);
    },
  );

  test('truncated TCP media never becomes visible, retry verifies every byte', () async {
    final digest = await DriveFingerprint.read(Stream.value(payload));
    final json = <String, dynamic>{
      'id': 'local',
      'name': 'sample.sba',
      'mimeType': 'application/octet-stream',
      'size': '${payload.length}',
      'version': '3',
      'sha256Checksum': digest.sha256Hex,
      'md5Checksum': digest.md5Hex,
    };
    var media = 0;
    server.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      if (request.uri.queryParameters['alt'] == 'media') {
        media++;
        if (media == 1) {
          final socket = await response.detachSocket(writeHeaders: false);
          socket.add(
            ascii.encode(
              'HTTP/1.1 200 OK\r\nContent-Length: ${payload.length}\r\nConnection: close\r\n\r\n',
            ),
          );
          socket.add(payload.sublist(0, chunk));
          await socket.flush();
          await socket.close();
          return;
        }
        response.contentLength = payload.length;
        for (int i = 0; i < payload.length; i += 8192) {
          response.add(
            Uint8List.sublistView(
              payload,
              i,
              (i + 8192).clamp(0, payload.length),
            ),
          );
          await response.flush();
        }
      } else {
        response.write(jsonEncode(json));
      }
      await response.close();
    });
    final destination = File('${temp.path}/sample.sba');
    final expected = DriveFile.fromJson(json);
    await expectLater(api.download(expected, destination), network);
    expect(destination.existsSync(), isFalse);
    expect(await temp.list().toList(), isEmpty);
    final progress = <int>[];
    final result = await api.download(
      expected,
      destination,
      progress: (received, _) => progress.add(received),
    );
    expect(progress.last, payload.length);
    expect(result.sha256Hex, digest.sha256Hex);
    expect(await destination.readAsBytes(), payload);
    expect(media, 2);
  });
}
