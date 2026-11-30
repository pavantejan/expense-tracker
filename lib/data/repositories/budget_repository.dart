// Budgets (Module 4): storage, status and in-app alerts.
//
// Budgets are local planning data and never sync to Sheets. Spending
// comes from the canonical reporting layer (expenses net of refunds, by
// category), so budgets always agree with summaries and analytics.

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/domain/budget.dart';
import '../../core/domain/ledger/posting_rules.dart';
import '../../core/domain/money.dart';
import '../../core/domain/reporting.dart';
import '../database/v2/app_database_v2.dart';
import 'financial_transaction_repository.dart';

class BudgetLineDraft {
  const BudgetLineDraft({required this.categoryId, required this.limit});

  final String categoryId;
  final Money limit;
}

class BudgetDraft {
  const BudgetDraft({
    required this.name,
    required this.periodKind,
    required this.startDate,
    this.endDate,
    this.totalLimit,
    this.lines = const [],
    this.alertAtPercent = 80,
  });

  final String name;

  /// `monthly` or `custom`.
  final String periodKind;
  final DateTime startDate;
  final DateTime? endDate;
  final Money? totalLimit;
  final List<BudgetLineDraft> lines;
  final int alertAtPercent;
}

class BudgetLineStatus {
  const BudgetLineStatus({
    required this.line,
    required this.category,
    required this.progress,
  });

  final BudgetLine line;
  final Category? category;
  final BudgetProgress progress;
}

/// A budget measured for one period.
class BudgetStatus {
  const BudgetStatus({
    required this.budget,
    required this.period,
    required this.overall,
    required this.totalSpent,
    required this.lines,
  });

  final Budget budget;

  /// Null when the budget does not cover the requested date.
  final BudgetPeriod? period;

  /// Null when the budget has no overall limit.
  final BudgetProgress? overall;

  /// All expenses in the period (net of refunds).
  final int totalSpent;
  final List<BudgetLineStatus> lines;

  /// Every limit in this budget, overall first.
  Iterable<BudgetProgress> get allProgress => [
    ?overall,
    ...lines.map((l) => l.progress),
  ];

  bool get anyOver => allProgress.any((p) => p.health == BudgetHealth.over);
}

/// One alert to show the user.
class BudgetAlertEvent {
  const BudgetAlertEvent({required this.title, required this.message});

  final String title;
  final String message;
}

class BudgetRepository {
  BudgetRepository(
    this._database,
    this._transactions, {
    DateTime Function()? clock,
    String Function()? uuidGenerator,
  }) : _clock = clock ?? DateTime.now,
       _newUuid = uuidGenerator ?? (() => const Uuid().v4());

  final AppDatabaseV2 _database;
  final FinancialTransactionRepository _transactions;
  final DateTime Function() _clock;
  final String Function() _newUuid;

  // ---------------------------------------------------------------
  // Storage.
  // ---------------------------------------------------------------

  Future<List<Budget>> listBudgets() {
    return (_database.select(_database.budgets)..orderBy([
          (t) => OrderingTerm(expression: t.isActive, mode: OrderingMode.desc),
          (t) => OrderingTerm(expression: t.name),
        ]))
        .get();
  }

