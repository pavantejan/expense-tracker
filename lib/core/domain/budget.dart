// Budget periods and spending pace (Module 4, blueprint section 5.2).
//
// Pure Dart, integer minor units only. Spending comes from the
// canonical reporting layer (expense totals net of refunds); this file
// only compares it with limits and the calendar.

/// A budget period: [start] inclusive, [endExclusive] exclusive, both
/// local midnight.
class BudgetPeriod {
  const BudgetPeriod(this.start, this.endExclusive);

  final DateTime start;
  final DateTime endExclusive;

  int get totalDays => _daysBetween(start, endExclusive);

  bool contains(DateTime day) =>
      !day.isBefore(start) && day.isBefore(endExclusive);

  @override
  bool operator ==(Object other) =>
      other is BudgetPeriod &&
      other.start == start &&
      other.endExclusive == endExclusive;

  @override
  int get hashCode => Object.hash(start, endExclusive);
}

int _daysBetween(DateTime a, DateTime b) => DateTime.utc(
  b.year,
  b.month,
  b.day,
).difference(DateTime.utc(a.year, a.month, a.day)).inDays;

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

/// The period of a budget that contains [date], or null when the budget
/// does not cover [date] (before a monthly budget starts, or outside a
/// custom range).
BudgetPeriod? budgetPeriodFor({
  required String periodKind,
  required DateTime startDate,
  required DateTime? endDate,
  required DateTime date,
}) {
  final day = _day(date);
  if (periodKind == 'monthly') {
    final firstMonth = DateTime(startDate.year, startDate.month);
    final month = DateTime(day.year, day.month);
    if (month.isBefore(firstMonth)) {
      return null;
    }
    return BudgetPeriod(month, DateTime(day.year, day.month + 1));
  }
  if (endDate == null) {
    return null;
  }
  final period = BudgetPeriod(
    _day(startDate),
    DateTime(endDate.year, endDate.month, endDate.day + 1),
  );
  return period.contains(day) ? period : null;
}

enum BudgetHealth {
  /// Spending is at or below the even-spend line for today.
  onTrack,

  /// Under the limit but ahead of the even-spend line.
  aheadOfPace,

  /// At or over the limit.
  over,
}

/// Progress of one limit (overall or one category) on a given day.
class BudgetProgress {
  BudgetProgress._({
    required this.limit,
    required this.spent,
    required this.daysElapsed,
    required this.daysLeft,
    required this.totalDays,
  });

  /// [today] decides elapsed and remaining days; for a past period every
  /// day is elapsed, for a future period none is.
  factory BudgetProgress.compute({
    required int limit,
    required int spent,
    required BudgetPeriod period,
    required DateTime today,
  }) {
    final total = period.totalDays;
    final day = _day(today);
    final int elapsed;
    final int left;
    if (day.isBefore(period.start)) {
      elapsed = 0;
      left = total;
    } else if (!day.isBefore(period.endExclusive)) {
      elapsed = total;
      left = 0;
    } else {
      elapsed = _daysBetween(period.start, day) + 1;
      left = total - elapsed + 1;
    }
    return BudgetProgress._(
      limit: limit,
      spent: spent < 0 ? 0 : spent,
      daysElapsed: elapsed,
      daysLeft: left,
      totalDays: total,
    );
  }

  final int limit;
  final int spent;

  /// Days elapsed including today.
  final int daysElapsed;

  /// Days left including today; all days before the period starts, 0
  /// once it is over.
  final int daysLeft;
  final int totalDays;

  int get remaining => limit - spent;

  /// Whole percent of the limit used (can exceed 100).
  int get percentUsed => limit <= 0 ? 0 : (spent * 100) ~/ limit;

  /// What could be spent by the end of today if spending were even.
  int get evenSpendToDate =>
      totalDays == 0 ? limit : (limit * daysElapsed) ~/ totalDays;

  /// How much can be spent per remaining day (including today) to stay
  /// within the limit. Zero when the limit is used up or time is over.
  int get safePerDay {
    if (remaining <= 0 || daysLeft <= 0) {
      return 0;
    }
    return remaining ~/ daysLeft;
  }

  /// Spending at the current daily rate, extrapolated to the period end.
  int get projectedSpend {
    if (daysElapsed == 0) {
      return spent;
    }
    return (spent * totalDays) ~/ daysElapsed;
  }

  BudgetHealth get health {
    if (spent >= limit) {
      return BudgetHealth.over;
    }
    if (spent > evenSpendToDate) {
      return BudgetHealth.aheadOfPace;
    }
    return BudgetHealth.onTrack;
  }
}
