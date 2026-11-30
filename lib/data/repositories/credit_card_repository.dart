// Credit cards, statements and EMI plans (Module 6).
//
// A card is a profile on a `credit_card_liability` account: purchases on
// the card are ordinary expenses on that account and bill payments are
// ordinary `card_payment` transactions, so every balance still comes
// from the ledger. Statements hold totals only (never copies of
// transactions). EMI instalments, when recorded, are ordinary expenses
// linked through `financial_transactions.emi_schedule_id`.
//
// Security: only the last four card digits are stored (see
// core/security/masking.dart); reminder text never shows amounts,
// account names or card numbers.

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/domain/credit_card.dart';
import '../../core/domain/ledger/posting_rules.dart';
import '../../core/domain/money.dart';
import '../../core/domain/reporting.dart';
import '../../core/notifications/reminder_scheduler.dart';
import '../../core/security/masking.dart';
import '../database/v2/app_database_v2.dart';
import 'account_repository.dart';
import 'financial_transaction_repository.dart';

/// OS notification id ranges, so card and EMI reminders never collide
/// with recurring reminders (occurrence ids) or budget alerts (900000+).
const int cardReminderIdBase = 1000000;
const int emiReminderIdBase = 2000000;

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

DateTime _nextDay(DateTime d) => DateTime(d.year, d.month, d.day + 1);

class CardDraft {
  const CardDraft({
    required this.name,
    required this.billingDay,
    required this.dueDay,
    this.issuer,
    this.lastFourDigits,
    this.creditLimit,
    this.reminderDaysBefore = 3,
    this.openingOutstanding,
  });

  /// The card account's name.
  final String name;
  final String? issuer;

  /// Raw user input; normalised by [parseLastFourDigits].
  final String? lastFourDigits;
  final Money? creditLimit;
  final int billingDay;
  final int dueDay;
  final int? reminderDaysBefore;

  /// Amount already owed when a new card account is created (positive).
  /// Ignored when updating or attaching to an existing account.
  final Money? openingOutstanding;
}

/// A card with its derived figures.
class CardView {
  const CardView({
    required this.card,
    required this.account,
    required this.outstanding,
    required this.nextDueDate,
    this.latestStatement,
    this.latestStatementPaid,
  });

  final CreditCard card;
  final Account account;

  /// What is owed now (from the ledger). Negative is a credit balance.
  final Money outstanding;

  /// The latest statement's due date while it is unpaid; otherwise the
  /// next due date from the card's billing and due days.
  final DateTime nextDueDate;
  final CardStatement? latestStatement;
  final Money? latestStatementPaid;

  Money? get creditLimit => card.creditLimitMinorUnits == null
      ? null
      : Money(card.creditLimitMinorUnits!, account.currencyCode);

  Money? get available {
    final limit = creditLimit;
    return limit == null ? null : limit - outstanding;
  }

  int? get utilisation => utilisationPercent(outstanding, creditLimit);

  String get masked => maskedCardNumber(card.lastFourDigits);

  StatementPaymentStatus? statusOn(DateTime today) {
    final statement = latestStatement;
    if (statement == null) {
      return null;
    }
    return statementStatus(
      totalDueMinorUnits: statement.totalDueMinorUnits,
      minimumDueMinorUnits: statement.minimumDueMinorUnits,
      paidMinorUnits: latestStatementPaid?.amountMinorUnits ?? 0,
      dueDate: statement.dueDate,
      today: today,
    );
  }
}

class StatementDraft {
  const StatementDraft({
    required this.periodStart,
    required this.periodEnd,
    required this.statementDate,
    required this.dueDate,
    required this.totalDue,
    required this.minimumDue,
    this.previousBalance,
    this.payments,
    this.purchases,
    this.refunds,
    this.fees,
    this.taxes,
  });

  final DateTime periodStart;
  final DateTime periodEnd;
  final DateTime statementDate;
  final DateTime dueDate;
  final Money totalDue;
  final Money minimumDue;
  final Money? previousBalance;
  final Money? payments;
  final Money? purchases;
  final Money? refunds;
  final Money? fees;
  final Money? taxes;
}

class StatementView {
  const StatementView({
    required this.statement,
    required this.paid,
    required this.ledgerBalanceAtEnd,
  });

  final CardStatement statement;

  /// Card payments made after the statement period, until the next
  /// statement's period ends.
  final Money paid;

  /// What the app's ledger says was owed at the end of the period.
  final Money ledgerBalanceAtEnd;

  Money get totalDue => Money(statement.totalDueMinorUnits, paid.currencyCode);

  Money get remaining {
    final left = totalDue - paid;
    return left.isNegative ? Money.zero(paid.currencyCode) : left;
  }

