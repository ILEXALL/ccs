import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import '../data/road_speed_service.dart';
import '../models/road_speed.dart';

/// A short in-memory trace; never persisted. No requests outside active Follow.
class RoadSpeedController extends ChangeNotifier {
  RoadSpeedController(this.transport, {DateTime Function()? now})
    : now = now ?? DateTime.now;
  final RoadSpeedTransport transport;
  final DateTime Function() now;
  final List<Map<String, Object?>> _points = [];
  Map<String, Object?>? _latest;
  Map<String, dynamic>? _matched;
  ApplicableRoadLimit? limit;
  // Display only. Never reuse this number for road matching or speed alerts.
  int? _lastDisplayedLimitKmh;
  int? get lastDisplayedLimitKmh => _lastDisplayedLimitKmh;
  double? speedKmh;
  bool _busy = false, _disposed = false;
  int _generation = 0, _nextRequestAt = 0;
  int? _lastRequestedSample;
  int _networkFailures = 0;
  static const _pollMs = 5000;
  static double separation(num lat1, num lng1, num lat2, num lng2) {
    const r = math.pi / 180;
    final p = (lat2 - lat1) * r, q = (lng2 - lng1) * r;
    return 12742000 *
        math.asin(
          math.min(
            1,
            math.sqrt(
              math.pow(math.sin(p / 2), 2) +
                  math.cos(lat1 * r) *
                      math.cos(lat2 * r) *
                      math.pow(math.sin(q / 2), 2),
            ),
          ),
        );
  }

  bool _quality(Map<String, Object?> p) =>
      ['lat', 'lng'].every((k) => p[k] is num && (p[k] as num).isFinite) &&
      (p['lat'] as num).abs() <= 85 &&
      (p['lng'] as num).abs() <= 180 &&
      (p['accuracy'] as num) <= 25;

  bool _hasCourse(Map<String, Object?> p) {
    final heading = p['heading'], accuracy = p['headingAccuracy'];
    return heading is num &&
        heading.isFinite &&
        heading >= 0 &&
        heading < 360 &&
        accuracy is num &&
        accuracy.isFinite &&
        accuracy >= 0 &&
        accuracy <= 20;
  }

  bool _stillApplies(Map<String, dynamic> result, Map<String, Object?> fix) {
    final at = result['sampleAt'],
        until = result['validUntil'],
        lat = result['latitude'],
        lng = result['longitude'],
        heading = result['heading'];
    if ([at, until, lat, lng, heading].any((v) => v is! num || !v.isFinite)) {
      return false;
    }
    final age = now().millisecondsSinceEpoch - (at as num);
    return (fix['at'] as num) >= at &&
        age >= 0 &&
        age < 12000 &&
        (until as num) > now().millisecondsSinceEpoch &&
        _onMatchedRoad(result, fix, lat as num, lng as num) &&
        (!_hasCourse(fix) ||
            (((fix['heading'] as num) - (heading as num) + 540) % 360 - 180)
                    .abs() <=
                25);
  }

  bool _onMatchedRoad(
    Map<String, dynamic> result,
    Map<String, Object?> fix,
    num lat,
    num lng,
  ) {
    final moved = separation(lat, lng, fix['lat'] as num, fix['lng'] as num);
    if (moved <= 10) return true;
    // Prefer the actual matched geometry. The separately bounded travelled-tail
    // case below bridges request latency without using a larger radius.
    final line = result['roadGeometry'];
    if (line is! List || line.length < 2 || line.length > 2048 || moved > 250) {
      return false;
    }
    final latitude = (fix['lat'] as num).toDouble();
    final longitude = (fix['lng'] as num).toDouble();
    final scaleX = 111320 * math.cos(latitude * math.pi / 180);
    for (var i = 1; i < line.length; i++) {
      final a = line[i - 1], b = line[i];
      if (a is! List ||
          b is! List ||
          a.length != 2 ||
          b.length != 2 ||
          [...a, ...b].any((v) => v is! num || !v.isFinite)) {
        continue;
      }
      final ax = ((a[0] as num) - longitude) * scaleX;
      final ay = ((a[1] as num) - latitude) * 111320;
      final dx = ((b[0] as num) - (a[0] as num)) * scaleX;
      final dy = ((b[1] as num) - (a[1] as num)) * 111320;
      final length = dx * dx + dy * dy;
      final t = length == 0
          ? 0.0
          : (-(ax * dx + ay * dy) / length).clamp(0.0, 1.0);
      if (math.sqrt(math.pow(ax + t * dx, 2) + math.pow(ay + t * dy, 2)) <=
          10) {
        return true;
      }
    }
    return _withinTravelledTailCorridor(result, fix, line);
  }

