// Recurring rules, occurrences and reminders (Module 5).
//
// Rules never post anything on their own unless `autoPost` is on
// (default off): each due occurrence otherwise waits for the user to
// Pay or Skip it. Posting goes through QuickEntryService, so a recurring
// transaction is an ordinary transaction (`source = recurring`) that
// syncs normally. Deleting a rule never deletes transactions it created.

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/domain/ledger/posting_rules.dart';
import '../../core/domain/money.dart';
import '../../core/domain/recurrence.dart';
import '../../core/notifications/reminder_scheduler.dart';
import '../database/v2/app_database_v2.dart';
import 'quick_entry_service.dart';

/// How far ahead occurrences are generated.
const int recurringHorizonDays = 45;

/// A new rule never back-fills further than this before today.
const int recurringMaxBackfillDays = 60;

class RecurringRuleDraft {
  const RecurringRuleDraft({
    required this.title,
    required this.kind,
    required this.amount,
    required this.frequency,
    required this.startDate,
    this.interval = 1,
    this.endDate,
    this.accountUuid,
    this.fromAccountUuid,
    this.toAccountUuid,
    this.categoryId,
    this.paymentChannel = 'UPI',
    this.description,
    this.autoPost = false,
    this.reminderDaysBefore,
  });

  final String title;
  final EntryKind kind;
  final Money amount;
  final String frequency;
  final int interval;
  final DateTime startDate;
  final DateTime? endDate;
  final String? accountUuid;
  final String? fromAccountUuid;
  final String? toAccountUuid;
  final String? categoryId;
  final String paymentChannel;
  final String? description;
  final bool autoPost;
  final int? reminderDaysBefore;
}

class OccurrenceView {
  const OccurrenceView({required this.occurrence, required this.rule});

  final ScheduledOccurrence occurrence;
  final RecurringRule rule;

  bool isOverdue(DateTime today) =>
      occurrence.state == 'pending' &&
      occurrence.dueDate.isBefore(DateTime(today.year, today.month, today.day));
}

class RecurringRunResult {
  const RecurringRunResult({required this.posted, required this.failed});

  final int posted;

  /// Auto-post occurrences that could not post (for example an archived
  /// account); they stay pending for the user.
  final int failed;
}

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

class RecurringRepository {
  RecurringRepository(
    this._database,
    this._entries, {
    DateTime Function()? clock,
    String Function()? uuidGenerator,
  }) : _clock = clock ?? DateTime.now,
       _newUuid = uuidGenerator ?? (() => const Uuid().v4());

  final AppDatabaseV2 _database;
  final QuickEntryService _entries;
  final DateTime Function() _clock;
  final String Function() _newUuid;

  // ---------------------------------------------------------------
  // Rules.
  // ---------------------------------------------------------------

  Future<List<RecurringRule>> listRules() {
    return (_database.select(_database.recurringRules)..orderBy([
          (t) => OrderingTerm(expression: t.isActive, mode: OrderingMode.desc),
          (t) => OrderingTerm(expression: t.title),
        ]))
        .get();
  }