  /// Statement total minus the app's balance; zero when they agree.
  Money get difference => totalDue - ledgerBalanceAtEnd;

  StatementPaymentStatus statusOn(DateTime today) => statementStatus(
    totalDueMinorUnits: statement.totalDueMinorUnits,
    minimumDueMinorUnits: statement.minimumDueMinorUnits,
    paidMinorUnits: paid.amountMinorUnits,
    dueDate: statement.dueDate,
    today: today,
  );
}

class EmiDraft {
  const EmiDraft({
    required this.title,
    required this.total,
    required this.instalment,
    required this.count,
    required this.firstDue,
    this.creditCardUuid,
    this.accountUuid,
    this.categoryId,
    this.recordsTransactions = true,
    this.alreadyPaid = 0,
    this.interestRateBasisPoints,
    this.reminderDaysBefore = 1,
    this.originTransactionUuid,
  });

  final String title;
  final Money total;
  final Money instalment;
  final int count;
  final DateTime firstDue;

  /// Exactly one of [creditCardUuid] (card EMI) and [accountUuid] (loan
  /// EMI paid from that account) is set.
  final String? creditCardUuid;
  final String? accountUuid;
  final String? categoryId;
  final bool recordsTransactions;

  /// Instalments already paid before tracking started.
  final int alreadyPaid;
  final int? interestRateBasisPoints;
  final int? reminderDaysBefore;
  final String? originTransactionUuid;
}

class EmiView {
  const EmiView({
    required this.schedule,
    required this.plan,
    required this.paidCount,
    required this.payingAccountUuid,
    this.cardName,
  });

  final EmiSchedule schedule;
  final EmiPlan plan;

  /// Linked active instalment transactions plus manually counted ones.
  final int paidCount;

  /// The account instalments are recorded on: the card's account, or
  /// the loan's paying account.
  final String payingAccountUuid;
  final String? cardName;

  bool get isComplete => paidCount >= plan.count;

  int get nextNumber => paidCount + 1;

  DateTime? get nextDue => isComplete ? null : plan.dueOf(nextNumber);

  Money? get nextAmount => isComplete ? null : plan.amountOf(nextNumber);

  Money get remaining => plan.remainingAfter(paidCount.clamp(0, plan.count));
}

class CreditCardRepository {
  CreditCardRepository(
    this._database,
    this._accounts,
    this._transactions, {
    DateTime Function()? clock,
    String Function()? uuidGenerator,
  }) : _clock = clock ?? DateTime.now,
       _newUuid = uuidGenerator ?? (() => const Uuid().v4());

  final AppDatabaseV2 _database;
  final AccountRepository _accounts;
  final FinancialTransactionRepository _transactions;
  final DateTime Function() _clock;
  final String Function() _newUuid;

  static Never _fail(String message) =>
      throw PostingValidationException(message);

  /// Re-runs [load] whenever cards, statements, EMIs or the ledger change.
  Stream<T> watch<T>(Future<T> Function() load) async* {
    yield await load();
    await for (final _ in _database.tableUpdates(
      TableUpdateQuery.onAllTables([
        _database.creditCards,
        _database.cardStatements,
        _database.emiSchedules,
        _database.accounts,
        _database.financialTransactions,
        _database.postings,
      ]),
    )) {
      yield await load();
    }
  }

  // ---------------------------------------------------------------
  // Cards.
  // ---------------------------------------------------------------

  CreditCardsCompanion _cardCompanion(CardDraft d) {
    String? lastFour;
    try {
      lastFour = parseLastFourDigits(d.lastFourDigits);
    } on FormatException catch (e) {
      _fail(e.message);
    }
    if (d.billingDay < 1 || d.billingDay > 31) {
      _fail('The statement day must be 1 to 31.');
    }
    if (d.dueDay < 1 || d.dueDay > 31) {
      _fail('The due day must be 1 to 31.');
    }
    final limit = d.creditLimit;
    if (limit != null && (!limit.isPositive || limit.currencyCode != 'INR')) {
      _fail('The credit limit must be greater than zero.');
    }
    final reminder = d.reminderDaysBefore;
    if (reminder != null && (reminder < 0 || reminder > 30)) {
      _fail('Reminders can be 0 to 30 days before.');
    }
    final issuer = d.issuer?.trim();
    return CreditCardsCompanion(
      issuer: Value(issuer == null || issuer.isEmpty ? null : issuer),
      lastFourDigits: Value(lastFour),
      creditLimitMinorUnits: Value(limit?.amountMinorUnits),
      billingDayOfMonth: Value(d.billingDay),
      dueDayOfMonth: Value(d.dueDay),
      reminderDaysBefore: Value(reminder),
    );
  }

