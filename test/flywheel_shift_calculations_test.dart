import 'package:flutter_test/flutter_test.dart';
import 'package:wellwerks/services/flywheel_shift_service.dart';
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

  test('reference photo readings produce the supplied one-hour rates', () {
    final schedule =
        FlywheelSchedule.upcoming(DateTime(2026, 12, 14, 4, 30), 5, 0);
    final first = FlywheelWellDraft(
      previous: {
        'Oil meter': '153',
        'Water meter': '19763',
        'Sales gas meter': '4582',
        'Injection cumulative': '4732',
      },
      current: {
        'Oil meter': '156',
        'Water meter': '19959',
        'Sales gas meter': '4638',
        'Injection cumulative': '4785',
      },
    );
    final second = FlywheelWellDraft(
      injectionSource: 'Today Total',
      previous: {
        'Oil meter': '38',
        'Water meter': '17250',
        'Sales gas meter': '4051',
        'Injection today': '478',
      },
      current: {
        'Oil meter': '38',
        'Water meter': '17439',
        'Sales gas meter': '4105',
        'Injection today': '526',
      },
    );
    expect([
      first.rate('Oil meter', schedule).value,
      first.rate('Water meter', schedule).value,
      first.rate('Sales gas meter', schedule, gas: true).value,
      first.injectionRate(schedule).value,
      first.buybackRate(schedule).value,
    ], [
      3,
      196,
      1344,
      1272,
      1272
    ]);
    expect([
      second.rate('Oil meter', schedule).value,
      second.rate('Water meter', schedule).value,
      second.rate('Sales gas meter', schedule, gas: true).value,
      second.injectionRate(schedule).value,
      second.buybackRate(schedule).value,
    ], [
      0,
      189,
      1296,
      1152,
      1152
    ]);
  });

  test('Build 319 reference accumulators produce the supplied rates', () {
    final schedule =
        FlywheelSchedule.upcoming(DateTime(2026, 12, 14, 4, 30), 5, 0);
    final wells = [
      FlywheelWellDraft(
        previous: {
          'Oil meter': '330',
          'Water meter': '27793',
          'Sales gas meter': '7230',
          'Injection cumulative': '7158'
        },
        current: {
          'Oil meter': '335',
          'Water meter': '27968',
          'Sales gas meter': '7294',
          'Injection cumulative': '7217'
        },
      ),
      FlywheelWellDraft(
        injectionSource: 'Today Total',
        previous: {
          'Oil meter': '200',
          'Water meter': '24538',
          'Sales gas meter': '6411',
          'Injection today': '317',
          'Injection cumulative': '66'
        },
        current: {
          'Oil meter': '206',
          'Water meter': '24711',
          'Sales gas meter': '6479',
          'Injection today': '377',
          'Injection cumulative': '66'
        },
      ),
    ];
    List<double?> rates(FlywheelWellDraft well) => [
          well.rate('Oil meter', schedule).value,
          well.rate('Water meter', schedule).value,
          well.rate('Sales gas meter', schedule, gas: true).value,
          well.injectionRate(schedule).value,
          well.buybackRate(schedule).value,
        ];
    expect(rates(wells[0]), [5, 175, 1536, 1416, 1416]);
    expect(rates(wells[1]), [6, 173, 1632, 1440, 1440]);
  });
}
