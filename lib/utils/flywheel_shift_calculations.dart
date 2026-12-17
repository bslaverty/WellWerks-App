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

FlywheelRate calculateFlywheelInjectionRate({
  required double? previousToday,
  required double? currentToday,
  required double? currentYesterday,
  required DateTime previousTime,
  required DateTime currentTime,
  required int? resetMinute,
  bool resetConfirmed = false,
}) {
  if (previousToday == null || currentToday == null) {
    return const FlywheelRate(null, 'Missing injection Today reading');
  }
  if (!previousToday.isFinite ||
      !currentToday.isFinite ||
      previousToday < 0 ||
      currentToday < 0) {
    return const FlywheelRate(null, 'Invalid injection daily reading: review');
  }
  final elapsed = currentTime.difference(previousTime);
  if (elapsed.inSeconds <= 0 || previousTime.isUtc != currentTime.isUtc) {
    return const FlywheelRate(null, 'Check reading times');
  }
  if (resetMinute == null || resetMinute < 0 || resetMinute >= 1440) {
    return const FlywheelRate(null, 'Set the injection meter reset time');
  }
  final firstDay =
      DateTime.utc(previousTime.year, previousTime.month, previousTime.day);
  final lastDay =
      DateTime.utc(currentTime.year, currentTime.month, currentTime.day);
  final calendarDays = lastDay.difference(firstDay).inDays;
  if (calendarDays < 0 ||
      calendarDays > 2 ||
      elapsed >= const Duration(hours: 48)) {
    return const FlywheelRate(
        null, 'Multiple-day interval: review injection readings');
  }

  bool repeatedLocalTime(DateTime time) {
    if (time.isUtc) return false;
    bool sameWallTime(DateTime other) =>
        time.year == other.year &&
        time.month == other.month &&
        time.day == other.day &&
        time.hour == other.hour &&
        time.minute == other.minute;
    return sameWallTime(time.subtract(const Duration(hours: 1))) ||
        sameWallTime(time.add(const Duration(hours: 1)));
  }

  if (repeatedLocalTime(previousTime) || repeatedLocalTime(currentTime)) {
    return const FlywheelRate(
        null, 'Ambiguous reading time: review injection reset');
  }
  var resets = 0;
  for (var day = 0; day <= calendarDays; day++) {
    final date = firstDay.add(Duration(days: day));
    final hour = resetMinute ~/ 60;
    final minute = resetMinute % 60;
    final boundary = previousTime.isUtc
        ? DateTime.utc(date.year, date.month, date.day, hour, minute)
        : DateTime(date.year, date.month, date.day, hour, minute);
    if (boundary.hour != hour ||
        boundary.minute != minute ||
        repeatedLocalTime(boundary)) {
      return const FlywheelRate(null, 'Ambiguous injection reset time: review');
    }
    if (boundary.isAfter(previousTime) && !boundary.isAfter(currentTime)) {
      resets++;
    }
  }
  if (resets > 1) {
    return const FlywheelRate(
        null, 'Multiple injection resets: review readings');
  }
  double difference;
  if (resets == 1) {
    if (currentYesterday == null ||
        !currentYesterday.isFinite ||
        currentYesterday < previousToday) {
      return const FlywheelRate(
          null, 'Injection reset requires Yesterday reading and review');
    }
    if (!resetConfirmed) {
      return const FlywheelRate(
          null, 'Confirm the injection meter reset occurred');
    }
    difference = currentYesterday - previousToday + currentToday;
  } else {
    difference = currentToday - previousToday;
    if (difference < 0) {
      return const FlywheelRate(
          null, 'Negative injection difference: review reset');
    }
  }
  return FlywheelRate(difference / (elapsed.inSeconds / 3600) * 24, null);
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