  /// Creates a credit-card account and its card profile atomically.
  Future<CreditCard> createCard(CardDraft draft) async {
    if (draft.name.trim().isEmpty) {
      _fail('Give the card a name.');
    }
    final companion = _cardCompanion(draft);
    final opening = draft.openingOutstanding;
    if (opening != null && opening.isNegative) {
      _fail('The amount owed cannot be negative.');
    }
    return _database.transaction(() async {
      final account = await _accounts.createAccount(
        name: draft.name.trim(),
        kind: 'credit_card_liability',
        openingBalance: opening == null || opening.isZero ? null : opening,
      );
      return _insertCard(account.uuid, companion);
    });
  }

  /// Adds a card profile to an existing credit-card account.
  Future<CreditCard> attachCard(String accountUuid, CardDraft draft) async {
    final companion = _cardCompanion(draft);
    return _database.transaction(() async {
      final account = await _accounts.getAccountByUuid(accountUuid);
      if (account == null || account.kind != 'credit_card_liability') {
        _fail('Choose a credit card account.');
      }
      if (await cardForAccount(accountUuid) != null) {
        _fail('This account already has card details.');
      }
      return _insertCard(accountUuid, companion);
    });
  }

  Future<CreditCard> _insertCard(
    String accountUuid,
    CreditCardsCompanion companion,
  ) async {
    final uuid = _newUuid();
    await _database
        .into(_database.creditCards)
        .insert(
          companion.copyWith(
            uuid: Value(uuid),
            accountId: Value(accountUuid),
            createdAt: Value(_clock()),
          ),
        );
    return (await cardByUuid(uuid))!;
  }

  /// Updates the card details and renames its account.
  Future<CreditCard> updateCard(String uuid, CardDraft draft) async {
    if (draft.name.trim().isEmpty) {
      _fail('Give the card a name.');
    }
    final companion = _cardCompanion(draft);
    return _database.transaction(() async {
      final card = await _requireCard(uuid);
      await (_database.update(
        _database.creditCards,
      )..where((t) => t.uuid.equals(uuid))).write(companion);
      await _accounts.updateAccountPresentation(
        card.accountId,
        name: draft.name.trim(),
      );
      return (await cardByUuid(uuid))!;
    });
  }

  /// Archiving a card archives its account; history and statements stay.
  Future<void> archiveCard(String uuid) async {
    final card = await _requireCard(uuid);
    await _accounts.archiveAccount(card.accountId);
  }

  Future<void> restoreCard(String uuid) async {
    final card = await _requireCard(uuid);
    await _accounts.restoreAccount(card.accountId);
  }

