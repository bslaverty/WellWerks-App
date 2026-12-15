import 'package:flutter_test/flutter_test.dart';
import 'package:wellwerks/utils/flywheel_shift_calculations.dart';

void main() {
  test('upcoming report uses the preceding two reading hours', () {
    final schedule =
        FlywheelSchedule.upcoming(DateTime(2026, 12, 14, 4, 30), 5, 10);
    expect(schedule.report, DateTime(2026, 12, 14, 5));
    expect(schedule.previous, DateTime(2026, 12, 14, 3, 10));
    expect(schedule.current, DateTime(2026, 12, 14, 4, 10));
  });
  test('schedule crosses midnight', () {
    final schedule =
        FlywheelSchedule.upcoming(DateTime(2026, 12, 14, 23), 0, 10);
    expect(schedule.report, DateTime(2026, 12, 15));
    expect(schedule.previous, DateTime(2026, 12, 14, 22, 10));
    expect(schedule.current, DateTime(2026, 12, 14, 23, 10));
  });
  test('preserves negative values and calculates gas per day', () {
    final result = calculateFlywheelRate(
        previous: -100,
        current: -50,
        previousTime: DateTime(2026),
        currentTime: DateTime(2026, 1, 1, 1),
        gas: true);
    expect(result.value, 1200);
    expect(result.warning, isNull);
  });
  test('daily reset requires supporting yesterday total', () {
    final previous = DateTime(2026, 1, 1, 23);
    final current = DateTime(2026, 1, 2);
    expect(
        calculateFlywheelRate(
                previous: 90,
                current: 5,
                previousTime: previous,
                currentTime: current,
                todayTotal: true)
            .value,
        isNull);
    expect(
        calculateFlywheelRate(
                previous: 90,
                current: 5,
                previousTime: previous,
                currentTime: current,
                todayTotal: true,
                yesterdayTotal: 100)
            .value,
        15);
  });
}
