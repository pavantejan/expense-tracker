import 'dart:io';

import 'package:drift/native.dart';
import 'package:expense_tracker/app/app_services.dart';
import 'package:expense_tracker/core/domain/ledger/posting_rules.dart';
import 'package:expense_tracker/core/domain/money.dart';
import 'package:expense_tracker/core/domain/recurrence.dart';
import 'package:expense_tracker/core/notifications/reminder_scheduler.dart';
import 'package:expense_tracker/data/database/v2/app_database_v2.dart';
import 'package:expense_tracker/data/repositories/quick_entry_service.dart';
import 'package:expense_tracker/data/repositories/recurring_repository.dart';
import 'package:expense_tracker/features/recurring/recurring_pages.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test_helpers.dart';

Money inr(int minor) => Money(minor, 'INR');

void main() {
  group('recurrence dates', () {
    test('monthly on the 31st clamps and returns to the 31st', () {
      final dates = occurrencesUntil(
        start: DateTime(2026, 1, 31),
        frequency: 'monthly',
        interval: 1,
        until: DateTime(2026, 4, 30),
      );
      expect(dates, [
        DateTime(2026, 1, 31),
        DateTime(2026, 2, 28),
        DateTime(2026, 3, 31),
        DateTime(2026, 4, 30),
      ]);
    });

    test('leap day yearly, weekly and every-2-days, with an end date', () {
      expect(
        nthOccurrence(
          start: DateTime(2024, 2, 29),
          frequency: 'yearly',
          interval: 1,
          n: 1,
        ),
        DateTime(2025, 2, 28),
      );
      expect(
        occurrencesUntil(
          start: DateTime(2026, 3, 2),
          frequency: 'weekly',
          interval: 2,
          until: DateTime(2026, 4, 1),
        ),
        [DateTime(2026, 3, 2), DateTime(2026, 3, 16), DateTime(2026, 3, 30)],
      );
      expect(
        occurrencesUntil(
          start: DateTime(2026, 3, 1),
          frequency: 'daily',
          interval: 2,
          until: DateTime(2026, 3, 31),
          end: DateTime(2026, 3, 6),
        ),
        [DateTime(2026, 3, 1), DateTime(2026, 3, 3), DateTime(2026, 3, 5)],
      );
      expect(
        nextOccurrence(
          start: DateTime(2026, 1, 5),
          frequency: 'monthly',
          interval: 1,
          from: DateTime(2026, 3, 6),
        ),
        DateTime(2026, 4, 5),
      );
      expect(
        describeRecurrence(
          start: DateTime(2026, 1, 5),
          frequency: 'monthly',
          interval: 1,
        ),
        'Every month on day 5',
      );
    });
  });

  group('RecurringRepository', () {
    late AppServices s;
    late RecurringRepository repo;
    late String bank;
    // Fixed "today" in the past relative to the real clock, so posting
    // never trips the no-future-transactions rule.
    var now = DateTime(2026, 1, 15, 10);

    setUp(() async {
      now = DateTime(2026, 1, 15, 10);
      s = await createTestServices();
      repo = RecurringRepository(s.database, s.entries, clock: () => now);
      bank = (await s.accounts.createAccount(
        name: 'Bank',
        kind: 'bank',
        openingBalance: inr(10000000),
        openingOccurredAt: DateTime(2025, 1, 1),
      )).uuid;
    });

    tearDown(() => s.close());

    RecurringRuleDraft rent({
      DateTime? start,
      bool autoPost = false,
      int? reminder = 1,
      String? account,
    }) => RecurringRuleDraft(
      title: 'Rent',
      kind: EntryKind.expense,
      amount: inr(2500000),
      frequency: 'monthly',
      startDate: start ?? DateTime(2026, 1, 5),
      accountUuid: account ?? bank,
      categoryId: 'bills',
      autoPost: autoPost,
      reminderDaysBefore: reminder,
    );

    test('validation', () async {
      await expectLater(
        repo.saveRule(
          RecurringRuleDraft(
            title: 'x',
            kind: EntryKind.transfer,
            amount: inr(100),
            frequency: 'monthly',
            startDate: now,
            fromAccountUuid: bank,
            toAccountUuid: bank,
          ),
        ),
        throwsA(isA<PostingValidationException>()),
      );
      await expectLater(
        repo.saveRule(
          RecurringRuleDraft(
            title: 'x',
            kind: EntryKind.expense,
            amount: inr(100),
            frequency: 'hourly',
            startDate: now,
            accountUuid: bank,
            categoryId: 'food',
          ),
        ),
        throwsA(isA<PostingValidationException>()),
      );
    });

    test('generation covers overdue and the horizon, never twice', () async {
      await repo.saveRule(rent());
      await repo.generate();
      await repo.generate();
      final items = await repo.pendingUpTo(DateTime(2026, 12, 31));
      // Jan 5 (overdue) and Feb 5; Mar 5 is beyond 45 days.
      expect(items.map((i) => i.occurrence.dueDate), [
        DateTime(2026, 1, 5),
        DateTime(2026, 2, 5),
      ]);
      expect(items.first.isOverdue(now), isTrue);

      // A month later only the new date is added.
      now = DateTime(2026, 2, 20, 10);
      await repo.generate();
      final later = await repo.pendingUpTo(DateTime(2026, 12, 31));
      expect(later, hasLength(4));
    });

    test('a new rule back-fills at most 60 days', () async {
      await repo.saveRule(rent(start: DateTime(2025, 1, 5)));
      await repo.generate();
      final items = await repo.pendingUpTo(now);
      expect(items.first.occurrence.dueDate, DateTime(2025, 12, 5));
    });

    test('pay posts a recurring transaction; skip records nothing', () async {
      await repo.saveRule(rent());
      await repo.generate();
      final items = await repo.upcoming();
      final tx = await repo.pay(items[0].occurrence.uuid, amount: inr(2600000));
      expect(tx.source, 'recurring');
      expect(tx.kind, 'expense');
      expect(tx.amountMinorUnits, 2600000);
      expect(tx.categoryId, 'bills');
      expect(tx.occurredAt.toLocal(), DateTime(2026, 1, 5, 12));
      await expectLater(
        repo.pay(items[0].occurrence.uuid),
        throwsA(isA<PostingValidationException>()),
      );

      await repo.skip(items[1].occurrence.uuid);
      expect(await repo.upcoming(), isEmpty);
      expect(
        (await s.transactions.listTransactions()).where(
          (t) => t.source == 'recurring',
        ),
        hasLength(1),
      );
    });

    test('paying a future item early dates it today', () async {
      await repo.saveRule(rent(start: DateTime(2026, 1, 20)));
      await repo.generate();
      final tx = await repo.pay((await repo.upcoming()).first.occurrence.uuid);
      expect(tx.occurredAt.toLocal(), now);
    });

    test('auto-post records due items only; failures stay pending', () async {
      await repo.saveRule(rent(autoPost: true));
      final result = await repo.processDue();
      expect(result.posted, 1);
      final pending = await repo.upcoming();
      expect(pending.single.occurrence.dueDate, DateTime(2026, 2, 5));

      final cash = await s.accounts.createAccount(name: 'Cash', kind: 'cash');
      await repo.saveRule(
        rent(start: DateTime(2026, 1, 10), autoPost: true, account: cash.uuid),
      );
      await s.accounts.archiveAccount(cash.uuid);
      final second = await repo.processDue();
      expect(second.failed, 1);
      expect(second.posted, 0);
    });

    test('editing regenerates future dates and keeps history', () async {
      final rule = await repo.saveRule(rent());
      await repo.generate();
      await repo.pay((await repo.upcoming()).first.occurrence.uuid);
      await repo.saveRule(rent(start: DateTime(2026, 1, 25)), uuid: rule.uuid);
      await repo.generate();
      final pending = await repo.upcoming(days: 45);
      expect(pending.map((p) => p.occurrence.dueDate), [
        DateTime(2026, 1, 25),
        DateTime(2026, 2, 25),
      ]);
      final all = await s.database
          .select(s.database.scheduledOccurrences)
          .get();
      expect(all.where((o) => o.state == 'posted'), hasLength(1));
    });

    test('deleting a rule keeps its transactions', () async {
      final rule = await repo.saveRule(rent());
      await repo.generate();
      await repo.pay((await repo.upcoming()).first.occurrence.uuid);
      await repo.deleteRule(rule.uuid);
      expect(await repo.listRules(), isEmpty);
      expect(
        (await s.transactions.listTransactions()).where(
          (t) => t.source == 'recurring',
        ),
        hasLength(1),
      );
    });

    test('reminders: 9:00 on the right day, masked, future only', () async {
      await repo.saveRule(rent(reminder: 2));
      await repo.saveRule(
        RecurringRuleDraft(
          title: 'Gym',
          kind: EntryKind.expense,
          amount: inr(100000),
          frequency: 'monthly',
          startDate: DateTime(2026, 1, 20),
          accountUuid: bank,
          categoryId: 'health',
        ),
      );
      await repo.generate();
      final reminders = await repo.reminders();
      expect(reminders.single.at, DateTime(2026, 2, 3, 9));
      expect(reminders.single.title, 'Rent is due in 2 days');
      expect(reminders.single.body, isNot(contains('25,000')));
      expect(reminders.single.body, isNot(contains('Bank')));
    });
  });

  test('runRecurring reschedules OS reminders', () async {
    final scheduler = _RecordingScheduler();
    final base = await createTestServices();
    final s = AppServices(
      database: base.database,
      syncBackend: SignedOutBackend(),
      reminders: scheduler,
    );
    addTearDown(s.close);
    final bank = await s.accounts.createAccount(name: 'Bank', kind: 'bank');
    final due = DateTime.now().add(const Duration(days: 10));
    await s.recurring.saveRule(
      RecurringRuleDraft(
        title: 'Internet',
        kind: EntryKind.expense,
        amount: inr(99900),
        frequency: 'monthly',
        startDate: due,
        accountUuid: bank.uuid,
        categoryId: 'bills',
        reminderDaysBefore: 1,
      ),
    );
    await s.runRecurring();
    expect(scheduler.last, hasLength(2), reason: 'two due dates in 45 days');
    expect(scheduler.last.first.title, 'Internet is due tomorrow');
  });

  test('v10 to v11 migration adds recurring tables', () async {
    final schema = File('test/fixtures/schema_v10.sql').readAsStringSync();
    final db = AppDatabaseV2(
      NativeDatabase.memory(
        setup: (raw) {
          if (raw.select('PRAGMA user_version').single.values.first != 0) {
            return;
          }
          raw.execute(schema);
          raw.execute('PRAGMA user_version = 10');
        },
      ),
    );
    addTearDown(db.close);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle())
          .data
          .values
          .first,
      db.schemaVersion,
    );
    expect(await db.select(db.recurringRules).get(), isEmpty);
    expect(await db.select(db.scheduledOccurrences).get(), isEmpty);
  });

  group('recurring screens', () {
    testWidgets('create a rule, then pay it from Upcoming bills', (
      tester,
    ) async {
      final services = (await tester.runAsync(() async {
        final s = await createTestServices();
        await s.accounts.createAccount(
          name: 'Bank',
          kind: 'bank',
          openingBalance: inr(1000000),
        );
        return s;
      }))!;
      await pumpWithServices(
        tester,
        services,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const RecurringRuleFormPage(),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('recurring-title')),
        'Netflix',
      );
      await tester.enterText(find.byKey(const Key('recurring-amount')), '649');
      await tester.tap(find.byKey(const Key('save-recurring')));
      await tester.pumpAndSettle();
      await tester.runAsync(services.runRecurring);

      final rules = (await tester.runAsync(services.recurring.listRules))!;
      expect(rules.single.title, 'Netflix');
      expect(rules.single.autoPost, isFalse);

      await pumpWithServices(tester, services, const UpcomingBillsPage());
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(find.text('Netflix'), findsWidgets);
      await tester.tap(find.text('Pay').first);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('pay-amount')), '699');
      await tester.tap(find.byKey(const Key('pay-confirm')));
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();

      final txs = (await tester.runAsync(
        services.transactions.listTransactions,
      ))!;
      final paid = txs.singleWhere((t) => t.source == 'recurring');
      expect(paid.amountMinorUnits, 69900);
      expect(paid.description, 'Netflix');

      await tester.pump(const Duration(seconds: 6));
      await closeServices(tester, services);
    });
  });
}

class _RecordingScheduler extends NoopReminderScheduler {
  List<ScheduledReminder> last = const [];

  @override
  Future<void> replaceScheduled(List<ScheduledReminder> reminders) async {
    last = reminders;
  }
}