  bool _withinTravelledTailCorridor(
    Map<String, dynamic> result,
    Map<String, Object?> fix,
    List<dynamic> line,
  ) {
    // Snap to Roads returns the travelled part of a road, ending at the last
    // submitted sample. That endpoint is not a road/limit boundary. Retain the
    // last confirmed limit briefly while the next request is in flight, only
    // when measured GPS continues forward in the same narrow corridor.
    final sampleAt = result['sampleAt'] as num;
    // Five seconds between polls plus up to three seconds for GPS sampling
    // and transport. The provider expiry and direction checks still apply.
    if (result['geometryScope'] != 'travelled' ||
        now().millisecondsSinceEpoch - sampleAt > _pollMs + 3000) {
      return false;
    }
    final tail = line.last;
    if (tail is! List ||
        tail.length != 2 ||
        tail.any((v) => v is! num || !v.isFinite)) {
      return false;
    }
    final tailLat = (tail[1] as num).toDouble();
    final tailLng = (tail[0] as num).toDouble();
    final scaleX = 111320 * math.cos(tailLat * math.pi / 180);
    double? east, north;
    for (final previous in line.reversed.skip(1)) {
      if (previous is! List ||
          previous.length != 2 ||
          previous.any((v) => v is! num || !v.isFinite)) {
        return false;
      }
      final dx = (tailLng - (previous[0] as num)) * scaleX;
      final dy = (tailLat - (previous[1] as num)) * 111320;
      final distance = math.sqrt(dx * dx + dy * dy);
      // The final road piece may start just before the last GPS fix.
      // A short piece still needs to agree with the verified trace bearing.
      if (distance >= 3) {
        east = dx / distance;
        north = dy / distance;
        if (distance >= 10) break;
      }
    }
    if (east == null || north == null) return false;
    final heading = (math.atan2(east, north) * 180 / math.pi + 360) % 360;
    double difference(num a, num b) =>
        ((a - b + 540) % 360 - 180).abs().toDouble();
    if (difference(heading, result['heading'] as num) > 25) return false;
    var previousAlong = 0.0;
    final samples = [
      ..._points.where(
        (p) =>
            (p['at'] as num) > sampleAt &&
            (p['at'] as num) < (fix['at'] as num),
      ),
      fix,
    ];
    for (final point in samples) {
      final dx = ((point['lng'] as num) - tailLng) * scaleX;
      final dy = ((point['lat'] as num) - tailLat) * 111320;
      final along = dx * east + dy * north;
      final across = (dx * north - dy * east).abs();
      if (along < -2 ||
          along > 220 ||
          across > 10 ||
          along < previousAlong - 2 ||
          (_hasCourse(point) &&
              difference(point['heading'] as num, heading) > 25)) {
        return false;
      }
      previousAlong = along;
    }
    // If course is unavailable, displacement from the raw matched sample must
    // corroborate the same forward direction; no predicted positions are used.
    final dx = ((fix['lng'] as num) - (result['longitude'] as num)) * scaleX;
    final dy = ((fix['lat'] as num) - (result['latitude'] as num)) * 111320;
    final course = (math.atan2(dx, dy) * 180 / math.pi + 360) % 360;
    return difference(course, heading) <= 25;
  }

  void update(Map? raw, {required bool following}) {
    if (_disposed) return;
    if (!following) {
      pause();
      return;
    }
    final oldSpeed = speedKmh, oldLimit = limit;
    speedKmh = RoadGpsSpeed.kilometersPerHour(raw, now());
    final fix = raw == null ? null : Map<String, Object?>.from(raw);
    if (speedKmh == null || fix == null || !_quality(fix)) {
      _latest = null;
      // A phone may deliver fixes just over five seconds apart. Hiding a stale
      // speed must not erase the three-sample trace before a lookup can start.
      // Keep only recent, previously accepted raw GPS; never add predictions.
      _points.removeWhere(
        (p) => now().millisecondsSinceEpoch - (p['at'] as num) > 30000,
      );
      limit = null;
      _matched = null;
      if (_busy) {
        _generation++;
        _busy = false;
        transport.cancel();
      }
    } else {
      _latest = fix;
      if (_matched != null && !_stillApplies(_matched!, fix)) {
        limit = null;
        _matched = null;
      }
      final at = (fix['at'] as num).toInt(),
          time = now().millisecondsSinceEpoch;
      _points.removeWhere((p) => time - (p['at'] as num) > 30000);
      if (_points.isNotEmpty &&
          (at < (_points.last['at'] as num) ||
              at - (_points.last['at'] as num) > 10000)) {
        _points.clear();
      }
      // Nominal one-second GPS intervals often alternate 990 and 1010 ms.
      if (_points.isEmpty || at - (_points.last['at'] as num) >= 800) {
        _points.add(fix);
      }
      while (_points.length > 12) {
        _points.removeAt(0);
      }
      if (!_busy &&
          time >= _nextRequestAt &&
          at != _lastRequestedSample &&
          time - at <= 2000 &&
          _points.length >= 3 &&
          at - (_points.first['at'] as num) >= 2000 &&
          speedKmh! >= 7.2) {
        // Always end the request at the latest real fix, even when it fell
        // between buffered samples. Allow for transit within the server's 30s window.
        final trace = _points
            .where((p) => time - (p['at'] as num) <= 25000)
            .toList();
        if (trace.isNotEmpty && trace.last['at'] != at) {
          trace.add(fix);
          if (trace.length > 12) trace.removeAt(0);
        }
        if (trace.length >= 3 && at - (trace.first['at'] as num) >= 2000) {
          _busy = true;
          _lastRequestedSample = at;
          _nextRequestAt = time + _pollMs;
          unawaited(_lookup(trace, _generation));
        }
      }
    }
    if (oldSpeed != speedKmh || oldLimit != limit) _publish();
  }

