import 'package:flutter/material.dart';
import '../models/road_speed.dart';

class RoadSpeedHud extends StatelessWidget {
  const RoadSpeedHud({
    super.key,
    this.speedKmh,
    this.limit,
    this.lastDisplayedLimitKmh,
  });
  final double? speedKmh;
  final ApplicableRoadLimit? limit;
  final int? lastDisplayedLimitKmh;
  @override
  Widget build(BuildContext context) {
    final visible = RoadGpsSpeed.showHud(speedKmh);
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 280),
      reverseDuration: const Duration(milliseconds: 280),
      child: visible
          ? _panel(context)
          : const SizedBox.shrink(key: ValueKey('hidden-speed')),
    );
  }

  Widget _panel(BuildContext context) {
    final now = DateTime.now();
    final valid = limit?.usableAt(now) == true;
    final speeding = valid && limit!.isOverspeed(speedKmh, now);
    final number = valid
        ? limit!.kilometersPerHour.round()
        : lastDisplayedLimitKmh;
    final description = valid ? 'Road speed limit' : 'Last known speed limit';
    final current = speedKmh!.round();
    return Semantics(
      key: const ValueKey('visible-speed'),
      label:
          '${number == null ? "" : "$description $number. "}GPS speed $current kilometers per hour',
      child: Material(
        color: Theme.of(context).colorScheme.surface,
        elevation: 3,
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (number != null) ...[
                Tooltip(
                  message: valid
                      ? '$description · ${limit!.source}'
                      : description,
                  child: Stack(
                    alignment: Alignment.bottomRight,
                    children: [
                      Container(
                        width: 44,
                        height: 44,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: Colors.white,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.red, width: 3),
                        ),
                        child: Text(
                          '$number',
                          style: const TextStyle(
                            color: Colors.black,
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      if (!valid)
                        const CircleAvatar(
                          radius: 8,
                          backgroundColor: Color(0xff303641),
                          child: Icon(
                            Icons.history,
                            size: 13,
                            color: Colors.white,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '$current',
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w700,
                      color: speeding
                          ? Colors.red
                          : Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                  const Text('km/h', style: TextStyle(fontSize: 10)),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
