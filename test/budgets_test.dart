import 'dart:io';

import 'package:drift/native.dart';
import 'package:expense_tracker/app/app_services.dart';
import 'package:expense_tracker/core/domain/budget.dart';
import 'package:expense_tracker/core/domain/ledger/posting_rules.dart';
import 'package:expense_tracker/core/domain/money.dart';
import 'package:expense_tracker/data/database/v2/app_database_v2.dart';
import 'package:expense_tracker/data/repositories/budget_repository.dart';
import 'package:expense_tracker/data/repositories/quick_entry_service.dart';
import 'package:expense_tracker/features/budgets/budget_form_page.dart';
import 'package:expense_tracker/features/dashboard/dashboard_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test_helpers.dart';

Money inr(int minor) => Money(minor, 'INR');

void main() {
  group('budget periods and pace', () {
    test('monthly periods follow calendar months from the start month', () {
      final p = budgetPeriodFor(
        periodKind: 'monthly',
        startDate: DateTime(2026, 2, 15),
        endDate: null,
        date: DateTime(2026, 3, 10, 18),
      )!;
      expect(p.start, DateTime(2026, 3));
      expect(p.endExclusive, DateTime(2026, 4));
      expect(p.totalDays, 31);
      expect(
        budgetPeriodFor(
          periodKind: 'monthly',
          startDate: DateTime(2026, 2, 15),
          endDate: null,
          date: DateTime(2026, 1, 31),
        ),
        isNull,
      );
    });

    test('custom periods include the end day', () {
      final p = budgetPeriodFor(
        periodKind: 'custom',
        startDate: DateTime(2026, 3, 1),
        endDate: DateTime(2026, 3, 7),
        date: DateTime(2026, 3, 7, 23),
      )!;
      expect(p.totalDays, 7);
      expect(
        budgetPeriodFor(
          periodKind: 'custom',
          startDate: DateTime(2026, 3, 1),
          endDate: DateTime(2026, 3, 7),
          date: DateTime(2026, 3, 8),
        ),
        isNull,
      );
    });

    test('pace: safe per day, projection and health are exact', () {
      final period = BudgetPeriod(DateTime(2026, 4), DateTime(2026, 5));
      // Day 10 of 30, ₹4,000 of ₹30,000 spent.
      final p = BudgetProgress.compute(
        limit: 3000000,
        spent: 400000,
        period: period,
        today: DateTime(2026, 4, 10, 9),
      );
      expect(p.daysElapsed, 10);
      expect(p.daysLeft, 21);
      expect(p.remaining, 2600000);
      expect(p.safePerDay, 2600000 ~/ 21);
      expect(p.evenSpendToDate, 1000000);
      expect(p.projectedSpend, 1200000);
      expect(p.percentUsed, 13);
      expect(p.health, BudgetHealth.onTrack);

      final fast = BudgetProgress.compute(
        limit: 3000000,
        spent: 1500000,
        period: period,
        today: DateTime(2026, 4, 10),
      );
      expect(fast.health, BudgetHealth.aheadOfPace);

      final over = BudgetProgress.compute(
        limit: 3000000,
        spent: 3000000,
        period: period,
        today: DateTime(2026, 4, 10),
      );
      expect(over.health, BudgetHealth.over);
      expect(over.safePerDay, 0);
    });

    test('past and future periods', () {
      final period = BudgetPeriod(DateTime(2026, 4), DateTime(2026, 5));
      final past = BudgetProgress.compute(
        limit: 100,
        spent: 50,
        period: period,
        today: DateTime(2026, 6, 1),
      );
      expect(past.daysLeft, 0);
      expect(past.daysElapsed, 30);
      expect(past.safePerDay, 0);
      final future = BudgetProgress.compute(
        limit: 3000,
        spent: 0,
        period: period,
        today: DateTime(2026, 3, 1),
      );
      expect(future.daysLeft, 30);
      expect(future.safePerDay, 100);
    });
  });

  group('BudgetRepository', () {
    late AppServices s;
    late String bank;
    final now = DateTime.now();

    setUp(() async {
      s = await createTestServices();
      bank = (await s.accounts.createAccount(
        name: 'Bank',
        kind: 'bank',
        openingBalance: inr(10000000),
      )).uuid;
    });

    tearDown(() => s.close());

    Future<String> spend(int minor, {String category = 'food'}) async {
      final tx = await s.entries.create(
        EntryDraft(
          kind: EntryKind.expense,
          amount: inr(minor),
          occurredAt: DateTime.now(),
          paymentChannel: 'UPI',
          accountUuid: bank,
          categoryId: category,
        ),
      );
      return tx.uuid;
    }

    Future<Budget> monthly({Money? total, List<BudgetLineDraft>? lines}) {
      return s.budgets.saveBudget(
        BudgetDraft(
          name: 'Household',
          periodKind: 'monthly',
          startDate: now,
          totalLimit: total,
          lines: lines ?? const [],
        ),
      );
    }

    test('validation rejects incomplete or invalid budgets', () async {
      Future<void> rejects(BudgetDraft draft) => expectLater(
        s.budgets.saveBudget(draft),
        throwsA(isA<PostingValidationException>()),
      );
      await rejects(
        BudgetDraft(name: 'x', periodKind: 'monthly', startDate: now),
      );
      await rejects(
        BudgetDraft(
          name: ' ',
          periodKind: 'monthly',
          startDate: now,
          totalLimit: inr(100),
        ),
      );
      await rejects(
        BudgetDraft(
          name: 'x',
          periodKind: 'custom',
          startDate: now,
          endDate: now.subtract(const Duration(days: 1)),
          totalLimit: inr(100),
        ),
      );
      await rejects(
        BudgetDraft(
          name: 'x',
          periodKind: 'monthly',
          startDate: now,
          lines: [
            BudgetLineDraft(categoryId: 'food', limit: inr(100)),
            BudgetLineDraft(categoryId: 'food', limit: inr(200)),
          ],
        ),
      );
      await rejects(
        BudgetDraft(
          name: 'x',
          periodKind: 'monthly',
          startDate: now,
          totalLimit: inr(0),
        ),
      );
      expect(await s.budgets.listBudgets(), isEmpty);
    });

    test('status uses reporting totals, net of refunds', () async {
      final budget = await monthly(
        total: inr(1000000),
        lines: [BudgetLineDraft(categoryId: 'food', limit: inr(500000))],
      );
      final lunch = await spend(300000);
      await spend(200000, category: 'travel');
      await s.transactions.createRefund(
        originalUuid: lunch,
        refundAccountUuid: bank,
        amount: inr(50000),
        occurredAt: DateTime.now(),
        paymentChannel: 'UPI',
      );
      // Transfers are not spending.
      final cash = await s.accounts.createAccount(name: 'Cash', kind: 'cash');
      await s.transactions.createTransfer(
        sourceAccountUuid: bank,
        destinationAccountUuid: cash.uuid,
        amount: inr(900000),
        occurredAt: DateTime.now(),
        paymentChannel: 'Cash',
      );

      final status = await s.budgets.statusFor(budget, date: now);
      expect(status.totalSpent, 450000);
      expect(status.overall!.spent, 450000);
      expect(status.lines.single.progress.spent, 250000);
      expect(status.lines.single.category?.name, 'Food');
    });

    test('editing replaces lines; deleting keeps transactions', () async {
      final budget = await monthly(
        lines: [BudgetLineDraft(categoryId: 'food', limit: inr(500000))],
      );
      await s.budgets.saveBudget(
        BudgetDraft(
          name: 'Renamed',
          periodKind: 'monthly',
          startDate: now,
          lines: [BudgetLineDraft(categoryId: 'travel', limit: inr(100))],
        ),
        uuid: budget.uuid,
      );
      final lines = await s.budgets.linesFor(budget.uuid);
      expect(lines.single.categoryId, 'travel');
      expect((await s.budgets.budgetByUuid(budget.uuid))!.name, 'Renamed');

      await spend(100);
      await s.budgets.deleteBudget(budget.uuid);
      expect(await s.budgets.listBudgets(), isEmpty);
      expect(await s.transactions.listTransactions(), hasLength(2));
    });

    test('alerts fire once per threshold per period', () async {
      await monthly(
        total: inr(1000000),
        lines: [BudgetLineDraft(categoryId: 'food', limit: inr(100000))],
      );
      await spend(50000);
      expect(await s.budgets.checkAlerts(), isEmpty);

      await spend(35000); // food 85%
      final first = await s.budgets.checkAlerts();
      expect(first.single.title, 'Budget at 80%');
      expect(first.single.message, contains('Food in Household'));
      expect(await s.budgets.checkAlerts(), isEmpty, reason: 'once only');

      await spend(20000); // food 105%
      final second = await s.budgets.checkAlerts();
      expect(second.single.title, 'Budget exceeded');
      expect(await s.budgets.listAlerts(), hasLength(2));
    });

    test(
      'crossing both thresholds at once shows only the 100% alert',
      () async {
        await monthly(total: inr(100000));
        await spend(120000);
        final events = await s.budgets.checkAlerts();
        expect(events.single.title, 'Budget exceeded');
        expect(await s.budgets.listAlerts(), hasLength(2));
      },
    );

    test('paused budgets never alert', () async {
      final budget = await monthly(total: inr(100000));
      await s.budgets.setActive(budget.uuid, false);
      await spend(120000);
      expect(await s.budgets.checkAlerts(), isEmpty);
    });
  });

  test('services check alerts automatically after a save', () async {
    final events = <BudgetAlertEvent>[];
    final base = await createTestServices();
    final s = AppServices(
      database: base.database,
      syncBackend: SignedOutBackend(),
      watchBudgetAlerts: true,
      onBudgetAlert: events.add,
    );
    addTearDown(s.close);
    final bank = await s.accounts.createAccount(name: 'Bank', kind: 'bank');
    await s.budgets.saveBudget(
      BudgetDraft(
        name: 'Food',
        periodKind: 'monthly',
        startDate: DateTime.now(),
        lines: [BudgetLineDraft(categoryId: 'food', limit: inr(1000))],
      ),
    );
    await s.entries.create(
      EntryDraft(
        kind: EntryKind.expense,
        amount: inr(1500),
        occurredAt: DateTime.now(),
        paymentChannel: 'UPI',
        accountUuid: bank.uuid,
        categoryId: 'food',
      ),
    );
    for (var i = 0; i < 50 && events.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(events.map((e) => e.title), contains('Budget exceeded'));
  });

  test('v9 to v10 migration adds budget tables and keeps data', () async {
    final schema = File('test/fixtures/schema_v9.sql').readAsStringSync();
    final db = AppDatabaseV2(
      NativeDatabase.memory(
        setup: (raw) {
          if (raw.select('PRAGMA user_version').single.values.first != 0) {
            return;
          }
          raw.execute(schema);
          raw.execute(
            "INSERT INTO accounts (uuid, name, kind) VALUES ('a', 'Bank', 'bank');",
          );
          raw.execute('PRAGMA user_version = 9');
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
    expect((await db.select(db.accounts).getSingle()).name, 'Bank');
    expect(await db.select(db.budgets).get(), isEmpty);
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });

  group('budget screens', () {
    testWidgets('create a monthly budget with a category limit', (
      tester,
    ) async {
      final services = (await tester.runAsync(createTestServices))!;
      await pumpWithServices(tester, services, const BudgetFormPage());

      await tester.enterText(find.byKey(const Key('budget-total')), '20000');
      await tester.tap(find.byKey(const Key('add-line')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('line-limit-0')),
        '6000',
      );
      await tester.tap(find.byKey(const Key('save-budget')));
      await tester.pumpAndSettle();

      final budgets = (await tester.runAsync(services.budgets.listBudgets))!;
      expect(budgets.single.totalLimitMinorUnits, 2000000);
      final lines = (await tester.runAsync(
        () => services.budgets.linesFor(budgets.single.uuid),
      ))!;
      expect(lines.single.limitMinorUnits, 600000);
      expect(lines.single.categoryId, 'food');
      await closeServices(tester, services);
    });

    testWidgets('Home shows the budget overview with pace text', (
      tester,
    ) async {
      final services = (await tester.runAsync(() async {
        final s = await createTestServices();
        final bank = await s.accounts.createAccount(name: 'B', kind: 'bank');
        await s.budgets.saveBudget(
          BudgetDraft(
            name: 'November',
            periodKind: 'monthly',
            startDate: DateTime.now(),
            totalLimit: inr(1000000),
          ),
        );
        await s.entries.create(
          EntryDraft(
            kind: EntryKind.expense,
            amount: inr(250000),
            occurredAt: DateTime.now(),
            paymentChannel: 'UPI',
            accountUuid: bank.uuid,
            categoryId: 'food',
          ),
        );
        return s;
      }))!;
      await pumpWithServices(tester, services, const DashboardPage());

      expect(find.byKey(const Key('budget-overview')), findsOneWidget);
      expect(find.text('₹2,500.00 of ₹10,000.00'), findsOneWidget);
      expect(find.textContaining('25% used'), findsOneWidget);
      await closeServices(tester, services);
    });
  });
}