  Future<CreditCard?> cardByUuid(String uuid) {
    return (_database.select(
      _database.creditCards,
    )..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
  }

  Future<CreditCard?> cardForAccount(String accountUuid) {
    return (_database.select(
      _database.creditCards,
    )..where((t) => t.accountId.equals(accountUuid))).getSingleOrNull();
  }

  Future<CreditCard> _requireCard(String uuid) async {
    final card = await cardByUuid(uuid);
    if (card == null) {
      _fail('Unknown card: $uuid.');
    }
    return card;
  }

  /// Credit-card accounts that have no card details yet.
  Future<List<Account>> accountsWithoutCard() async {
    final cards = await _database.select(_database.creditCards).get();
    final withCard = cards.map((c) => c.accountId).toSet();
    final accounts = await _accounts.listAccounts(includeArchived: false);
    return accounts
        .where(
          (a) =>
              a.kind == 'credit_card_liability' && !withCard.contains(a.uuid),
        )
        .toList();
  }

  Future<ReportingPeriod> _balancesAsOf(DateTime endExclusive) async {
    return computeReporting(
      await _transactions.loadReportingSnapshot(
        periodStart: DateTime(1970),
        periodEndExclusive: endExclusive,
      ),
    );
  }

  /// Cards with balances and due dates, active first.
  Future<List<CardView>> listCards({bool includeArchived = false}) async {
    final cards = await _database.select(_database.creditCards).get();
    if (cards.isEmpty) {
      return const [];
    }
    final today = _day(_clock());
    final report = await _balancesAsOf(_nextDay(today));
    final views = <CardView>[];
    for (final card in cards) {
      final account = (await _accounts.getAccountByUuid(card.accountId))!;
      if (account.isArchived && !includeArchived) {
        continue;
      }
      views.add(await _view(card, account, report, today));
    }
    views.sort((a, b) {
      if (a.account.isArchived != b.account.isArchived) {
        return a.account.isArchived ? 1 : -1;
      }
      return a.account.name.toLowerCase().compareTo(
        b.account.name.toLowerCase(),
      );
    });
    return views;
  }

  Future<CardView?> cardView(String uuid) async {
    final card = await cardByUuid(uuid);
    if (card == null) {
      return null;
    }
    final account = (await _accounts.getAccountByUuid(card.accountId))!;
    final today = _day(_clock());
    return _view(card, account, await _balancesAsOf(_nextDay(today)), today);
  }

  Future<CardView> _view(
    CreditCard card,
    Account account,
    ReportingPeriod report,
    DateTime today,
  ) async {
    final outstanding =
        report.currentBalances[account.uuid] ??
        Money.zero(account.currencyCode);
    final latest =
        await (_database.select(_database.cardStatements)
              ..where((t) => t.creditCardId.equals(card.uuid))
              ..orderBy([
                (t) => OrderingTerm(
                  expression: t.periodEnd,
                  mode: OrderingMode.desc,
                ),
              ])
              ..limit(1))
            .getSingleOrNull();
    Money? paid;
    var nextDue = nextCardDueDate(
      today,
      card.billingDayOfMonth,
      card.dueDayOfMonth,
    );
    if (latest != null) {
      paid = await _paidTowards(latest, account.uuid, account.currencyCode);
      final settled = paid.amountMinorUnits >= latest.totalDueMinorUnits;
      if (!settled) {
        nextDue = latest.dueDate;
      } else if (!nextDue.isAfter(latest.dueDate)) {
        // The latest statement covers this due date and is paid; the
        // following cycle's due date is next.
        nextDue = dueDateForClosing(
          cycleEndFor(_nextDay(latest.periodEnd), card.billingDayOfMonth),
          card.billingDayOfMonth,
          card.dueDayOfMonth,
        );
      }
    }
    return CardView(
      card: card,
      account: account,
      outstanding: outstanding,
      nextDueDate: nextDue,
      latestStatement: latest,
      latestStatementPaid: paid,
    );
  }

  // ---------------------------------------------------------------
  // Statements.
  // ---------------------------------------------------------------

  Future<List<StatementView>> statements(String cardUuid) async {
    final card = await _requireCard(cardUuid);
    final account = (await _accounts.getAccountByUuid(card.accountId))!;
    final rows =
        await (_database.select(_database.cardStatements)
              ..where((t) => t.creditCardId.equals(cardUuid))
              ..orderBy([
                (t) => OrderingTerm(
                  expression: t.periodEnd,
                  mode: OrderingMode.desc,
                ),
              ]))
            .get();
    final views = <StatementView>[];
    for (final row in rows) {
      views.add(await _statementView(row, account));
    }
    return views;
  }

  Future<StatementView> _statementView(
    CardStatement row,
    Account account,
  ) async {
    final report = await _balancesAsOf(_nextDay(row.periodEnd));
    return StatementView(
      statement: row,
      paid: await _paidTowards(row, account.uuid, account.currencyCode),
      ledgerBalanceAtEnd:
          report.closingBalances[account.uuid] ??
          Money.zero(account.currencyCode),
    );
  }

  /// Active, unreversed card payments into [accountUuid] after the
  /// statement period and before the next statement's period ends.
  Future<Money> _paidTowards(
    CardStatement statement,
    String accountUuid,
    String currencyCode,
  ) async {
    final next =
        await (_database.select(_database.cardStatements)
              ..where(
                (t) =>
                    t.creditCardId.equals(statement.creditCardId) &
                    t.periodEnd.isBiggerThanValue(statement.periodEnd),
              )
              ..orderBy([(t) => OrderingTerm(expression: t.periodEnd)])
              ..limit(1))
            .getSingleOrNull();
    final from = _nextDay(statement.periodEnd);
    final query = _database.select(_database.financialTransactions)
      ..where(
        (t) =>
            t.kind.equals('card_payment') &
            t.status.equals('active') &
            t.destinationAccountId.equals(accountUuid) &
            t.occurredAt.isBiggerOrEqualValue(from),
      );
    if (next != null) {
      final until = _nextDay(next.periodEnd);
      query.where((t) => t.occurredAt.isSmallerThanValue(until));
    }
    var total = 0;
    for (final payment in await query.get()) {
      if (!await _transactions.isReversed(payment.uuid)) {
        total += payment.amountMinorUnits;
      }
    }
    return Money(total, currencyCode);
  }

  /// A pre-filled statement for the last completed cycle (or the cycle
  /// after the latest saved statement), with the app's balance at the
  /// end of the period as the total.
  Future<StatementDraft> suggestStatement(String cardUuid) async {
    final card = await _requireCard(cardUuid);
    final account = (await _accounts.getAccountByUuid(card.accountId))!;
    final billing = card.billingDayOfMonth;
    final today = _day(_clock());
    final latest =
        await (_database.select(_database.cardStatements)
              ..where((t) => t.creditCardId.equals(cardUuid))
              ..orderBy([
                (t) => OrderingTerm(
                  expression: t.periodEnd,
                  mode: OrderingMode.desc,
                ),
              ])
              ..limit(1))
            .getSingleOrNull();
    var end = lastClosedCycleEnd(today, billing);
    if (latest != null && !end.isAfter(latest.periodEnd)) {
      end = cycleEndFor(_nextDay(latest.periodEnd), billing);
    }
    final start = cycleStartFor(end, billing);
    final report = await _balancesAsOf(_nextDay(end));
    final owed =
        report.closingBalances[account.uuid] ??
        Money.zero(account.currencyCode);
    final total = owed.isNegative ? Money.zero(owed.currencyCode) : owed;
    // A common minimum due: 5% of the total, rounded to whole rupees.
    final minimum = Money(
      ((total.amountMinorUnits * 5 / 100) / 100).ceil() * 100,
      total.currencyCode,
    );
    return StatementDraft(
      periodStart: start,
      periodEnd: end,
      statementDate: end,
      dueDate: dueDateForClosing(end, billing, card.dueDayOfMonth),
      totalDue: total,
      minimumDue: minimum > total ? total : minimum,
    );
  }

  int? _optional(Money? m, String label) {
    if (m == null) {
      return null;
    }
    if (m.isNegative || m.currencyCode != 'INR') {
      _fail('$label cannot be negative.');
    }
    return m.amountMinorUnits;
  }

  /// Saves a manual statement (new, or the one with [uuid]). Reconciled
  /// statements cannot change.
  Future<CardStatement> saveStatement(
    String cardUuid,
    StatementDraft d, {
    String? uuid,
  }) async {
    final card = await _requireCard(cardUuid);
    if (d.totalDue.isNegative || d.minimumDue.isNegative) {
      _fail('Amounts cannot be negative.');
    }
    if (d.minimumDue > d.totalDue) {
      _fail('The minimum due cannot be more than the total due.');
    }
    final periodStart = _day(d.periodStart);
    final periodEnd = _day(d.periodEnd);
    if (periodEnd.isBefore(periodStart)) {
      _fail('The period must end after it starts.');
    }
    if (_day(d.dueDate).isBefore(periodEnd)) {
      _fail('The due date cannot be before the period ends.');
    }
    final companion = CardStatementsCompanion(
      creditCardId: Value(cardUuid),
      issuer: Value(card.issuer),
      maskedCardIdentity: Value(card.lastFourDigits),
      periodStart: Value(periodStart),
      periodEnd: Value(periodEnd),
      statementDate: Value(_day(d.statementDate)),
      dueDate: Value(_day(d.dueDate)),
      totalDueMinorUnits: Value(d.totalDue.amountMinorUnits),
      minimumDueMinorUnits: Value(d.minimumDue.amountMinorUnits),
      creditLimitMinorUnits: Value(card.creditLimitMinorUnits),
      previousBalanceMinorUnits: Value(
        _optional(d.previousBalance, 'Previous balance'),
      ),
      closingBalanceMinorUnits: Value(d.totalDue.amountMinorUnits),
      paymentsMinorUnits: Value(_optional(d.payments, 'Payments')),
      purchasesMinorUnits: Value(_optional(d.purchases, 'Purchases')),
      refundsMinorUnits: Value(_optional(d.refunds, 'Refunds')),
      feesMinorUnits: Value(_optional(d.fees, 'Fees')),
      taxesMinorUnits: Value(_optional(d.taxes, 'Taxes')),
      updatedAt: Value(_clock()),
    );
    return _database.transaction(() async {
      final clash =
          await (_database.select(_database.cardStatements)..where(
                (t) =>
                    t.creditCardId.equals(cardUuid) &
                    t.periodEnd.equals(periodEnd) &
                    (uuid == null
                        ? const Constant(true)
                        : t.uuid.equals(uuid).not()),
              ))
              .getSingleOrNull();
      if (clash != null) {
        _fail('A statement ending on this date already exists.');
      }
      if (uuid == null) {
        final newUuid = _newUuid();
        await _database
            .into(_database.cardStatements)
            .insert(
              companion.copyWith(
                uuid: Value(newUuid),
                source: const Value('manual'),
                createdAt: Value(_clock()),
              ),
            );
        return (await statementByUuid(newUuid))!;
      }
      final existing = await _requireStatement(uuid);
      if (existing.reconciliationStatus == 'reconciled') {
        _fail('A reconciled statement cannot be changed.');
      }
      await (_database.update(
        _database.cardStatements,
      )..where((t) => t.uuid.equals(uuid))).write(
        companion.copyWith(
          reconciliationStatus: const Value('unreconciled'),
          reconciliationNote: const Value(null),
        ),
      );
      return (await statementByUuid(uuid))!;
    });
  }

  Future<CardStatement?> statementByUuid(String uuid) {
    return (_database.select(
      _database.cardStatements,
    )..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
  }

  Future<CardStatement> _requireStatement(String uuid) async {
    final row = await statementByUuid(uuid);
    if (row == null) {
      _fail('Unknown statement: $uuid.');
    }
    return row;
  }

  Future<StatementView> statementView(String uuid) async {
    final row = await _requireStatement(uuid);
    final card = await _requireCard(row.creditCardId);
    final account = (await _accounts.getAccountByUuid(card.accountId))!;
    return _statementView(row, account);
  }

  /// Compares the statement total with the app's balance at the end of
  /// the period: equal marks it reconciled (then immutable); otherwise
  /// it is marked as a discrepancy with the difference noted. Fix a
  /// discrepancy with ordinary transactions (or Correct balance), then
  /// reconcile again.
  Future<StatementView> reconcile(String uuid) async {
    final view = await statementView(uuid);
    if (view.statement.reconciliationStatus == 'reconciled') {
      return view;
    }
    final matches = view.difference.isZero;
    await (_database.update(
      _database.cardStatements,
    )..where((t) => t.uuid.equals(uuid))).write(
      CardStatementsCompanion(
        reconciliationStatus: Value(matches ? 'reconciled' : 'discrepancy'),
        reconciliationNote: Value(
          matches
              ? null
              : 'Statement ${view.totalDue.format()}, app '
                    '${view.ledgerBalanceAtEnd.format()}: difference '
                    '${view.difference.format()}.',
        ),
        updatedAt: Value(_clock()),
      ),
    );
    return statementView(uuid);
  }

  Future<void> deleteStatement(String uuid) async {
    final row = await _requireStatement(uuid);
    if (row.reconciliationStatus == 'reconciled') {
      _fail('A reconciled statement cannot be deleted.');
    }
    if (row.importDocumentId != null) {
      _fail('An imported statement is removed with its import.');
    }
    await (_database.delete(
      _database.cardStatements,
    )..where((t) => t.uuid.equals(uuid))).go();
  }

  /// Pays a card bill: an ordinary card payment from [fromAccountUuid].
  Future<FinancialTransaction> payBill(
    String cardUuid, {
    required String fromAccountUuid,
    required Money amount,
    String paymentChannel = 'Bank Transfer',
    DateTime? occurredAt,
  }) async {
    final card = await _requireCard(cardUuid);
    return _transactions.createCardPayment(
      sourceAccountUuid: fromAccountUuid,
      cardAccountUuid: card.accountId,
      amount: amount,
      occurredAt: occurredAt ?? _clock(),
      paymentChannel: paymentChannel,
      description: 'Card bill payment',
    );
  }

  // ---------------------------------------------------------------
  // EMI plans.
  // ---------------------------------------------------------------

  Future<void> _validateEmi(EmiDraft d) async {
    if (d.title.trim().isEmpty) {
      _fail('Give the EMI a name.');
    }
    if ((d.creditCardUuid == null) == (d.accountUuid == null)) {
      _fail('Choose a card or a loan account.');
    }
    if (d.total.currencyCode != 'INR' || d.instalment.currencyCode != 'INR') {
      _fail('EMIs are INR only.');
    }
    final problem = EmiPlan.validate(
      total: d.total,
      instalment: d.instalment,
      count: d.count,
    );
    if (problem != null) {
      _fail(problem);
    }
    if (d.alreadyPaid < 0 || d.alreadyPaid > d.count) {
      _fail('Already paid must be 0 to ${d.count} instalments.');
    }
    final reminder = d.reminderDaysBefore;
    if (reminder != null && (reminder < 0 || reminder > 30)) {
      _fail('Reminders can be 0 to 30 days before.');
    }
    final rate = d.interestRateBasisPoints;
    if (rate != null && (rate < 0 || rate > 10000)) {
      _fail('The interest rate must be 0% to 100%.');
    }
    if (d.recordsTransactions && d.categoryId == null) {
      _fail('Choose a category for the instalments.');
    }
    if (d.creditCardUuid != null) {
      await _requireCard(d.creditCardUuid!);
    } else {
      final account = await _accounts.getAccountByUuid(d.accountUuid!);
      if (account == null) {
        _fail('Unknown account.');
      }
    }
  }

  EmiSchedulesCompanion _emiCompanion(EmiDraft d) => EmiSchedulesCompanion(
    title: Value(d.title.trim()),
    creditCardId: Value(d.creditCardUuid),
    accountId: Value(d.accountUuid),
    originTransactionId: Value(d.originTransactionUuid),
    categoryId: Value(d.categoryId),
    recordsTransactions: Value(d.recordsTransactions),
    totalMinorUnits: Value(d.total.amountMinorUnits),
    instalmentMinorUnits: Value(d.instalment.amountMinorUnits),
    totalInstalments: Value(d.count),
    manualPaidInstalments: Value(d.alreadyPaid),
    startDate: Value(_day(d.firstDue)),
    interestRateBasisPoints: Value(d.interestRateBasisPoints),
    reminderDaysBefore: Value(d.reminderDaysBefore),
  );

  /// Creates an EMI plan, or updates the plan with [uuid]. On update the
  /// manual count is kept consistent with instalments already recorded.
  Future<EmiSchedule> saveEmi(EmiDraft draft, {String? uuid}) async {
    await _validateEmi(draft);
    return _database.transaction(() async {
      if (uuid == null) {
        final newUuid = _newUuid();
        await _database
            .into(_database.emiSchedules)
            .insert(
              _emiCompanion(draft)
                  .copyWith(uuid: Value(newUuid), createdAt: Value(_clock())),
            );
        return (await emiByUuid(newUuid))!;
      }
      await _requireEmi(uuid);
      final linked = await _linkedInstalments(uuid);
      if (linked.length + draft.alreadyPaid > draft.count) {
        _fail(
          '${linked.length} instalments are already recorded; the plan '
          'cannot have fewer instalments than that.',
        );
      }
      await (_database.update(
        _database.emiSchedules,
      )..where((t) => t.uuid.equals(uuid))).write(_emiCompanion(draft));
      return (await emiByUuid(uuid))!;
    });
  }

  Future<EmiSchedule?> emiByUuid(String uuid) {
    return (_database.select(
      _database.emiSchedules,
    )..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
  }

  Future<EmiSchedule> _requireEmi(String uuid) async {
    final row = await emiByUuid(uuid);
    if (row == null) {
      _fail('Unknown EMI: $uuid.');
    }
    return row;
  }

  /// Active instalment transactions linked to a plan.
  Future<List<FinancialTransaction>> _linkedInstalments(String emiUuid) {
    return (_database.select(_database.financialTransactions)
          ..where(
            (t) => t.emiScheduleId.equals(emiUuid) & t.status.equals('active'),
          )
          ..orderBy([(t) => OrderingTerm(expression: t.occurredAt)]))
        .get();
  }

  Future<List<FinancialTransaction>> instalmentTransactions(String emiUuid) =>
      _linkedInstalments(emiUuid);

  Future<EmiView> _emiView(EmiSchedule row) async {
    final linked = await _linkedInstalments(row.uuid);
    String paying;
    String? cardName;
    if (row.creditCardId != null) {
      final card = (await cardByUuid(row.creditCardId!))!;
      paying = card.accountId;
      cardName = (await _accounts.getAccountByUuid(card.accountId))?.name;
    } else {
      paying = row.accountId!;
    }
    return EmiView(
      schedule: row,
      plan: EmiPlan(
        total: Money(row.totalMinorUnits, 'INR'),
        instalment: Money(row.instalmentMinorUnits, 'INR'),
        count: row.totalInstalments,
        firstDue: row.startDate,
      ),
      paidCount: row.manualPaidInstalments + linked.length,
      payingAccountUuid: paying,
      cardName: cardName,
    );
  }

  /// EMI plans (optionally of one card): active and unfinished first.
  Future<List<EmiView>> listEmis({String? cardUuid}) async {
    final query = _database.select(_database.emiSchedules);
    if (cardUuid != null) {
      query.where((t) => t.creditCardId.equals(cardUuid));
    }
    final views = <EmiView>[];
    for (final row in await query.get()) {
      views.add(await _emiView(row));
    }
    int rank(EmiView v) => !v.schedule.isActive
        ? 2
        : v.isComplete
        ? 1
        : 0;
    views.sort((a, b) {
      final byRank = rank(a).compareTo(rank(b));
      if (byRank != 0) {
        return byRank;
      }
      final aDue = a.nextDue ?? DateTime(9999);
      final bDue = b.nextDue ?? DateTime(9999);
      return aDue.compareTo(bDue);
    });
    return views;
  }

  Future<EmiView> emiView(String uuid) async =>
      _emiView(await _requireEmi(uuid));

  /// Records the next instalment. When the plan records transactions,
  /// an expense on the card (or loan paying account) is created and
  /// linked to the plan; otherwise the instalment is only counted.
  /// The expense is dated on the due day, or now when that is ahead.
  Future<FinancialTransaction?> payInstalment(
    String emiUuid, {
    Money? amount,
    String paymentChannel = 'Card',
  }) {
    return _database.transaction(() async {
      final view = await emiView(emiUuid);
      if (!view.schedule.isActive) {
        _fail('This EMI is paused.');
      }
      if (view.isComplete) {
        _fail('All instalments are already paid.');
      }
      if (!view.schedule.recordsTransactions) {
        await (_database.update(
          _database.emiSchedules,
        )..where((t) => t.uuid.equals(emiUuid))).write(
          EmiSchedulesCompanion(
            manualPaidInstalments: Value(
              view.schedule.manualPaidInstalments + 1,
            ),
          ),
        );
        return null;
      }
      final now = _clock();
      final due = view.nextDue!;
      final occurredAt = due.isBefore(_day(now))
          ? DateTime(due.year, due.month, due.day, 12)
          : now;
      final tx = await _transactions.createExpense(
        accountUuid: view.payingAccountUuid,
        categoryId: view.schedule.categoryId!,
        amount: amount ?? view.nextAmount!,
        occurredAt: occurredAt,
        paymentChannel: paymentChannel,
        description:
            '${view.schedule.title} EMI ${view.nextNumber}/${view.plan.count}',
      );
      await (_database.update(_database.financialTransactions)
            ..where((t) => t.uuid.equals(tx.uuid)))
          .write(FinancialTransactionsCompanion(emiScheduleId: Value(emiUuid)));
      return (await _transactions.getTransactionByUuid(tx.uuid))!;
    });
  }

  Future<void> setEmiActive(String uuid, bool active) async {
    await _requireEmi(uuid);
    await (_database.update(_database.emiSchedules)
          ..where((t) => t.uuid.equals(uuid)))
        .write(EmiSchedulesCompanion(isActive: Value(active)));
  }

  /// Deletes a plan. Recorded instalments stay as ordinary expenses
  /// (their link is cleared).
  Future<void> deleteEmi(String uuid) {
    return _database.transaction(() async {
      await (_database.update(
        _database.financialTransactions,
      )..where((t) => t.emiScheduleId.equals(uuid))).write(
        const FinancialTransactionsCompanion(emiScheduleId: Value(null)),
      );
      await (_database.delete(
        _database.emiSchedules,
      )..where((t) => t.uuid.equals(uuid))).go();
    });
  }

  // ---------------------------------------------------------------
  // Reminders.
  // ---------------------------------------------------------------

  static String _when(int days) => switch (days) {
    0 => 'today',
    1 => 'tomorrow',
    _ => 'in $days days',
  };

  /// Card bill and EMI reminders at 9:00 on the reminder day. Card bills
  /// are reminded only while something is owed. Text is masked: no
  /// amounts, account names or card numbers.
  Future<List<ScheduledReminder>> reminders() async {
    final now = _clock();
    final result = <ScheduledReminder>[];
    for (final view in await listCards()) {
      final days = view.card.reminderDaysBefore;
      if (days == null) {
        continue;
      }
      final statusOwed =
          view.latestStatement != null &&
          view.statusOn(now) != StatementPaymentStatus.paid &&
          !view.nextDueDate.isAfter(view.latestStatement!.dueDate);
      if (!statusOwed && !view.outstanding.isPositive) {
        continue;
      }
      final due = view.nextDueDate;
      final at = DateTime(due.year, due.month, due.day - days, 9);
      if (at.isAfter(now)) {
        result.add(
          ScheduledReminder(
            id: cardReminderIdBase + view.card.id,
            at: at,
            title: 'A credit card bill is due ${_when(days)}',
            body: 'Open Expense Tracker to see the amount and pay it.',
          ),
        );
      }
    }
    for (final view in await listEmis()) {
      final days = view.schedule.reminderDaysBefore;
      final due = view.nextDue;
      if (days == null || due == null || !view.schedule.isActive) {
        continue;
      }
      final at = DateTime(due.year, due.month, due.day - days, 9);
      if (at.isAfter(now)) {
        result.add(
          ScheduledReminder(
            id: emiReminderIdBase + view.schedule.id,
            at: at,
            title: '${view.schedule.title} EMI is due ${_when(days)}',
            body: 'Open Expense Tracker to record it.',
          ),
        );
      }
    }
    result.sort((a, b) => a.at.compareTo(b.at));
    return result;
  }
}