  void _publish() {
    if (RoadGpsSpeed.showHud(speedKmh) && limit?.usableAt(now()) == true) {
      _lastDisplayedLimitKmh = limit!.kilometersPerHour.round();
    }
    notifyListeners();
  }

  void _transientFailure({int? cooldownSeconds}) {
    final fix = _latest;
    if (fix == null || _matched == null || !_stillApplies(_matched!, fix)) {
      limit = null;
      _matched = null;
    }
    // Never refresh the original expiry on a failed lookup.
    final time = now().millisecondsSinceEpoch;
    if (cooldownSeconds != null) {
      _nextRequestAt = time + cooldownSeconds.clamp(1, 5) * 1000;
    } else {
      _networkFailures = math.min(4, _networkFailures + 1);
      if (_networkFailures > 1) {
        _nextRequestAt = time + (_pollMs << (_networkFailures - 2));
      }
    }
  }

  Future<void> _lookup(
    List<Map<String, Object?>> points,
    int generation,
  ) async {
    try {
      final result = await transport.lookup(points);
      if (_disposed || generation != _generation) return;
      final retry = result['retryAfterSeconds'];
      final reason = result['reason'];
      if (reason != 'unavailable') _networkFailures = 0;
      if (result['status'] == 'unavailable' &&
          reason == 'cooldown' &&
          retry is int) {
        _transientFailure(cooldownSeconds: retry);
      } else if (result['status'] == 'unavailable' && reason == 'unavailable') {
        _transientFailure();
      } else if (result['status'] != 'available') {
        limit = null;
        _matched = null;
        // Ambiguity or a missing limit disables warnings immediately.
        // A fresh trace can resolve it on the next regular poll.
        if (retry is num && retry > 5) {
          _nextRequestAt =
              now().millisecondsSinceEpoch + retry.clamp(5, 300).toInt() * 1000;
        }
      } else {
        final n = result['kilometersPerHour'];
        final fix = _latest;
        if (fix != null &&
            _stillApplies(result, fix) &&
            n is num &&
            n.isFinite &&
            n > 0 &&
            n <= 250 &&
            result['sampleAt'] == points.last['at'] &&
            result['source'] == 'TomTom' &&
            result['roadId'] is String &&
            (result['roadId'] as String).isNotEmpty &&
            result['applicabilityVerified'] == true &&
            result['unambiguousMatch'] == true) {
          _matched = result;
          limit = ApplicableRoadLimit(
            kilometersPerHour: n.toDouble(),
            validUntil: DateTime.fromMillisecondsSinceEpoch(
              (result['validUntil'] as num).toInt(),
            ),
            source: 'TomTom',
            roadId: result['roadId'] as String,
            applicabilityVerified: true,
            unambiguousMatch: true,
          );
        } else {
          limit = null;
          _matched = null;
        }
      }
      _publish();
    } catch (error) {
      if (!_disposed && generation == _generation) {
        if (error is FormatException) {
          limit = null;
          _matched = null;
        }
        _transientFailure();
        _publish();
      }
    } finally {
      if (generation == _generation) _busy = false;
    }
  }

  void pause() {
    final changed =
        speedKmh != null || limit != null || _lastDisplayedLimitKmh != null;
    _lastDisplayedLimitKmh = null;
    if (_busy || _points.isNotEmpty) {
      _generation++;
      transport.cancel();
    }
    _busy = false;
    _points.clear();
    _lastRequestedSample = null;
    _networkFailures = 0;
    _latest = null;
    _matched = null;
    speedKmh = null;
    limit = null;
    if (changed && !_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    pause();
    transport.cancel();
    super.dispose();
  }
}
