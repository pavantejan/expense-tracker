// Credit-card cycles, due dates, statement status and EMI schedules
// (Module 6). Pure Dart; dates are local calendar days.

import 'money.dart';
import 'recurrence.dart';

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

int _daysInMonth(int year, int month) => DateTime(year, month + 1, 0).day;

/// [day] in the given month, clamped to the month's last day.
DateTime clampedDay(int year, int month, int day) {
  final normalised = DateTime(year, month);
  return DateTime(
    normalised.year,
    normalised.month,
    day.clamp(1, _daysInMonth(normalised.year, normalised.month)),
  );
}

/// Statement (closing) date of the billing cycle that contains [date]:
/// the first billing day on or after [date].
DateTime cycleEndFor(DateTime date, int billingDay) {
  final d = _day(date);
  final thisMonth = clampedDay(d.year, d.month, billingDay);
  return thisMonth.isBefore(d)
      ? clampedDay(d.year, d.month + 1, billingDay)
      : thisMonth;
}

/// First day of the billing cycle that contains [date].
DateTime cycleStartFor(DateTime date, int billingDay) {
  final end = cycleEndFor(date, billingDay);
  final previousEnd = clampedDay(end.year, end.month - 1, billingDay);
  return DateTime(previousEnd.year, previousEnd.month, previousEnd.day + 1);
}

/// The most recent statement date strictly before [today]'s cycle: the
/// end of the last completed cycle.
DateTime lastClosedCycleEnd(DateTime today, int billingDay) {
  final start = cycleStartFor(today, billingDay);
  return DateTime(start.year, start.month, start.day - 1);
}

/// Payment due date for the cycle closing on [closing]. When the due day
/// is after the billing day the due date is in the same month (bill on
/// the 1st, due the 20th); otherwise it is in the next month (bill on
/// the 15th, due the 5th).
DateTime dueDateForClosing(DateTime closing, int billingDay, int dueDay) {
  return dueDay > billingDay
      ? clampedDay(closing.year, closing.month, dueDay)
      : clampedDay(closing.year, closing.month + 1, dueDay);
}

/// The next payment due date on or after [today] from the card's days
/// alone (used when no statement has been entered).
DateTime nextCardDueDate(DateTime today, int billingDay, int dueDay) {
  final t = _day(today);
  final lastClosed = lastClosedCycleEnd(t, billingDay);
  final due = dueDateForClosing(lastClosed, billingDay, dueDay);
  if (!due.isBefore(t)) {
    return due;
  }
  return dueDateForClosing(cycleEndFor(t, billingDay), billingDay, dueDay);
}

enum StatementPaymentStatus { paid, minimumPaid, due, overdue }

const Map<StatementPaymentStatus, String> statementStatusLabels = {
  StatementPaymentStatus.paid: 'Paid',
  StatementPaymentStatus.minimumPaid: 'Minimum paid',
  StatementPaymentStatus.due: 'Due',
  StatementPaymentStatus.overdue: 'Overdue',
};

/// Payment status of a statement from what has been paid towards it.
StatementPaymentStatus statementStatus({
  required int totalDueMinorUnits,
  required int minimumDueMinorUnits,
  required int paidMinorUnits,
  required DateTime dueDate,
  required DateTime today,
}) {
  if (paidMinorUnits >= totalDueMinorUnits) {
    return StatementPaymentStatus.paid;
  }
  if (minimumDueMinorUnits > 0 && paidMinorUnits >= minimumDueMinorUnits) {
    return StatementPaymentStatus.minimumPaid;
  }
  return _day(today).isAfter(_day(dueDate))
      ? StatementPaymentStatus.overdue
      : StatementPaymentStatus.due;
}

/// Credit utilisation as a whole percentage (display only), or null
/// without a limit. Negative outstanding (credit balance) counts as 0.
int? utilisationPercent(Money outstanding, Money? limit) {
  if (limit == null || limit.amountMinorUnits <= 0) {
    return null;
  }
  final owed = outstanding.amountMinorUnits < 0
      ? 0
      : outstanding.amountMinorUnits;
  return (owed * 100 / limit.amountMinorUnits).round();
}

/// An instalment plan: amounts and due dates of each instalment.
class EmiPlan {
  EmiPlan({
    required this.total,
    required this.instalment,
    required this.count,
    required DateTime firstDue,
  }) : firstDue = _day(firstDue) {
    final problem = validate(
      total: total,
      instalment: instalment,
      count: count,
    );
    if (problem != null) {
      throw ArgumentError(problem);
    }
  }

  final Money total;
  final Money instalment;
  final int count;
  final DateTime firstDue;

  /// Null when valid, otherwise a user-facing reason. The last
  /// instalment absorbs the rounding difference and must stay positive.
  static String? validate({
    required Money total,
    required Money instalment,
    required int count,
  }) {
    if (count < 1 || count > 600) {
      return 'The number of instalments must be 1 to 600.';
    }
    if (!instalment.isPositive || !total.isPositive) {
      return 'Amounts must be greater than zero.';
    }
    if (total.amountMinorUnits <= instalment.amountMinorUnits * (count - 1)) {
      return 'The total is too small for $count instalments of '
          '${instalment.format()}.';
    }
    return null;
  }

  /// Amount of instalment [n] (1-based).
  Money amountOf(int n) {
    RangeError.checkValueInInterval(n, 1, count, 'n');
    if (n < count) {
      return instalment;
    }
    return Money(
      total.amountMinorUnits - instalment.amountMinorUnits * (count - 1),
      total.currencyCode,
    );
  }

  /// Due date of instalment [n] (1-based): monthly from [firstDue].
  DateTime dueOf(int n) {
    RangeError.checkValueInInterval(n, 1, count, 'n');
    return nthOccurrence(
      start: firstDue,
      frequency: 'monthly',
      interval: 1,
      n: n - 1,
    );
  }

  /// Amount still to pay once [paid] instalments are paid.
  Money remainingAfter(int paid) {
    var remaining = Money.zero(total.currencyCode);
    for (var n = paid + 1; n <= count; n++) {
      remaining = remaining + amountOf(n);
    }
    return remaining;
  }
}
