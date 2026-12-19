import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ccs_app/features/map/controllers/road_speed_controller.dart';
import 'package:ccs_app/features/map/data/road_speed_service.dart';
import 'package:ccs_app/features/map/models/road_speed.dart';
import 'package:ccs_app/features/map/widgets/road_speed_hud.dart';

class FakeTransport implements RoadSpeedTransport {
  final calls = <List<Map<String, Object?>>>[];
  final pending = <Completer<Map<String, dynamic>>>[];
  int cancelled = 0;
  @override
  Future<Map<String, dynamic>> lookup(List<Map<String, Object?>> points) {
    calls.add(points);
    final c = Completer<Map<String, dynamic>>();
    pending.add(c);
    return c.future;
  }

  @override
  void cancel() {
    cancelled++;
  }
}

Map<String, Object?> fix(int at, {double lat = 57.0, double heading = 0}) => {
  'at': at,
  'lat': lat,
  'lng': 24.0,
  'speed': 20.0,
  'accuracy': 4.0,
  'speedAccuracy': 1.0,
  'heading': heading,
  'headingAccuracy': 5.0,
  'mocked': false,
};
Map<String, dynamic> result(int at) => {
  'status': 'available',
  'kilometersPerHour': 50,
  'source': 'TomTom',
  'roadId': 'road',
  'sampleAt': at,
  'validUntil': at + 12000,
  'latitude': 57.0,
  'longitude': 24.0,
  'heading': 0.0,
  'applicabilityVerified': true,
  'unambiguousMatch': true,
};
void main() {
  for (final speed in [50.0, 90.0]) {
    test(
      'travelled geometry retains $speed km/h limit through network latency',
      () async {
        var at = 100000;
        final t = FakeTransport();
        final c = RoadSpeedController(
          t,
          now: () => DateTime.fromMillisecondsSinceEpoch(at),
        );
        addTearDown(c.dispose);
        for (var i = 0; i < 3; i++) {
          c.update(fix(at, lat: 57 - (2 - i) * .0002), following: true);
          at += 1000;
        }
        final sampledAt = at - 1000;
        final north = speed / 3.6 / 111320;
        c.update({
          ...fix(at, lat: 57 + north),
          'speed': speed / 3.6,
        }, following: true);
        t.pending.single.complete({
          ...result(sampledAt),
          'kilometersPerHour': speed,
          'geometryScope': 'travelled',
          'roadGeometry': [
            [24.0, 56.9996],
            [24.0, 57.0],
          ],
        });
        await Future<void>.delayed(Duration.zero);
        expect(c.limit?.kilometersPerHour, speed);
        at = sampledAt + 4000;
        c.update({
          ...fix(at, lat: 57 + north * 4),
          'speed': speed / 3.6,
        }, following: true);
        expect(c.limit?.kilometersPerHour, speed);
        at = sampledAt + 6100;
        c.update({
          ...fix(at, lat: 57 + north * 6.1),
          'speed': speed / 3.6,
        }, following: true);
        expect(c.limit?.kilometersPerHour, speed);
        at = sampledAt + 8100;
        c.update(fix(at, lat: 57 + north * 8.1), following: true);
        expect(c.limit, isNull);
      },
    );
  }

  test(
    'continuous highway drive keeps the sign during delayed refreshes and replaces changed limits',
    () async {
      var at = 100000;
      final t = FakeTransport();
      final c = RoadSpeedController(
        t,
        now: () => DateTime.fromMillisecondsSinceEpoch(at),
      );
      addTearDown(c.dispose);
      const metersPerSecond = 100 / 3.6;
      int completed = 0;
      for (var tick = 0; tick <= 310; tick++) {
        at = 100000 + tick * 100;
        final second = tick ~/ 10;
        final sample = 100000 + second * 1000 - (second.isOdd ? 10 : 0);
        final lat = 57 + (sample - 100000) / 1000 * metersPerSecond / 111320;
        c.update({
          ...fix(sample, lat: lat),
          'speed': metersPerSecond,
        }, following: true);
        if (completed < t.calls.length) {
          final last = t.calls[completed].last;
          final stamp = last['at'] as int;
          if (at - stamp >= 1500) {
            final end = last['lat'] as double;
            t.pending[completed].complete({
              ...result(stamp),
              'latitude': end,
              'kilometersPerHour': completed < 3 ? 90 : 110,
              'geometryScope': 'travelled',
              'roadGeometry': [
                [24.0, end - .00005],
                [24.0, end],
              ],
            });
            completed++;
            await Future<void>.delayed(Duration.zero);
          }
        }
        if (completed > 0) {
          expect(
            c.limit?.kilometersPerHour,
            completed <= 3 ? 90 : 110,
            reason: 'tick $tick',
          );
        }
      }
      expect(completed, 6);
    },
  );

  test(
    'short cooldown retries with the newest fix without flashing or extending expiry',
    () async {
      var at = 100000;
      final t = FakeTransport();
      final c = RoadSpeedController(
        t,
        now: () => DateTime.fromMillisecondsSinceEpoch(at),
      );
      addTearDown(c.dispose);
      void update(int ms) {
        at = ms;
        c.update(
          fix(ms, lat: 57 + (ms - 102000) * .02 / 111320),
          following: true,
        );
      }

      for (final ms in [100000, 101000, 102000]) {
        update(ms);
      }
      t.pending.first.complete({
        ...result(at),
        'geometryScope': 'travelled',
        'roadGeometry': [
          [24, 56.9996],
          [24, 57],
        ],
      });
      await Future<void>.delayed(Duration.zero);
      update(106700);
      update(107000);
      expect(t.calls.last.last['at'], 107000);
      t.pending.last.complete({
        'status': 'unavailable',
        'reason': 'cooldown',
        'retryAfterSeconds': 1,
      });
      await Future<void>.delayed(Duration.zero);
      expect(c.limit?.kilometersPerHour, 50);
      update(108000);
      expect(t.calls.length, 3);
      t.pending.last.completeError(TimeoutException('connection lost'));
      await Future<void>.delayed(Duration.zero);
      expect(c.limit?.kilometersPerHour, 50);
      update(110100);
      expect(c.limit, isNull);
      update(113000);
      expect(t.calls.length, 4);
    },
  );

  test(
    'missing or ambiguous road data keeps the displayed number without extending warnings',
    () async {
      for (final reason in ['missing_limit', 'ambiguous']) {
        var at = 100000;
        final t = FakeTransport();
        final c = RoadSpeedController(
          t,
          now: () => DateTime.fromMillisecondsSinceEpoch(at),
        );
        addTearDown(c.dispose);
        for (var i = 0; i <= 2; i++) {
          at = 100000 + i * 1000;
          c.update(fix(at), following: true);
        }
        t.pending.first.complete(result(at));
        await Future<void>.delayed(Duration.zero);
        at += 5000;
        c.update(fix(at), following: true);
        expect(c.limit, isNotNull);
        t.pending.last.complete({
          'status': 'unavailable',
          'reason': reason,
          'retryAfterSeconds': 5,
        });
        await Future<void>.delayed(Duration.zero);
        expect(c.limit, isNull);
        expect(c.lastDisplayedLimitKmh, 50);
        at += 5000;
        c.update(fix(at), following: true);
        expect(t.calls.length, 3);
        t.pending.last.complete({...result(at), 'kilometersPerHour': 70});
        await Future<void>.delayed(Duration.zero);
        expect(c.lastDisplayedLimitKmh, 70);
        at += 1000;
        c.update({...fix(at), 'speed': 0.0}, following: true);
        expect(c.lastDisplayedLimitKmh, 70);
        c.update(null, following: true);
        expect(c.limit, isNull);
        expect(c.lastDisplayedLimitKmh, 70);
        c.update(null, following: false);
        expect(c.lastDisplayedLimitKmh, isNull);
      }
    },
  );

  test(
    'travelled-tail cache rejects turns, sideways movement, reverse and unknown geometry scope',
    () async {
      for (final mode in ['turn', 'sideways', 'reverse', 'scope', 'history']) {
        var at = 100000;
        final t = FakeTransport();
        final c = RoadSpeedController(
          t,
          now: () => DateTime.fromMillisecondsSinceEpoch(at),
        );
        addTearDown(c.dispose);
        for (var i = 0; i < 3; i++) {
          c.update(fix(at, lat: 57 - (2 - i) * .0002), following: true);
          at += 1000;
        }
        final sampledAt = at - 1000;
        if (mode == 'history') {
          c.update({...fix(at, lat: 57.0002), 'lng': 24.0005}, following: true);
          at += 1000;
        }
        c.update({
          ...fix(
            at,
            lat: 57.0003,
            heading: mode == 'turn'
                ? 90
                : mode == 'reverse'
                ? 180
                : 0,
          ),
          if (mode == 'sideways') 'lng': 24.0005,
        }, following: true);
        t.pending.single.complete({
          ...result(sampledAt),
          if (mode != 'scope') 'geometryScope': 'travelled',
          'roadGeometry': [
            [24.0, 56.9996],
            [24.0, 57.0],
          ],
        });
        await Future<void>.delayed(Duration.zero);
        expect(c.limit, isNull, reason: mode);
      }
    },
  );

  test('five-second GPS gaps do not erase the trace before lookup', () async {
    var at = 100000;
    final t = FakeTransport();
    final c = RoadSpeedController(
      t,
      now: () => DateTime.fromMillisecondsSinceEpoch(at),
    );
    addTearDown(c.dispose);
    for (var i = 0; i < 3; i++) {
      final p = {
        ...fix(at),
        'heading': -1.0,
        'headingAccuracy': -1.0,
        'accuracy': 20.0,
      };
      c.update(p, following: true);
      if (i < 2) {
        at += 5100;
        c.update(p, following: true);
        expect(c.speedKmh, isNull);
        expect(c.limit, isNull);
      }
    }
    expect(t.calls.length, 1);
    expect(t.calls.single.length, 3);
    t.pending.single.complete(result(at));
    await Future<void>.delayed(Duration.zero);
    expect(c.limit?.kilometersPerHour, 50);
    c.pause();
    at += 1000;
    c.update(fix(at), following: true);
    expect(t.calls.length, 1);
  });

  test(
    'uncertain heading still requests; moving along matched geometry retains limit',
    () async {
      var at = 100000;
      final t = FakeTransport();
      final c = RoadSpeedController(
        t,
        now: () => DateTime.fromMillisecondsSinceEpoch(at),
      );
      addTearDown(c.dispose);
      for (var i = 0; i < 3; i++) {
        c.update({...fix(at), 'headingAccuracy': 60.0}, following: true);
        at += 1000;
      }
      expect(t.calls.length, 1);
      c.update({
        ...fix(at, lat: 57.0003),
        'headingAccuracy': 60.0,
      }, following: true);
      t.pending.single.complete({
        ...result(at - 1000),
        'roadGeometry': [
          [24.0, 57.0],
          [24.0, 57.002],
        ],
      });
      await Future<void>.delayed(Duration.zero);
      expect(c.limit?.kilometersPerHour, 50);
      at += 1000;
      c.update({...fix(at, lat: 57.0005), 'lng': 24.001}, following: true);
      expect(c.limit, isNull);
    },
  );

  testWidgets('HUD fades both directions across the speed threshold', (
    tester,
  ) async {
    Future<void> speed(double value) =>
        tester.pumpWidget(MaterialApp(home: RoadSpeedHud(speedKmh: value)));
    await speed(5);
    await speed(20);
    await tester.pump(const Duration(milliseconds: 140));
    final entering = tester.widgetList<FadeTransition>(
      find.byType(FadeTransition),
    );
    expect(
      entering.any((f) => f.opacity.value > 0 && f.opacity.value < 1),
      isTrue,
    );
    await tester.pumpAndSettle();
    await speed(5);
    await tester.pump(const Duration(milliseconds: 140));
    expect(find.text('km/h'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('km/h'), findsNothing);
  });
  test(
    'buffers GPS only during Follow, throttles and accepts fresh confirmed limit',
    () async {
      var at = 100000;
      final t = FakeTransport(), c = RoadSpeedController(FakeTransport());
      c.dispose();
      final controller = RoadSpeedController(
        t,
        now: () => DateTime.fromMillisecondsSinceEpoch(at),
      );
      addTearDown(controller.dispose);
      controller.update(fix(at), following: false);
      expect(t.calls, isEmpty);
      for (var i = 0; i < 3; i++) {
        controller.update(fix(at), following: true);
        at += 1000;
      }
      expect(t.calls.length, 1);
      expect(t.calls.single.length, 3);
      expect(controller.speedKmh, 72);
      t.pending.single.complete(result(at - 1000));
      await Future<void>.delayed(Duration.zero);
      expect(controller.limit?.kilometersPerHour, 50);
      expect(
        controller.limit!.isOverspeed(
          controller.speedKmh,
          DateTime.fromMillisecondsSinceEpoch(at),
        ),
        isTrue,
      );
      controller.update(fix(at), following: true);
      expect(t.calls.length, 1);
      controller.update(fix(at, lat: 57.001), following: true);
      expect(controller.limit, isNull);
    },
  );
  test('turns, stale and poor GPS clear limit; failure backs off', () async {
    var at = 100000;
    final t = FakeTransport();
    final c = RoadSpeedController(
      t,
      now: () => DateTime.fromMillisecondsSinceEpoch(at),
    );
    addTearDown(c.dispose);
    for (var i = 0; i < 3; i++) {
      c.update(fix(at), following: true);
      at += 1000;
    }
    t.pending.single.complete(result(at - 1000));
    await Future<void>.delayed(Duration.zero);
    c.update(fix(at, heading: 90), following: true);
    expect(c.limit, isNull);
    at += 6000;
    c.update(fix(at - 6000), following: true);
    expect(c.speedKmh, isNull);
    expect(c.limit, isNull);
    c.update({...fix(at), 'accuracy': 40.0}, following: true);
    expect(t.calls.length, 1);
    for (var i = 0; i < 3; i++) {
      c.update(fix(at), following: true);
      at += 1000;
    }
    expect(t.calls.length, 2);
    t.pending.last.complete({'status': 'unavailable', 'retryAfterSeconds': 60});
    await Future<void>.delayed(Duration.zero);
    at += 10000;
    c.update(fix(at), following: true);
    expect(t.calls.length, 2);
  });
  test(
    'exit/background cancels pending result; out-of-order and delayed data cannot restore it',
    () async {
      var at = 100000;
      final t = FakeTransport();
      final c = RoadSpeedController(
        t,
        now: () => DateTime.fromMillisecondsSinceEpoch(at),
      );
      addTearDown(c.dispose);
      for (var i = 0; i < 3; i++) {
        c.update(fix(at), following: true);
        at += 1000;
      }
      c.pause();
      expect(t.cancelled, 1);
      t.pending.single.complete(result(at - 1000));
      await Future<void>.delayed(Duration.zero);
      expect(c.limit, isNull);
      expect(c.speedKmh, isNull);
      at += 5000;
      for (var i = 0; i < 3; i++) {
        c.update(fix(at), following: true);
        at += 1000;
      }
      t.pending.last.complete(result(at - 2000));
      await Future<void>.delayed(Duration.zero);
      expect(c.limit, isNull);
    },
  );
  testWidgets(
    'HUD keeps the last sign through gaps and colors only confirmed overspeed',
    (tester) async {
      final now = DateTime.now();
      ApplicableRoadLimit limit(DateTime expiry) => ApplicableRoadLimit(
        kilometersPerHour: 50,
        validUntil: expiry,
        source: 'TomTom',
        roadId: 'road',
        applicabilityVerified: true,
        unambiguousMatch: true,
      );
      Future<void> pump(ApplicableRoadLimit? l, double? speed, {int? last}) =>
          tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: RoadSpeedHud(
                  speedKmh: speed,
                  limit: l,
                  lastDisplayedLimitKmh: last,
                ),
              ),
            ),
          );
      await pump(null, 72);
      expect(find.text('—'), findsNothing);
      expect(find.text('50'), findsNothing);
      expect(
        tester.widget<Text>(find.text('72')).style?.color,
        isNot(Colors.red),
      );
      await pump(limit(now.add(const Duration(seconds: 30))), 72);
      expect(find.text('50'), findsOneWidget);
      expect(tester.widget<Text>(find.text('72')).style?.color, Colors.red);
      await pump(limit(now.subtract(const Duration(seconds: 1))), 72, last: 50);
      expect(find.text('—'), findsNothing);
      expect(find.text('50'), findsOneWidget);
      expect(find.byIcon(Icons.history), findsOneWidget);
      await pump(null, 72, last: 50);
      expect(find.text('50'), findsOneWidget);
      expect(find.text('—'), findsNothing);
      expect(
        tester.widget<Text>(find.text('72')).style?.color,
        isNot(Colors.red),
      );
      await pump(limit(now.add(const Duration(seconds: 30))), 72, last: 30);
      expect(find.text('50'), findsOneWidget);
      expect(find.text('30'), findsNothing);
      expect(find.byIcon(Icons.history), findsNothing);
      await pump(null, null, last: 50);
      await tester.pumpAndSettle();
      expect(find.text('—'), findsNothing);
      expect(find.text('km/h'), findsNothing);
    },
  );
}
