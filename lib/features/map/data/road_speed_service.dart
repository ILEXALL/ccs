import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:ccs_app/core/config/app_config.dart';

abstract class RoadSpeedTransport {
  Future<Map<String, dynamic>> lookup(List<Map<String, Object?>> points);
  void cancel();
}

// A valid 2,048-vertex road can exceed 16 KiB. Keep a bounded response large
// enough for that geometry, then validate its structure before accepting it.
const roadSpeedMaxResponseBytes = 128 * 1024;

String encodeRoadSpeedRequest(List<Map<String, Object?>> points) => jsonEncode({
  'points': points.map((point) {
    final value = Map<String, Object?>.from(point);
    final heading = value['heading'], accuracy = value['headingAccuracy'];
    // Some GPS implementations report an unknown course as -1 or NaN. Course
    // is optional: let the provider infer it from the measured trace instead.
    if (heading is! num ||
        !heading.isFinite ||
        heading < 0 ||
        heading >= 360 ||
        accuracy is! num ||
        !accuracy.isFinite ||
        accuracy < 0) {
      value.remove('heading');
      value.remove('headingAccuracy');
    }
    return value;
  }).toList(),
});

Map<String, dynamic> decodeRoadSpeedResponse(List<int> bytes) {
  if (bytes.length > roadSpeedMaxResponseBytes) {
    throw const FormatException('Road speed response too large');
  }
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Invalid road speed response');
  }
  final geometry = decoded['roadGeometry'];
  if (geometry != null &&
      (geometry is! List ||
          geometry.length < 2 ||
          geometry.length > 2048 ||
          geometry.any(
            (point) =>
                point is! List ||
                point.length != 2 ||
                point.any((n) => n is! num || !n.isFinite) ||
                (point[0] as num).abs() > 180 ||
                (point[1] as num).abs() > 85,
          ))) {
    throw const FormatException('Invalid road speed geometry');
  }
  return decoded;
}

/// Only the authenticated CCS backend receives the trace from the app.
class BackendRoadSpeedTransport implements RoadSpeedTransport {
  HttpClient? _client;
  int _generation = 0;
  @override
  void cancel() {
    _generation++;
    _client?.close(force: true);
    _client = null;
  }

  @override
  Future<Map<String, dynamic>> lookup(List<Map<String, Object?>> points) async {
    final generation = _generation;
    final user = FirebaseAuth.instance.currentUser;
    final token = await user?.getIdToken().timeout(const Duration(seconds: 5));
    if (token == null ||
        generation != _generation ||
        FirebaseAuth.instance.currentUser?.uid != user?.uid) {
      throw StateError('Session unavailable');
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    _client = client;
    final timer = Timer(
      const Duration(seconds: 6),
      () => client.close(force: true),
    );
    try {
      final request = await client.postUrl(
        Uri.parse('$telegramAuthBaseUrl/api/road-speed-limit'),
      );
      request.headers.contentType = ContentType.json;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      request.write(encodeRoadSpeedRequest(points));
      final response = await request.close();
      if (response.statusCode != 200) {
        final code = response.statusCode;
        // A rejected GPS trace can be replaced at the next normal poll.
        // Preserve longer waits for authentication and exhausted quotas.
        return {
          'status': 'unavailable',
          'reason': switch (code) {
            400 => 'gps_quality',
            429 => 'rate_limited',
            >= 500 => 'unavailable',
            _ => 'request_rejected',
          },
          'retryAfterSeconds': switch (code) {
            400 || >= 500 => 5,
            429 => 300,
            _ => 60,
          },
        };
      }
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk);
        if (bytes.length > roadSpeedMaxResponseBytes) {
          throw const FormatException('Road speed response too large');
        }
      }
      return decodeRoadSpeedResponse(bytes);
    } finally {
      timer.cancel();
      client.close(force: true);
      if (identical(_client, client)) _client = null;
    }
  }
}
