class FlywheelSchedule {
  const FlywheelSchedule(this.report, this.previous, this.current);

  final DateTime report;
  final DateTime previous;
  final DateTime current;

  factory FlywheelSchedule.upcoming(DateTime now, int hour, int minute) {
    var report = DateTime(now.year, now.month, now.day, hour);
    if (!report.isAfter(now)) {
      report = DateTime(now.year, now.month, now.day + 1, hour);
    }
    final previousHour = report.subtract(const Duration(hours: 2));
    final currentHour = report.subtract(const Duration(hours: 1));
    return FlywheelSchedule(
      report,
      DateTime(previousHour.year, previousHour.month, previousHour.day,
          previousHour.hour, minute),
      DateTime(currentHour.year, currentHour.month, currentHour.day,
          currentHour.hour, minute),
    );
  }
}

class FlywheelRate {
  const FlywheelRate(this.value, this.warning);
  final double? value;
  final String? warning;
}

FlywheelRate calculateFlywheelRate({
  required double? previous,
  required double? current,
  required DateTime previousTime,
  required DateTime currentTime,
  bool gas = false,
  bool todayTotal = false,
  double? yesterdayTotal,
}) {
  if (previous == null || current == null) {
    return const FlywheelRate(null, 'Missing meter reading');
  }
  if (!previous.isFinite ||
      !current.isFinite ||
      (yesterdayTotal != null && !yesterdayTotal.isFinite)) {
    return const FlywheelRate(null, 'Invalid meter reading');
  }
  final hours = currentTime.difference(previousTime).inSeconds / 3600;
  if (hours <= 0) return const FlywheelRate(null, 'Check reading times');
  var difference = current - previous;
  if (todayTotal) {
    final previousDay =
        DateTime.utc(previousTime.year, previousTime.month, previousTime.day);
    final currentDay =
        DateTime.utc(currentTime.year, currentTime.month, currentTime.day);
    if (previousDay != currentDay) {
      if (currentDay.difference(previousDay).inDays != 1 ||
          yesterdayTotal == null ||
          previous < 0 ||
          current < 0 ||
          yesterdayTotal < previous) {
        return const FlywheelRate(null, 'Daily reset requires manual review');
      }
      difference = yesterdayTotal - previous + current;
    }
  }
  return FlywheelRate(difference / hours * (gas ? 24 : 1),
      difference < 0 ? 'Negative difference: check for meter reset' : null);
}
