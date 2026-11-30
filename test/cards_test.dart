import 'dart:io';

import 'package:drift/native.dart';
import 'package:expense_tracker/app/app_services.dart';
import 'package:expense_tracker/core/database/database_factory.dart';
import 'package:expense_tracker/core/domain/credit_card.dart';
import 'package:expense_tracker/core/domain/ledger/posting_rules.dart';
import 'package:expense_tracker/core/domain/money.dart';
import 'package:expense_tracker/core/notifications/reminder_scheduler.dart';
import 'package:expense_tracker/core/security/masking.dart';
import 'package:expense_tracker/core/sync/v2/drift_v2_sync_store.dart';
import 'package:expense_tracker/data/database/v2/app_database_v2.dart';
import 'package:expense_tracker/data/repositories/credit_card_repository.dart';
import 'package:expense_tracker/features/cards/cards_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test_helpers.dart';

Money inr(int minor) => Money(minor, 'INR');

class RecordingScheduler extends NoopReminderScheduler {
  List<ScheduledReminder> last = const [];

  @override
  Future<void> replaceScheduled(List<ScheduledReminder> reminders) async {
    last = reminders;
  }
}

void main() {
  group('card cycles and due dates', () {
    test('cycle containing a date, with clamping in short months', () {
      expect(cycleEndFor(DateTime(2026, 3, 10), 15), DateTime(2026, 3, 15));
      expect(cycleEndFor(DateTime(2026, 3, 16), 15), DateTime(2026, 4, 15));
      expect(cycleStartFor(DateTime(2026, 3, 10), 15), DateTime(2026, 2, 16));
      expect(cycleEndFor(DateTime(2026, 2, 10), 31), DateTime(2026, 2, 28));
      expect(cycleStartFor(DateTime(2026, 3, 10), 31), DateTime(2026, 3, 1));
      expect(
        lastClosedCycleEnd(DateTime(2026, 3, 10), 15),
        DateTime(2026, 2, 15),
      );
    });

    test('due date is next month unless the due day is after billing', () {
      expect(
        dueDateForClosing(DateTime(2026, 3, 15), 15, 5),
        DateTime(2026, 4, 5),
      );
      expect(
        dueDateForClosing(DateTime(2026, 3, 1), 1, 20),
        DateTime(2026, 3, 20),
      );
      expect(
        dueDateForClosing(DateTime(2026, 1, 31), 31, 30),
        DateTime(2026, 2, 28),
      );
    });

    test('next due date from the card days', () {
      expect(
        nextCardDueDate(DateTime(2026, 3, 3), 15, 5),
        DateTime(2026, 3, 5),
      );
      expect(
        nextCardDueDate(DateTime(2026, 3, 10), 15, 5),
        DateTime(2026, 4, 5),
      );
      expect(
        nextCardDueDate(DateTime(2026, 3, 5), 15, 5),
        DateTime(2026, 3, 5),
      );
    });

    test('statement payment status', () {
      StatementPaymentStatus status(int paid, {int day = 1}) => statementStatus(
        totalDueMinorUnits: 10000,
        minimumDueMinorUnits: 500,
        paidMinorUnits: paid,
        dueDate: DateTime(2026, 3, 5),
        today: DateTime(2026, 3, day),
      );
      expect(status(10000), StatementPaymentStatus.paid);
      expect(status(500), StatementPaymentStatus.minimumPaid);
      expect(status(100), StatementPaymentStatus.due);
      expect(status(100, day: 5), StatementPaymentStatus.due);
      expect(status(100, day: 6), StatementPaymentStatus.overdue);
    });

    test('utilisation', () {
      expect(utilisationPercent(inr(2500), inr(10000)), 25);
      expect(utilisationPercent(inr(-500), inr(10000)), 0);
      expect(utilisationPercent(inr(2500), null), isNull);
    });
  });

  group('EMI plan', () {
    test('last instalment absorbs rounding; monthly due dates clamp', () {
      final plan = EmiPlan(
        total: inr(100000),
        instalment: inr(33333),
        count: 3,
        firstDue: DateTime(2026, 1, 31),
      );
      expect(plan.amountOf(1), inr(33333));
      expect(plan.amountOf(3), inr(33334));
      expect(plan.dueOf(2), DateTime(2026, 2, 28));
      expect(plan.dueOf(3), DateTime(2026, 3, 31));
      expect(plan.remainingAfter(1), inr(66667));
      expect(plan.remainingAfter(3), inr(0));
    });

    test('validation', () {
      expect(
        EmiPlan.validate(total: inr(1000), instalment: inr(500), count: 3),
        contains('too small'),
      );
      expect(
        EmiPlan.validate(total: inr(1000), instalment: inr(500), count: 0),
        isNotNull,
      );
      expect(
        EmiPlan.validate(total: inr(1000), instalment: inr(500), count: 2),
        isNull,
      );
    });
  });

  group('card number masking', () {
    test('only the last four digits are accepted and shown', () {
      expect(parseLastFourDigits(' 12 34 '), '1234');
      expect(parseLastFourDigits(''), isNull);
      expect(
        () => parseLastFourDigits('4111111111111111'),
        throwsFormatException,
      );
      expect(() => parseLastFourDigits('12a4'), throwsFormatException);
      expect(maskedCardNumber('1234'), '•••• 1234');
      expect(maskedCardNumber(null), '');
    });
  });

  group('CreditCardRepository', () {
    late AppServices s;
    late CreditCardRepository repo;
    late String bank;
    var now = DateTime(2026, 3, 10, 10);

    setUp(() async {
      now = DateTime(2026, 3, 10, 10);
      final database = await const AppDatabaseV2Factory().create(
        executor: NativeDatabase.memory(),
      );
      s = AppServices(
        database: database,
        syncBackend: SignedOutBackend(),
        clock: () => now,
      );
      repo = s.cards;
      bank = (await s.accounts.createAccount(
        name: 'Bank',
        kind: 'bank',
        openingBalance: inr(10000000),
        openingOccurredAt: DateTime(2026, 1, 1),
      )).uuid;
    });

    tearDown(() => s.close());

    CardDraft draft({
      String? last4 = '1234',
      Money? opening,
      int billing = 15,
      int due = 5,
    }) => CardDraft(
      name: 'HDFC Card',
      issuer: 'HDFC',
      lastFourDigits: last4,
      creditLimit: inr(10000000),
      billingDay: billing,
      dueDay: due,
      openingOutstanding: opening,
    );

    test('a card is a credit-card account with a profile', () async {
      final card = await repo.createCard(draft(opening: inr(500000)));
      final account = (await s.accounts.getAccountByUuid(card.accountId))!;
      expect(account.kind, 'credit_card_liability');
      expect(account.name, 'HDFC Card');
      final view = (await repo.cardView(card.uuid))!;
      expect(view.outstanding, inr(500000));
      expect(view.available, inr(9500000));
      expect(view.utilisation, 5);
      expect(view.masked, '•••• 1234');
      expect(view.nextDueDate, DateTime(2026, 4, 5));
    });

    test('a full card number is rejected and nothing is written', () async {
      await expectLater(
        repo.createCard(draft(last4: '4111111111111111')),
        throwsA(isA<PostingValidationException>()),
      );
      final accounts = await s.accounts.listAccounts();
      expect(accounts.where((a) => a.kind == 'credit_card_liability'), isEmpty);
      expect(await s.database.select(s.database.creditCards).get(), isEmpty);
    });

    test('attach details to an existing card account, only once', () async {
      final account = await s.accounts.createAccount(
        name: 'Old card',
        kind: 'credit_card_liability',
      );
      expect(await repo.accountsWithoutCard(), hasLength(1));
      await repo.attachCard(account.uuid, draft());
      expect(await repo.accountsWithoutCard(), isEmpty);
      await expectLater(
        repo.attachCard(account.uuid, draft()),
        throwsA(isA<PostingValidationException>()),
      );
      await expectLater(
        repo.attachCard(bank, draft()),
        throwsA(isA<PostingValidationException>()),
      );
    });

    test('purchases and bill payments move the outstanding', () async {
      final card = await repo.createCard(draft());
      await s.transactions.createExpense(
        accountUuid: card.accountId,
        categoryId: 'food',
        amount: inr(250000),
        occurredAt: DateTime(2026, 3, 1),
        paymentChannel: 'Card',
      );
      expect((await repo.cardView(card.uuid))!.outstanding, inr(250000));
      final payment = await repo.payBill(
        card.uuid,
        fromAccountUuid: bank,
        amount: inr(100000),
      );
      expect(payment.kind, 'card_payment');
      expect((await repo.cardView(card.uuid))!.outstanding, inr(150000));
    });

    test('statement: suggest, pay, reconcile, then immutable', () async {
      final card = await repo.createCard(draft());
      await s.transactions.createExpense(
        accountUuid: card.accountId,
        categoryId: 'food',
        amount: inr(300000),
        occurredAt: DateTime(2026, 2, 20),
        paymentChannel: 'Card',
      );
      // After the cycle closing Mar 15 (not yet closed on Mar 10).
      await s.transactions.createExpense(
        accountUuid: card.accountId,
        categoryId: 'food',
        amount: inr(1000),
        occurredAt: DateTime(2026, 3, 1),
        paymentChannel: 'Card',
      );
      final suggested = await repo.suggestStatement(card.uuid);
      expect(suggested.periodStart, DateTime(2026, 1, 16));
      expect(suggested.periodEnd, DateTime(2026, 2, 15));
      expect(suggested.dueDate, DateTime(2026, 3, 5));
      expect(suggested.totalDue, inr(0), reason: 'nothing owed by Feb 15');

      now = DateTime(2026, 3, 20, 10);
      final next = await repo.suggestStatement(card.uuid);
      expect(next.periodEnd, DateTime(2026, 3, 15));
      expect(next.totalDue, inr(301000));
      expect(next.minimumDue, inr(15100));
      final statement = await repo.saveStatement(card.uuid, next);
      expect(statement.maskedCardIdentity, '1234');

      var view = (await repo.statements(card.uuid)).single;
      expect(view.statusOn(now), StatementPaymentStatus.due);
      expect(view.difference, inr(0));

      // A payment after the period counts towards the statement.
      await repo.payBill(
        card.uuid,
        fromAccountUuid: bank,
        amount: inr(301000),
        occurredAt: DateTime(2026, 3, 18),
      );
      view = (await repo.statements(card.uuid)).single;
      expect(view.paid, inr(301000));
      expect(view.statusOn(now), StatementPaymentStatus.paid);
      expect(
        (await repo.cardView(card.uuid))!.nextDueDate,
        DateTime(2026, 5, 5),
        reason: 'April 5 is settled; the next cycle is due in May',
      );

      final reconciled = await repo.reconcile(statement.uuid);
      expect(reconciled.statement.reconciliationStatus, 'reconciled');
      await expectLater(
        repo.saveStatement(card.uuid, next, uuid: statement.uuid),
        throwsA(isA<PostingValidationException>()),
      );
      await expectLater(
        repo.deleteStatement(statement.uuid),
        throwsA(isA<PostingValidationException>()),
      );
    });

    test('statement validation, duplicates and discrepancies', () async {
      final card = await repo.createCard(draft());
      final base = StatementDraft(
        periodStart: DateTime(2026, 1, 16),
        periodEnd: DateTime(2026, 2, 15),
        statementDate: DateTime(2026, 2, 15),
        dueDate: DateTime(2026, 3, 5),
        totalDue: inr(50000),
        minimumDue: inr(60000),
      );
      await expectLater(
        repo.saveStatement(card.uuid, base),
        throwsA(isA<PostingValidationException>()),
      );
      final ok = StatementDraft(
        periodStart: base.periodStart,
        periodEnd: base.periodEnd,
        statementDate: base.statementDate,
        dueDate: base.dueDate,
        totalDue: inr(50000),
        minimumDue: inr(2500),
      );
      final saved = await repo.saveStatement(card.uuid, ok);
      await expectLater(
        repo.saveStatement(card.uuid, ok),
        throwsA(isA<PostingValidationException>()),
      );
      final result = await repo.reconcile(saved.uuid);
      expect(result.statement.reconciliationStatus, 'discrepancy');
      expect(result.difference, inr(50000));
      expect(result.statement.reconciliationNote, contains('difference'));
      expect(
        (await repo.statements(card.uuid)).single.statusOn(now),
        StatementPaymentStatus.overdue,
      );
      await repo.deleteStatement(saved.uuid);
      expect(await repo.statements(card.uuid), isEmpty);
    });

    test('card EMI records linked instalments until complete', () async {
      final card = await repo.createCard(draft());
      final emi = await repo.saveEmi(
        EmiDraft(
          title: 'Phone',
          creditCardUuid: card.uuid,
          categoryId: 'shopping',
          total: inr(100000),
          instalment: inr(33333),
          count: 3,
          firstDue: DateTime(2026, 2, 5),
        ),
      );
      var view = await repo.emiView(emi.uuid);
      expect(view.nextDue, DateTime(2026, 2, 5));
      expect(view.remaining, inr(100000));

      final first = (await repo.payInstalment(emi.uuid))!;
      expect(first.emiScheduleId, emi.uuid);
      expect(first.kind, 'expense');
      expect(first.occurredAt, DateTime(2026, 2, 5, 12));
      expect(first.description, 'Phone EMI 1/3');
      expect((await repo.cardView(card.uuid))!.outstanding, inr(33333));

      await repo.payInstalment(emi.uuid);
      final last = (await repo.payInstalment(emi.uuid))!;
      expect(last.amountMinorUnits, 33334);
      view = await repo.emiView(emi.uuid);
      expect(view.isComplete, isTrue);
      expect(view.nextDue, isNull);
      await expectLater(
        repo.payInstalment(emi.uuid),
        throwsA(isA<PostingValidationException>()),
      );

      // Deleting a recorded instalment reopens it.
      await s.transactions.deleteTransaction(last.uuid);
      expect((await repo.emiView(emi.uuid)).paidCount, 2);

      // Deleting the plan keeps the expenses, without the link.
      await repo.deleteEmi(emi.uuid);
      final kept = (await s.transactions.getTransactionByUuid(first.uuid))!;
      expect(kept.status, 'active');
      expect(kept.emiScheduleId, isNull);
    });

    test('tracking-only loan EMI counts instalments', () async {
      final emi = await repo.saveEmi(
        EmiDraft(
          title: 'Car loan',
          accountUuid: bank,
          recordsTransactions: false,
          total: inr(1200000),
          instalment: inr(100000),
          count: 12,
          alreadyPaid: 4,
          firstDue: DateTime(2025, 11, 10),
          interestRateBasisPoints: 950,
        ),
      );
      expect((await repo.emiView(emi.uuid)).nextDue, DateTime(2026, 3, 10));
      expect(await repo.payInstalment(emi.uuid), isNull);
      final view = await repo.emiView(emi.uuid);
      expect(view.paidCount, 5);
      expect(view.remaining, inr(700000));
    });

    test('EMI validation', () async {
      final card = await repo.createCard(draft());
      Future<void> rejects(EmiDraft d) => expectLater(
        repo.saveEmi(d),
        throwsA(isA<PostingValidationException>()),
      );
      await rejects(
        EmiDraft(
          title: 'Both',
          creditCardUuid: card.uuid,
          accountUuid: bank,
          categoryId: 'shopping',
          total: inr(1000),
          instalment: inr(500),
          count: 2,
          firstDue: now,
        ),
      );
      await rejects(
        EmiDraft(
          title: 'No category',
          creditCardUuid: card.uuid,
          total: inr(1000),
          instalment: inr(500),
          count: 2,
          firstDue: now,
        ),
      );
      await rejects(
        EmiDraft(
          title: 'Too small',
          accountUuid: bank,
          recordsTransactions: false,
          total: inr(1000),
          instalment: inr(500),
          count: 3,
          firstDue: now,
        ),
      );
    });

    test('reminders are masked and only while something is owed', () async {
      final card = await repo.createCard(draft());
      expect(await repo.reminders(), isEmpty, reason: 'nothing owed');
      await s.transactions.createExpense(
        accountUuid: card.accountId,
        categoryId: 'food',
        amount: inr(250000),
        occurredAt: DateTime(2026, 3, 1),
        paymentChannel: 'Card',
      );
      await repo.saveEmi(
        EmiDraft(
          title: 'Phone',
          creditCardUuid: card.uuid,
          categoryId: 'shopping',
          total: inr(100000),
          instalment: inr(50000),
          count: 2,
          firstDue: DateTime(2026, 3, 20),
        ),
      );
      final reminders = await repo.reminders();
      expect(reminders, hasLength(2));
      final cardReminder = reminders.firstWhere(
        (r) => r.id >= cardReminderIdBase && r.id < emiReminderIdBase,
      );
      expect(cardReminder.at, DateTime(2026, 4, 2, 9));
      expect(cardReminder.title, 'A credit card bill is due in 3 days');
      final emiReminder = reminders.firstWhere(
        (r) => r.id >= emiReminderIdBase,
      );
      expect(emiReminder.at, DateTime(2026, 3, 19, 9));
      for (final r in reminders) {
        expect('${r.title} ${r.body}', isNot(contains('₹')));
        expect('${r.title} ${r.body}', isNot(contains('1234')));
        expect('${r.title} ${r.body}', isNot(contains('HDFC')));
      }
    });

    test('Sheets rows carry the card id in column S', () async {
      final card = await repo.createCard(draft());
      final purchase = await s.transactions.createExpense(
        accountUuid: card.accountId,
        categoryId: 'food',
        amount: inr(1000),
        occurredAt: DateTime(2026, 3, 1),
        paymentChannel: 'Card',
      );
      final payment = await repo.payBill(
        card.uuid,
        fromAccountUuid: bank,
        amount: inr(1000),
      );
      final bankSpend = await s.transactions.createExpense(
        accountUuid: bank,
        categoryId: 'food',
        amount: inr(1000),
        occurredAt: DateTime(2026, 3, 1),
        paymentChannel: 'UPI',
      );
      final pending = await DriftV2SyncStore(
        s.database,
        s.transactions,
      ).getPending();
      String cardIdOf(String uuid) =>
          pending.firstWhere((i) => i.source.uuid == uuid).source.cardId;
      expect(cardIdOf(purchase.uuid), card.uuid);
      expect(cardIdOf(payment.uuid), card.uuid);
      expect(cardIdOf(bankSpend.uuid), '');
    });

    test('archiving a card archives its account', () async {
      final card = await repo.createCard(draft());
      await repo.archiveCard(card.uuid);
      expect(
        (await s.accounts.getAccountByUuid(card.accountId))!.isArchived,
        isTrue,
      );
      expect(await repo.listCards(), isEmpty);
      expect(await repo.listCards(includeArchived: true), hasLength(1));
      await repo.restoreCard(card.uuid);
      expect(await repo.listCards(), hasLength(1));
    });
  });

  test('runRecurring schedules card and EMI reminders too', () async {
    final scheduler = RecordingScheduler();
    final database = await const AppDatabaseV2Factory().create(
      executor: NativeDatabase.memory(),
    );
    final s = AppServices(
      database: database,
      syncBackend: SignedOutBackend(),
      reminders: scheduler,
    );
    addTearDown(s.close);
    final bank = await s.accounts.createAccount(name: 'Bank', kind: 'bank');
    await s.cards.saveEmi(
      EmiDraft(
        title: 'Loan',
        accountUuid: bank.uuid,
        recordsTransactions: false,
        total: inr(200000),
        instalment: inr(100000),
        count: 2,
        firstDue: DateTime.now().add(const Duration(days: 10)),
      ),
    );
    await s.runRecurring();
    expect(scheduler.last, hasLength(1));
    expect(scheduler.last.single.id, greaterThanOrEqualTo(emiReminderIdBase));
  });

  test('v11 to v12 migration adds card tables and the EMI link', () async {
    final schema = File('test/fixtures/schema_v11.sql').readAsStringSync();
    final db = AppDatabaseV2(
      NativeDatabase.memory(
        setup: (raw) {
          if (raw.select('PRAGMA user_version').single.values.first != 0) {
            return;
          }
          raw.execute(schema);
          raw.execute('PRAGMA user_version = 11');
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
    expect(await db.select(db.creditCards).get(), isEmpty);
    expect(await db.select(db.cardStatements).get(), isEmpty);
    expect(await db.select(db.emiSchedules).get(), isEmpty);
    final columns = await db
        .customSelect('PRAGMA table_info(financial_transactions)')
        .get();
    expect(columns.map((c) => c.data['name']), contains('emi_schedule_id'));
  });

  group('card screens', () {
    testWidgets('add a card, pay its bill, add a statement', (tester) async {
      final services = (await tester.runAsync(() async {
        final s = await createTestServices();
        await s.accounts.createAccount(
          name: 'Bank',
          kind: 'bank',
          openingBalance: inr(10000000),
          openingOccurredAt: DateTime(2025, 1, 1),
        );
        return s;
      }))!;
      await pumpWithServices(tester, services, const CardsPage());
      expect(find.text('No credit cards yet'), findsOneWidget);

      await tester.tap(find.text('Add card'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('card-name')), 'Axis Ace');
      await tester.enterText(find.byKey(const Key('card-last-four')), '4321');
      await tester.enterText(find.byKey(const Key('card-limit')), '100000');
      await tester.enterText(find.byKey(const Key('card-owed')), '5000');
      await tester.tap(find.byKey(const Key('save-card')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Axis Ace  •••• 4321'), findsOneWidget);
      expect(find.text('Owed ₹5,000.00'), findsOneWidget);

      await tester.tap(find.text('Axis Ace  •••• 4321'));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('pay-card-bill')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Pay card bill'), findsOneWidget);
      await tester.tap(find.byKey(const Key('pay-bill-confirm')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Owed ₹0.00'), findsOneWidget);

      await tester.tap(find.byKey(const Key('add-statement')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('statement-total')), '1200');
      await tester.enterText(find.byKey(const Key('statement-minimum')), '100');
      await tester.tap(find.byKey(const Key('save-statement')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Total ₹1,200.00'), findsOneWidget);

      final card = (await tester.runAsync(() => services.cards.listCards()))!
          .single;
      expect(card.card.lastFourDigits, '4321');
      await tester.pump(const Duration(seconds: 6));
      await closeServices(tester, services);
    });

    testWidgets('add a loan EMI and record an instalment', (tester) async {
      final services = (await tester.runAsync(() async {
        final s = await createTestServices();
        await s.accounts.createAccount(
          name: 'Bank',
          kind: 'bank',
          openingBalance: inr(10000000),
          openingOccurredAt: DateTime(2025, 1, 1),
        );
        return s;
      }))!;
      await pumpWithServices(tester, services, const CardsPage());
      await tester.tap(find.byKey(const Key('add-card-or-emi')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-emi-option')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pumpAndSettle();
      // No cards yet, so switch to a loan paid from the bank.
      await tester.tap(find.text('Loan EMI'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('emi-title')), 'Bike loan');
      await tester.enterText(find.byKey(const Key('emi-total')), '30000');
      await tester.enterText(find.byKey(const Key('emi-count')), '3');
      await tester.pumpAndSettle();
      expect(find.textContaining('₹10,000.00 (split evenly)'), findsOneWidget);
      await tester.tap(find.byKey(const Key('save-emi')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Bike loan'), findsOneWidget);
      expect(find.textContaining('0 of 3 paid'), findsOneWidget);

      final emi = (await tester.runAsync(() => services.cards.listEmis()))!
          .single;
      await tester.tap(find.byKey(Key('emi-menu-${emi.schedule.uuid}')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Record instalment'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('amount-dialog-ok')));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('1 of 3 paid'), findsOneWidget);
      final txs = (await tester.runAsync(
        () => services.cards.instalmentTransactions(emi.schedule.uuid),
      ))!;
      expect(txs.single.description, 'Bike loan EMI 1/3');
      await tester.pump(const Duration(seconds: 6));
      await closeServices(tester, services);
    });
  });
}
