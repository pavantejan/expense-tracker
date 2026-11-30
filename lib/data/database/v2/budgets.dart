import 'package:drift/drift.dart';

import 'categories.dart';

/// A spending plan (blueprint section 5.2, Module 4). Local planning
/// data: never synced to Sheets.
///
/// `monthly` budgets repeat every calendar month from [startDate]'s
/// month; `custom` budgets cover [startDate]..[endDate] (inclusive
/// days). [totalLimitMinorUnits] is the optional overall cap across all
/// expense categories; per-category limits live in [BudgetLines].
class Budgets extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  TextColumn get name => text()();

  /// `monthly` or `custom`.
  TextColumn get periodKind => text()();

  DateTimeColumn get startDate => dateTime()();

  /// Required for `custom`, null for `monthly`.
  DateTimeColumn get endDate => dateTime().nullable()();

  IntColumn get totalLimitMinorUnits => integer().nullable()();

  TextColumn get currencyCode => text().withDefault(const Constant('INR'))();

  /// Percent of a limit at which the early warning fires (the 100%
  /// alert always fires).
  IntColumn get alertAtPercent => integer().withDefault(const Constant(80))();

  BoolColumn get isActive => boolean().withDefault(const Constant(true))();

  DateTimeColumn get createdAt => dateTime()();

  @override
  List<String> get customConstraints => const [
    'CHECK (total_limit_minor_units IS NULL OR total_limit_minor_units > 0)',
    'CHECK (alert_at_percent BETWEEN 1 AND 99)',
  ];
}

/// Per-category allocation inside a budget.
class BudgetLines extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  TextColumn get budgetId => text().references(Budgets, #uuid)();

  TextColumn get categoryId => text().references(Categories, #categoryId)();

  IntColumn get limitMinorUnits => integer()();

  @override
  List<Set<Column<Object>>> get uniqueKeys => [
    {budgetId, categoryId},
  ];

  @override
  List<String> get customConstraints => const ['CHECK (limit_minor_units > 0)'];
}

/// One fired budget alert. The unique key makes each threshold fire at
/// most once per budget, line and period.
class BudgetAlerts extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get budgetId => text().references(Budgets, #uuid)();

  /// The budget line's uuid, or `''` for the overall limit (not null,
  /// because SQLite never treats NULLs as equal in a unique key).
  TextColumn get lineId => text().withDefault(const Constant(''))();

  DateTimeColumn get periodStart => dateTime()();

  /// The threshold that was crossed: the early-warning percent or 100.
  IntColumn get thresholdPercent => integer()();

  DateTimeColumn get firedAt => dateTime()();

  /// Message shown to the user, kept for the alert history.
  TextColumn get message => text()();

  @override
  List<Set<Column<Object>>> get uniqueKeys => [
    {budgetId, lineId, periodStart, thresholdPercent},
  ];
}