  Future<Budget?> budgetByUuid(String uuid) {
    return (_database.select(
      _database.budgets,
    )..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
  }

  Future<List<BudgetLine>> linesFor(String budgetUuid) {
    return (_database.select(_database.budgetLines)
          ..where((t) => t.budgetId.equals(budgetUuid))
          ..orderBy([(t) => OrderingTerm(expression: t.id)]))
        .get();
  }

  void _validate(BudgetDraft draft) {
    if (draft.name.trim().isEmpty) {
      throw const PostingValidationException('Give the budget a name.');
    }
    if (draft.periodKind != 'monthly' && draft.periodKind != 'custom') {
      throw PostingValidationException(
        'Unknown budget period: ${draft.periodKind}.',
      );
    }
    if (draft.periodKind == 'custom') {
      final end = draft.endDate;
      if (end == null) {
        throw const PostingValidationException(
          'A custom budget needs an end date.',
        );
      }
      if (end.isBefore(draft.startDate)) {
        throw const PostingValidationException(
          'The end date must not be before the start date.',
        );
      }
    }
    if (draft.totalLimit == null && draft.lines.isEmpty) {
      throw const PostingValidationException(
        'Set an overall limit or at least one category limit.',
      );
    }
    final limits = [?draft.totalLimit, ...draft.lines.map((l) => l.limit)];
    for (final limit in limits) {
      if (!limit.isPositive) {
        throw const PostingValidationException(
          'Budget limits must be greater than zero.',
        );
      }
      if (limit.currencyCode != 'INR') {
        throw const PostingValidationException('Budgets are INR only.');
      }
    }
    final categories = draft.lines.map((l) => l.categoryId).toList();
    if (categories.toSet().length != categories.length) {
      throw const PostingValidationException(
        'Each category can appear only once in a budget.',
      );
    }
    if (draft.alertAtPercent < 1 || draft.alertAtPercent > 99) {
      throw const PostingValidationException(
        'The early warning must be between 1% and 99%.',
      );
    }
  }

  /// Creates a budget, or replaces the budget with [uuid] (its lines are
  /// replaced; alerts already fired for removed lines are kept as
  /// history).
  Future<Budget> saveBudget(BudgetDraft draft, {String? uuid}) async {
    _validate(draft);
    return _database.transaction(() async {
      final start = DateTime(
        draft.startDate.year,
        draft.startDate.month,
        draft.periodKind == 'monthly' ? 1 : draft.startDate.day,
      );
      final end = draft.periodKind == 'custom'
          ? DateTime(
              draft.endDate!.year,
              draft.endDate!.month,
              draft.endDate!.day,
            )
          : null;
      final budgetUuid = uuid ?? _newUuid();
      if (uuid == null) {
        await _database
            .into(_database.budgets)
            .insert(
              BudgetsCompanion.insert(
                uuid: budgetUuid,
                name: draft.name.trim(),
                periodKind: draft.periodKind,
                startDate: start,
                endDate: Value(end),
                totalLimitMinorUnits: Value(draft.totalLimit?.amountMinorUnits),
                alertAtPercent: Value(draft.alertAtPercent),
                createdAt: _clock(),
              ),
            );
      } else {
        final updated =
            await (_database.update(
              _database.budgets,
            )..where((t) => t.uuid.equals(uuid))).write(
              BudgetsCompanion(
                name: Value(draft.name.trim()),
                periodKind: Value(draft.periodKind),
                startDate: Value(start),
                endDate: Value(end),
                totalLimitMinorUnits: Value(draft.totalLimit?.amountMinorUnits),
                alertAtPercent: Value(draft.alertAtPercent),
              ),
            );
        if (updated != 1) {
          throw PostingValidationException('Unknown budget: $uuid.');
        }
        await (_database.delete(
          _database.budgetLines,
        )..where((t) => t.budgetId.equals(uuid))).go();
      }
      for (final line in draft.lines) {
        final category =
            await (_database.select(_database.categories)
                  ..where((t) => t.categoryId.equals(line.categoryId)))
                .getSingleOrNull();
        if (category == null) {
          throw PostingValidationException(
            'Unknown category: ${line.categoryId}.',
          );
        }
        await _database
            .into(_database.budgetLines)
            .insert(
              BudgetLinesCompanion.insert(
                uuid: _newUuid(),
                budgetId: budgetUuid,
                categoryId: line.categoryId,
                limitMinorUnits: line.limit.amountMinorUnits,
              ),
            );
      }
      return (await budgetByUuid(budgetUuid))!;
    });
  }

  /// Pausing stops alerts; history is kept.
  Future<void> setActive(String uuid, bool active) {
    return (_database.update(_database.budgets)
          ..where((t) => t.uuid.equals(uuid)))
        .write(BudgetsCompanion(isActive: Value(active)));
  }

  /// Deletes a budget with its lines and alert history. Transactions are
  /// never affected.
  Future<void> deleteBudget(String uuid) {
    return _database.transaction(() async {
      await (_database.delete(
        _database.budgetAlerts,
      )..where((t) => t.budgetId.equals(uuid))).go();
      await (_database.delete(
        _database.budgetLines,
      )..where((t) => t.budgetId.equals(uuid))).go();
      await (_database.delete(
        _database.budgets,
      )..where((t) => t.uuid.equals(uuid))).go();
    });
  }

  // ---------------------------------------------------------------
  // Status.
  // ---------------------------------------------------------------

  /// Measures [budget] for the period containing [date]; progress is
  /// judged against [today] (defaults to the clock).
  Future<BudgetStatus> statusFor(
    Budget budget, {
    required DateTime date,
    DateTime? today,
  }) async {
    final period = budgetPeriodFor(
      periodKind: budget.periodKind,
      startDate: budget.startDate,
      endDate: budget.endDate,
      date: date,
    );
    final lines = await linesFor(budget.uuid);
    if (period == null) {
      return BudgetStatus(
        budget: budget,
        period: null,
        overall: null,
        totalSpent: 0,
        lines: const [],
      );
    }
    final report = computeReporting(
      await _transactions.loadReportingSnapshot(
        periodStart: period.start,
        periodEndExclusive: period.endExclusive,
      ),
    );
    final now = today ?? _clock();
    final categories = {
      for (final c in await _database.select(_database.categories).get())
        c.categoryId: c,
    };
    final totalLimit = budget.totalLimitMinorUnits;
    return BudgetStatus(
      budget: budget,
      period: period,
      totalSpent: report.expenseTotal.amountMinorUnits,
      overall: totalLimit == null
          ? null
          : BudgetProgress.compute(
              limit: totalLimit,
              spent: report.expenseTotal.amountMinorUnits,
              period: period,
              today: now,
            ),
      lines: [
        for (final line in lines)
          BudgetLineStatus(
            line: line,
            category: categories[line.categoryId],
            progress: BudgetProgress.compute(
              limit: line.limitMinorUnits,
              spent:
                  report.expenseByCategory[line.categoryId]?.amountMinorUnits ??
                  0,
              period: period,
              today: now,
            ),
          ),
      ],
    );
  }

  /// Status of every active budget covering [date].
  Future<List<BudgetStatus>> activeStatuses({DateTime? date}) async {
    final day = date ?? _clock();
    final statuses = <BudgetStatus>[];
    for (final budget in await listBudgets()) {
      if (!budget.isActive) {
        continue;
      }
      final status = await statusFor(budget, date: day);
      if (status.period != null) {
        statuses.add(status);
      }
    }
    return statuses;
  }

  /// Emits [load] now and after every change to budgets or the ledger.
  Stream<T> watch<T>(Future<T> Function() load) async* {
    yield await load();
    await for (final _ in _database.tableUpdates(
      TableUpdateQuery.onAllTables([
        _database.budgets,
        _database.budgetLines,
        _database.financialTransactions,
        _database.postings,
        _database.categories,
      ]),
    )) {
      yield await load();
    }
  }

  // ---------------------------------------------------------------
  // Alerts.
  // ---------------------------------------------------------------

  Future<List<BudgetAlert>> listAlerts() {
    return (_database.select(_database.budgetAlerts)..orderBy([
          (t) => OrderingTerm(expression: t.firedAt, mode: OrderingMode.desc),
          (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
        ]))
        .get();
  }

  Stream<List<BudgetAlert>> watchAlerts() {
    return (_database.select(_database.budgetAlerts)..orderBy([
          (t) => OrderingTerm(expression: t.firedAt, mode: OrderingMode.desc),
          (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
        ]))
        .watch();
  }

  /// Records every newly crossed threshold of active budgets for today's
  /// period and returns the alerts to show. Each threshold fires at most
  /// once per budget, limit and period; when both thresholds are crossed
  /// at once only the 100% alert is shown (both are recorded).
  Future<List<BudgetAlertEvent>> checkAlerts() async {
    final statuses = await activeStatuses();
    final events = <BudgetAlertEvent>[];
    await _database.transaction(() async {
      for (final status in statuses) {
        final budget = status.budget;
        final targets = <(String, String, BudgetProgress)>[
          if (status.overall != null)
            ('', '${budget.name} (overall)', status.overall!),
          for (final line in status.lines)
            (
              line.line.uuid,
              '${line.category?.name ?? line.line.categoryId} in ${budget.name}',
              line.progress,
            ),
        ];
        for (final (lineId, label, progress) in targets) {
          final crossed = [
            if (progress.percentUsed >= budget.alertAtPercent)
              budget.alertAtPercent,
            if (progress.percentUsed >= 100) 100,
          ];
          BudgetAlertEvent? toShow;
          for (final threshold in crossed) {
            final message = threshold == 100
                ? '$label is over budget: '
                      '${Money(progress.spent, 'INR').format()} of '
                      '${Money(progress.limit, 'INR').format()}.'
                : '$label has reached ${progress.percentUsed}%: '
                      '${Money(progress.remaining, 'INR').format()} left.';
            final inserted = await _recordIfNew(
              budgetId: budget.uuid,
              lineId: lineId,
              periodStart: status.period!.start,
              threshold: threshold,
              message: message,
            );
            if (inserted) {
              toShow = BudgetAlertEvent(
                title: threshold == 100
                    ? 'Budget exceeded'
                    : 'Budget at $threshold%',
                message: message,
              );
            }
          }
          if (toShow != null) {
            events.add(toShow);
          }
        }
      }
    });
    return events;
  }

  Future<bool> _recordIfNew({
    required String budgetId,
    required String lineId,
    required DateTime periodStart,
    required int threshold,
    required String message,
  }) async {
    final existing =
        await (_database.select(_database.budgetAlerts)..where(
              (t) =>
                  t.budgetId.equals(budgetId) &
                  t.lineId.equals(lineId) &
                  t.periodStart.equals(periodStart) &
                  t.thresholdPercent.equals(threshold),
            ))
            .getSingleOrNull();
    if (existing != null) {
      return false;
    }
    await _database
        .into(_database.budgetAlerts)
        .insert(
          BudgetAlertsCompanion.insert(
            budgetId: budgetId,
            lineId: Value(lineId),
            periodStart: periodStart,
            thresholdPercent: threshold,
            firedAt: _clock(),
            message: message,
          ),
        );
    return true;
  }
}
