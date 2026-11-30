import 'package:drift/drift.dart';

import 'accounts.dart';
import 'categories.dart';
import 'financial_transactions.dart';

/// A rule that produces expected transactions on a schedule (blueprint
/// section 5.2, Module 5). Rules themselves never sync to Sheets; the
/// transactions they produce sync normally (`source = recurring`).
///
/// The day of month (monthly/yearly) and weekday (weekly) come from
/// [startDate]; a monthly rule on the 31st falls on the last day of
/// shorter months.
class RecurringRules extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  TextColumn get title => text()();

  /// `expense`, `income`, or `transfer`.
  TextColumn get kind => text()();

  IntColumn get amountMinorUnits => integer()();

  TextColumn get currencyCode => text().withDefault(const Constant('INR'))();

  @ReferenceName('recurringAccounts')
  TextColumn get accountId => text().nullable().references(Accounts, #uuid)();

  @ReferenceName('recurringSources')
  TextColumn get sourceAccountId =>
      text().nullable().references(Accounts, #uuid)();

  @ReferenceName('recurringDestinations')
  TextColumn get destinationAccountId =>
      text().nullable().references(Accounts, #uuid)();

  TextColumn get categoryId =>
      text().nullable().references(Categories, #categoryId)();

  TextColumn get paymentChannel => text().withDefault(const Constant('UPI'))();

  TextColumn get description => text().nullable()();

  /// `daily`, `weekly`, `monthly`, or `yearly`.
  TextColumn get frequency => text()();

  /// Every N periods (1 = every period).
  IntColumn get interval => integer().withDefault(const Constant(1))();

  DateTimeColumn get startDate => dateTime()();

  DateTimeColumn get endDate => dateTime().nullable()();

  /// When true, due occurrences post automatically; otherwise each one
  /// waits for the user to confirm (blueprint default: off).
  BoolColumn get autoPost => boolean().withDefault(const Constant(false))();

  /// Days before the due date to remind; null means no reminder.
  IntColumn get reminderDaysBefore => integer().nullable()();

  BoolColumn get isActive => boolean().withDefault(const Constant(true))();

  /// Occurrences exist up to this day. Generation resumes the day after,
  /// so days when the app was not opened are never skipped.
  DateTimeColumn get generatedThrough => dateTime().nullable()();

  DateTimeColumn get createdAt => dateTime()();

  @override
  List<String> get customConstraints => const [
    'CHECK (amount_minor_units > 0)',
    'CHECK ("interval" >= 1)',
    'CHECK (reminder_days_before IS NULL OR reminder_days_before BETWEEN 0 AND 30)',
  ];
}

/// One expected instance of a rule. [id] doubles as the OS notification
/// id for its reminder.
class ScheduledOccurrences extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  TextColumn get ruleId => text().references(RecurringRules, #uuid)();

  /// Local midnight of the due day.
  DateTimeColumn get dueDate => dateTime()();

  /// `pending`, `posted`, or `skipped`. Overdue is derived (pending and
  /// due before today), never stored.
  TextColumn get state => text().withDefault(const Constant('pending'))();

  /// The transaction created when the occurrence was posted.
  TextColumn get transactionId =>
      text().nullable().references(FinancialTransactions, #uuid)();

  /// Rule amount when the occurrence was generated.
  IntColumn get amountMinorUnits => integer()();

  @override
  List<Set<Column<Object>>> get uniqueKeys => [
    {ruleId, dueDate},
  ];
}
