import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

enum DriveEndpoint { reachable, unreachable, unexpected }

enum PlayServices { enabled, disabled, missing, unknown }

/// On-demand diagnostics only. This request has neither a token provider nor
/// a path to any Drive file, and never prompts for a system setting change.
class DriveDeviceCheck {
  const new _({
    required this.services,
    required this.api,
    required this.restricted,
    required this.powerExempt,
    required this.powerSaver,
    required this.endpoint,
  });

  final PlayServices services;
  final int? api;
  final bool? restricted, powerExempt, powerSaver;
  final DriveEndpoint endpoint;
  static const _platform = MethodChannel('saber.drive/device');
  static const _limit = Duration(seconds: 10);

  static Future<DriveDeviceCheck> run({http.Client? transport}) async {
    var values = <String, Object?>{};
    try {
      values =
          await _platform
              .invokeMapMethod<String, Object?>('readStatus')
              .timeout(const Duration(seconds: 3)) ??
          values;
    } on Exception {
      // Older and non-Android hosts may not have this channel.
    }
    final client =
        transport ?? IOClient(HttpClient()..badCertificateCallback = null);
    DriveEndpoint result;
    try {
      result = await _check(client).timeout(_limit);
    } on FormatException {
      result = DriveEndpoint.unexpected;
    } on Exception {
      result = DriveEndpoint.unreachable;
    } finally {
      client.close();
    }
    return DriveDeviceCheck._(
      services:
          PlayServices.values
              .where((e) => e.name == values['services'])
              .firstOrNull ??
          PlayServices.unknown,
      api: values['api'] as int?,
      restricted: values['restricted'] as bool?,
      powerExempt: values['powerExempt'] as bool?,
      powerSaver: values['powerSaver'] as bool?,
      endpoint: result,
    );
  }

  static Future<DriveEndpoint> _check(http.Client client) async {
    final endpoint = Uri.https(
      'www.googleapis.com',
      '/discovery/v1/apis/drive/v3/rest',
      {'fields': 'id'},
    );
    final request = http.Request('GET', endpoint)..followRedirects = false;
    final response = await client.send(request);
    if (response.statusCode != 200) return DriveEndpoint.unexpected;
    final bytes = <int>[];
    await for (final block in response.stream) {
      if (bytes.length + block.length > 4096) return DriveEndpoint.unexpected;
      bytes.addAll(block);
    }
    final data = jsonDecode(utf8.decode(bytes));
    return data is Map && data['id'] == 'drive:v3'
        ? DriveEndpoint.reachable
        : DriveEndpoint.unexpected;
  }
}
