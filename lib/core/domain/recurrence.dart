// Recurrence dates (Module 5). Pure Dart.
//
// The n-th occurrence is always computed from the start date (never
// from the previous occurrence), so a monthly rule on the 31st lands on
// Feb 28/29 and returns to the 31st in March instead of drifting.

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

int _daysInMonth(int year, int month) => DateTime(year, month + 1, 0).day;

/// Supported frequencies.
const Set<String> recurrenceFrequencies = {
  'daily',
  'weekly',
  'monthly',
  'yearly',
};

/// The [n]-th occurrence (0-based) of a rule starting on [start].
DateTime nthOccurrence({
  required DateTime start,
  required String frequency,
  required int interval,
  required int n,
}) {
  final s = _day(start);
  final step = interval * n;
  switch (frequency) {
    case 'daily':
      return DateTime(s.year, s.month, s.day + step);
    case 'weekly':
      return DateTime(s.year, s.month, s.day + 7 * step);
    case 'monthly':
      final monthIndex = s.month - 1 + step;
      final year = s.year + monthIndex ~/ 12;
      final month = monthIndex % 12 + 1;
      final day = s.day.clamp(1, _daysInMonth(year, month));
      return DateTime(year, month, day);
    case 'yearly':
      final year = s.year + step;
      final day = s.day.clamp(1, _daysInMonth(year, s.month));
      return DateTime(year, s.month, day);
  }
  throw ArgumentError('Unknown frequency: $frequency');
}

/// Occurrence dates from [start] up to and including [until] (and not
/// after [end], when set), at most [limit] of them.
List<DateTime> occurrencesUntil({
  required DateTime start,
  required String frequency,
  required int interval,
  required DateTime until,
  DateTime? end,
  int limit = 1000,
}) {
  if (interval < 1) {
    throw ArgumentError('interval must be at least 1');
  }
  final last = _day(end != null && end.isBefore(until) ? end : until);
  final dates = <DateTime>[];
  for (var n = 0; n < limit; n++) {
    final date = nthOccurrence(
      start: start,
      frequency: frequency,
      interval: interval,
      n: n,
    );
    if (date.isAfter(last)) {
      break;
    }
    dates.add(date);
  }
  return dates;
}

/// The first occurrence on or after [from], or null when the rule has
/// ended.
DateTime? nextOccurrence({
  required DateTime start,
  required String frequency,
  required int interval,
  required DateTime from,
  DateTime? end,
}) {
  final day = _day(from);
  for (var n = 0; n < 100000; n++) {
    final date = nthOccurrence(
      start: start,
      frequency: frequency,
      interval: interval,
      n: n,
    );
    if (end != null && date.isAfter(_day(end))) {
      return null;
    }
    if (!date.isBefore(day)) {
      return date;
    }
  }
  return null;
}

/// Human text such as "Every month on day 5" or "Every 2 weeks".
String describeRecurrence({
  required DateTime start,
  required String frequency,
  required int interval,
}) {
  const weekdays = [
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday',
    'Sunday',
  ];
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final unit = switch (frequency) {
    'daily' => interval == 1 ? 'day' : '$interval days',
    'weekly' => interval == 1 ? 'week' : '$interval weeks',
    'monthly' => interval == 1 ? 'month' : '$interval months',
    _ => interval == 1 ? 'year' : '$interval years',
  };
  final on = switch (frequency) {
    'weekly' => ' on ${weekdays[start.weekday - 1]}',
    'monthly' => ' on day ${start.day}',
    'yearly' => ' on ${start.day} ${months[start.month - 1]}',
    _ => '',
  };
  return 'Every $unit$on';
}