  Future<RecurringRule?> ruleByUuid(String uuid) {
    return (_database.select(
      _database.recurringRules,
    )..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
  }

  void _validate(RecurringRuleDraft d) {
    void fail(String message) => throw PostingValidationException(message);
    if (d.title.trim().isEmpty) {
      fail('Give the recurring item a name.');
    }
    if (!d.amount.isPositive || d.amount.currencyCode != 'INR') {
      fail('The amount must be greater than zero.');
    }
    if (!recurrenceFrequencies.contains(d.frequency)) {
      fail('Unknown frequency: ${d.frequency}.');
    }
    if (d.interval < 1 || d.interval > 365) {
      fail('Repeat every 1 to 365 periods.');
    }
    if (d.endDate != null && _day(d.endDate!).isBefore(_day(d.startDate))) {
      fail('The end date must not be before the first date.');
    }
    final reminder = d.reminderDaysBefore;
    if (reminder != null && (reminder < 0 || reminder > 30)) {
      fail('Reminders can be 0 to 30 days before.');
    }
    if (d.kind == EntryKind.transfer) {
      if (d.fromAccountUuid == null || d.toAccountUuid == null) {
        fail('Choose both accounts.');
      }
      if (d.fromAccountUuid == d.toAccountUuid) {
        fail('Choose two different accounts.');
      }
    } else {
      if (d.accountUuid == null) {
        fail('Choose an account.');
      }
      if (d.categoryId == null) {
        fail('Choose a category.');
      }
    }
  }

  RecurringRulesCompanion _companion(RecurringRuleDraft d) {
    final isTransfer = d.kind == EntryKind.transfer;
    final description = d.description?.trim();
    return RecurringRulesCompanion(
      title: Value(d.title.trim()),
      kind: Value(d.kind.name),
      amountMinorUnits: Value(d.amount.amountMinorUnits),
      accountId: Value(isTransfer ? null : d.accountUuid),
      sourceAccountId: Value(isTransfer ? d.fromAccountUuid : null),
      destinationAccountId: Value(isTransfer ? d.toAccountUuid : null),
      categoryId: Value(isTransfer ? null : d.categoryId),
      paymentChannel: Value(d.paymentChannel),
      description: Value(
        description == null || description.isEmpty ? null : description,
      ),
      frequency: Value(d.frequency),
      interval: Value(d.interval),
      startDate: Value(_day(d.startDate)),
      endDate: Value(d.endDate == null ? null : _day(d.endDate!)),
      autoPost: Value(d.autoPost),
      reminderDaysBefore: Value(d.reminderDaysBefore),
    );
  }

  /// Creates a rule, or updates the rule with [uuid]. On update, pending
  /// occurrences from today on are regenerated with the new schedule;
  /// posted and skipped ones stay as history.
  Future<RecurringRule> saveRule(
    RecurringRuleDraft draft, {
    String? uuid,
  }) async {
    _validate(draft);
    return _database.transaction(() async {
      if (uuid == null) {
        final newUuid = _newUuid();
        await _database
            .into(_database.recurringRules)
            .insert(
              _companion(draft)
                  .copyWith(uuid: Value(newUuid), createdAt: Value(_clock())),
            );
        return (await ruleByUuid(newUuid))!;
      }
      final today = _day(_clock());
      final updated =
          await (_database.update(
            _database.recurringRules,
          )..where((t) => t.uuid.equals(uuid))).write(
            _companion(draft).copyWith(
              generatedThrough: Value(today.subtract(const Duration(days: 1))),
            ),
          );
      if (updated != 1) {
        throw PostingValidationException('Unknown recurring item: $uuid.');
      }
      await (_database.delete(_database.scheduledOccurrences)..where(
            (t) =>
                t.ruleId.equals(uuid) &
                t.state.equals('pending') &
                t.dueDate.isBiggerOrEqualValue(today),
          ))
          .go();
      return (await ruleByUuid(uuid))!;
    });
  }

  /// Pausing stops new occurrences and reminders; existing ones stay.
  Future<void> setActive(String uuid, bool active) {
    return (_database.update(_database.recurringRules)
          ..where((t) => t.uuid.equals(uuid)))
        .write(RecurringRulesCompanion(isActive: Value(active)));
  }

  /// Deletes a rule and its occurrences. Transactions it created stay.
  Future<void> deleteRule(String uuid) {
    return _database.transaction(() async {
      await (_database.delete(
        _database.scheduledOccurrences,
      )..where((t) => t.ruleId.equals(uuid))).go();
      await (_database.delete(
        _database.recurringRules,
      )..where((t) => t.uuid.equals(uuid))).go();
    });
  }

  // ---------------------------------------------------------------
  // Occurrences.
  // ---------------------------------------------------------------

  /// Creates missing occurrences for every active rule up to
  /// [recurringHorizonDays] ahead.
  Future<void> generate() async {
    final today = _day(_clock());
    final until = today.add(const Duration(days: recurringHorizonDays));
    await _database.transaction(() async {
      for (final rule in await listRules()) {
        if (!rule.isActive) {
          continue;
        }
        final floor = rule.generatedThrough == null
            ? today.subtract(const Duration(days: recurringMaxBackfillDays))
            : _day(rule.generatedThrough!).add(const Duration(days: 1));
        final dates = occurrencesUntil(
          start: rule.startDate,
          frequency: rule.frequency,
          interval: rule.interval,
          until: until,
          end: rule.endDate,
        ).where((d) => !d.isBefore(floor));
        for (final date in dates) {
          await _database
              .into(_database.scheduledOccurrences)
              .insert(
                ScheduledOccurrencesCompanion.insert(
                  uuid: _newUuid(),
                  ruleId: rule.uuid,
                  dueDate: date,
                  amountMinorUnits: rule.amountMinorUnits,
                ),
                mode: InsertMode.insertOrIgnore,
              );
        }
        await (_database.update(_database.recurringRules)
              ..where((t) => t.uuid.equals(rule.uuid)))
            .write(RecurringRulesCompanion(generatedThrough: Value(until)));
      }
    });
  }

  /// Generates occurrences, then posts due ones of auto-post rules.
  Future<RecurringRunResult> processDue() async {
    await generate();
    final today = _day(_clock());
    var posted = 0;
    var failed = 0;
    for (final view in await pendingUpTo(today)) {
      if (!view.rule.autoPost || !view.rule.isActive) {
        continue;
      }
      try {
        await pay(view.occurrence.uuid);
        posted++;
      } catch (_) {
        failed++;
      }
    }
    return RecurringRunResult(posted: posted, failed: failed);
  }

  /// Pending occurrences due on or before [until], oldest first.
  Future<List<OccurrenceView>> pendingUpTo(DateTime until) async {
    final query =
        _database.select(_database.scheduledOccurrences).join([
            innerJoin(
              _database.recurringRules,
              _database.recurringRules.uuid.equalsExp(
                _database.scheduledOccurrences.ruleId,
              ),
            ),
          ])
          ..where(
            _database.scheduledOccurrences.state.equals('pending') &
                _database.scheduledOccurrences.dueDate.isSmallerOrEqualValue(
                  _day(until),
                ),
          )
          ..orderBy([
            OrderingTerm(expression: _database.scheduledOccurrences.dueDate),
          ]);
    final rows = await query.get();
    return [
      for (final row in rows)
        OccurrenceView(
          occurrence: row.readTable(_database.scheduledOccurrences),
          rule: row.readTable(_database.recurringRules),
        ),
    ];
  }

  /// Overdue and upcoming items for the next [days] days.
  Future<List<OccurrenceView>> upcoming({int days = 30}) {
    return pendingUpTo(_day(_clock()).add(Duration(days: days)));
  }

  Stream<List<OccurrenceView>> watchUpcoming({int days = 30}) async* {
    yield await upcoming(days: days);
    await for (final _ in _database.tableUpdates(
      TableUpdateQuery.onAllTables([
        _database.scheduledOccurrences,
        _database.recurringRules,
      ]),
    )) {
      yield await upcoming(days: days);
    }
  }

  Stream<List<RecurringRule>> watchRules() async* {
    yield await listRules();
    await for (final _ in _database.tableUpdates(
      TableUpdateQuery.onAllTables([_database.recurringRules]),
    )) {
      yield await listRules();
    }
  }

  Future<ScheduledOccurrence> _requireOccurrence(String uuid) async {
    final row = await (_database.select(
      _database.scheduledOccurrences,
    )..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
    if (row == null) {
      throw PostingValidationException('Unknown occurrence: $uuid.');
    }
    return row;
  }

  /// Posts an occurrence as a real transaction. [amount] overrides the
  /// expected amount (bills vary). The transaction is dated on the due
  /// day, or now when the due day is today or still ahead (actual
  /// transactions are never dated in the future).
  Future<FinancialTransaction> pay(String occurrenceUuid, {Money? amount}) {
    return _database.transaction(() async {
      final occurrence = await _requireOccurrence(occurrenceUuid);
      if (occurrence.state != 'pending') {
        throw const PostingValidationException(
          'This item was already paid or skipped.',
        );
      }
      final rule = (await ruleByUuid(occurrence.ruleId))!;
      final now = _clock();
      final occurredAt = occurrence.dueDate.isBefore(_day(now))
          ? DateTime(
              occurrence.dueDate.year,
              occurrence.dueDate.month,
              occurrence.dueDate.day,
              12,
            )
          : now;
      final kind = EntryKind.values.byName(rule.kind);
      final tx = await _entries.create(
        EntryDraft(
          kind: kind,
          amount:
              amount ?? Money(occurrence.amountMinorUnits, rule.currencyCode),
          occurredAt: occurredAt,
          paymentChannel: rule.paymentChannel,
          accountUuid: rule.accountId,
          fromAccountUuid: rule.sourceAccountId,
          toAccountUuid: rule.destinationAccountId,
          categoryId: rule.categoryId,
          description: rule.description ?? rule.title,
          source: 'recurring',
        ),
      );
      await (_database.update(
        _database.scheduledOccurrences,
      )..where((t) => t.id.equals(occurrence.id))).write(
        ScheduledOccurrencesCompanion(
          state: const Value('posted'),
          transactionId: Value(tx.uuid),
        ),
      );
      return tx;
    });
  }

  Future<void> skip(String occurrenceUuid) async {
    final occurrence = await _requireOccurrence(occurrenceUuid);
    if (occurrence.state != 'pending') {
      throw const PostingValidationException(
        'This item was already paid or skipped.',
      );
    }
    await (_database.update(_database.scheduledOccurrences)
          ..where((t) => t.id.equals(occurrence.id)))
        .write(const ScheduledOccurrencesCompanion(state: Value('skipped')));
  }

  /// Next pending due date of a rule, if any.
  Future<DateTime?> nextDue(String ruleUuid) async {
    final row =
        await (_database.select(_database.scheduledOccurrences)
              ..where(
                (t) => t.ruleId.equals(ruleUuid) & t.state.equals('pending'),
              )
              ..orderBy([(t) => OrderingTerm(expression: t.dueDate)])
              ..limit(1))
            .getSingleOrNull();
    return row?.dueDate;
  }

  // ---------------------------------------------------------------
  // Reminders.
  // ---------------------------------------------------------------

  /// Reminders for pending occurrences of active rules with reminders
  /// on, at 9:00 on the reminder day, soonest first (at most [limit]).
  /// Text is masked: no amounts or account names.
  Future<List<ScheduledReminder>> reminders({int limit = 60}) async {
    final now = _clock();
    final result = <ScheduledReminder>[];
    for (final view in await upcoming(days: recurringHorizonDays)) {
      final days = view.rule.reminderDaysBefore;
      if (days == null || !view.rule.isActive) {
        continue;
      }
      final due = view.occurrence.dueDate;
      final at = DateTime(due.year, due.month, due.day - days, 9);
      if (!at.isAfter(now)) {
        continue;
      }
      final when = switch (days) {
        0 => 'today',
        1 => 'tomorrow',
        _ => 'in $days days',
      };
      result.add(
        ScheduledReminder(
          id: view.occurrence.id,
          at: at,
          title: '${view.rule.title} is due $when',
          body: 'Open Expense Tracker to pay or skip it.',
        ),
      );
    }
    result.sort((a, b) => a.at.compareTo(b.at));
    return result.take(limit).toList();
  }
}
