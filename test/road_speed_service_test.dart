import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:ccs_app/features/map/data/road_speed_service.dart';

void main() {
  test('a maximum supported road geometry survives the transport', () {
    final body = {
      'status': 'available',
      'kilometersPerHour': 50,
      'roadGeometry': List.generate(
        2048,
        (i) => [23.8 + i * .0000001, 56.97 + i * .0000001],
      ),
    };
    final bytes = utf8.encode(jsonEncode(body));
    expect(bytes.length, greaterThan(16384));
    expect(bytes.length, lessThan(roadSpeedMaxResponseBytes));
    expect(
      decodeRoadSpeedResponse(bytes)['roadGeometry'],
      body['roadGeometry'],
    );
  });

  test('responses remain bounded and malformed geometry is rejected', () {
    expect(
      () => decodeRoadSpeedResponse(
        List.filled(roadSpeedMaxResponseBytes + 1, 32),
      ),
      throwsFormatException,
    );
    for (final geometry in [
      'wrong',
      List.filled(2049, [23.8, 56.97]),
      [
        [23.8, 56.97],
        [181, 56.97],
      ],
      [
        [23.8, 56.97],
        [23.8, 'wrong'],
      ],
      [
        [23.8, 56.97],
        [23.8],
      ],
    ]) {
      expect(
        () => decodeRoadSpeedResponse(
          utf8.encode(jsonEncode({'roadGeometry': geometry})),
        ),
        throwsFormatException,
      );
    }
    expect(
      decodeRoadSpeedResponse(
        utf8.encode('{"status":"unavailable","reason":"missing_limit"}'),
      )['reason'],
      'missing_limit',
    );
  });

  test('unknown device course is omitted without changing measured GPS', () {
    for (final heading in [double.nan, double.infinity, -1.0, 360.0]) {
      final original = <String, Object?>{
        'lat': 56.97,
        'lng': 23.8,
        'at': 1000,
        'speed': 10.0,
        'heading': heading,
        'headingAccuracy': 5.0,
      };
      final point =
          (jsonDecode(encodeRoadSpeedRequest([original]))['points'] as List)
              .single;
      expect(point.containsKey('heading'), false);
      expect(point.containsKey('headingAccuracy'), false);
      expect(point['lat'], original['lat']);
      expect(point['at'], original['at']);
      expect(original.containsKey('heading'), true);
    }
    for (final accuracy in [double.nan, double.infinity, -1.0]) {
      final point =
          (jsonDecode(
                    encodeRoadSpeedRequest([
                      {'heading': 90.0, 'headingAccuracy': accuracy},
                    ]),
                  )['points']
                  as List)
              .single;
      expect(point.containsKey('heading'), false);
    }
    final point =
        (jsonDecode(
                  encodeRoadSpeedRequest([
                    {'heading': 90.0, 'headingAccuracy': 5.0},
                  ]),
                )['points']
                as List)
            .single;
    expect(point['heading'], 90);
    expect(point['headingAccuracy'], 5);
  });
}
