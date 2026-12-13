import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saber/data/drive/drive_device_check.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('saber.drive/device');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('checks only the public Drive descriptor and Android app restrictions', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'readStatus');
      expect(call.arguments, isNull);
      return {
        'api': 35,
        'services': 'enabled',
        'restricted': true,
        'powerExempt': false,
        'powerSaver': true,
      };
    });
    final client = MockClient((request) async {
      expect(request.method, 'GET');
      expect(
        request.url.toString(),
        'https://www.googleapis.com/discovery/v1/apis/drive/v3/rest?fields=id',
      );
      expect(request.followRedirects, isFalse);
      expect(request.headers.containsKey('authorization'), isFalse);
      expect(request.bodyBytes, isEmpty);
      return http.Response('{"id":"drive:v3"}', 200);
    });
    final status = await DriveDeviceCheck.run(transport: client);
    expect(status.services, PlayServices.enabled);
    expect(status.api, 35);
    expect(status.restricted, isTrue);
    expect(status.powerExempt, isFalse);
    expect(status.powerSaver, isTrue);
    expect(status.endpoint, DriveEndpoint.reachable);
  });

  test('missing package, offline and unknown controls are distinct', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {'services': 'missing'},
    );
    final client = MockClient(
      (_) async => throw const SocketException('offline'),
    );
    final status = await DriveDeviceCheck.run(transport: client);
    expect(status.api, isNull);
    expect(status.services, PlayServices.missing);
    expect(status.powerExempt, isNull);
    expect(status.restricted, isNull);
    expect(status.endpoint, DriveEndpoint.unreachable);
  });

  test(
    'captive portals, redirects and oversized responses never count as success',
    () async {
      for (final response in [
        http.Response(
          'Redirect',
          302,
          headers: {'location': 'https://example.invalid/'},
        ),
        http.Response('<html>login</html>', 200),
        http.Response('{"id":"unrelated"}', 200),
        http.Response('{"id":"drive:v3","extra":"${"a" * 4096}"}', 200),
      ]) {
        final result = await DriveDeviceCheck.run(
          transport: MockClient((_) async => response),
        );
        expect(result.services, PlayServices.unknown);
        expect(result.endpoint, DriveEndpoint.unexpected);
      }
    },
  );
}
