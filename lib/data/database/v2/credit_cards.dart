import 'package:drift/drift.dart';

import 'accounts.dart';
import 'categories.dart';
import 'financial_transactions.dart';

/// Card profile for a `credit_card_liability` account (blueprint
/// section 5.2, Module 6). One profile per account; the card's name is
/// the account's name and archiving the card archives the account.
///
/// Security (blueprint section 11.2): only the last four digits are
/// stored. Full card numbers, CVV and PIN are never stored anywhere.
class CreditCards extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  TextColumn get accountId => text().unique().references(Accounts, #uuid)();

  TextColumn get issuer => text().nullable()();

  /// Exactly four digits, or null when the user did not enter them.
  TextColumn get lastFourDigits => text().nullable()();

  IntColumn get creditLimitMinorUnits => integer().nullable()();

  /// Day the statement is generated (1-31; clamped in short months).
  IntColumn get billingDayOfMonth => integer()();

  /// Day the payment is due (1-31; clamped in short months). When it is
  /// not after the billing day, the due date falls in the next month.
  IntColumn get dueDayOfMonth => integer()();

  /// Days before the due date to remind; null means no reminder.
  IntColumn get reminderDaysBefore => integer().nullable()();

  DateTimeColumn get createdAt => dateTime()();

  @override
  List<String> get customConstraints => const [
    "CHECK (last_four_digits IS NULL OR last_four_digits GLOB '[0-9][0-9][0-9][0-9]')",
    'CHECK (credit_limit_minor_units IS NULL OR credit_limit_minor_units > 0)',
    'CHECK (billing_day_of_month BETWEEN 1 AND 31)',
    'CHECK (due_day_of_month BETWEEN 1 AND 31)',
    'CHECK (reminder_days_before IS NULL OR reminder_days_before BETWEEN 0 AND 30)',
  ];
}

/// One billing cycle of one card: statement totals only. Individual
/// lines are ordinary transactions, never copied here. Manual in
/// Module 6 (`importDocumentId` stays null until Module 7).
class CardStatements extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  TextColumn get creditCardId => text().references(CreditCards, #uuid)();

  /// Set by document import (Module 7); null for manual statements.
  TextColumn get importDocumentId => text().nullable().unique()();

  /// Snapshots of the card identity when the statement was saved.
  TextColumn get issuer => text().nullable()();

  TextColumn get maskedCardIdentity => text().nullable()();

  DateTimeColumn get periodStart => dateTime()();

  DateTimeColumn get periodEnd => dateTime()();

  DateTimeColumn get statementDate => dateTime()();

  DateTimeColumn get dueDate => dateTime()();

  IntColumn get totalDueMinorUnits => integer()();

  IntColumn get minimumDueMinorUnits => integer()();

  IntColumn get creditLimitMinorUnits => integer().nullable()();

  IntColumn get availableLimitMinorUnits => integer().nullable()();

  IntColumn get previousBalanceMinorUnits => integer().nullable()();

  IntColumn get closingBalanceMinorUnits => integer().nullable()();

  IntColumn get paymentsMinorUnits => integer().nullable()();

  IntColumn get purchasesMinorUnits => integer().nullable()();

  IntColumn get refundsMinorUnits => integer().nullable()();

  IntColumn get feesMinorUnits => integer().nullable()();

  IntColumn get taxesMinorUnits => integer().nullable()();

  /// `manual` or `import`.
  TextColumn get source => text().withDefault(const Constant('manual'))();

  /// `unreconciled`, `reconciled`, or `discrepancy`. A reconciled
  /// statement is immutable.
  TextColumn get reconciliationStatus =>
      text().withDefault(const Constant('unreconciled'))();

  TextColumn get reconciliationNote => text().nullable()();

  DateTimeColumn get createdAt => dateTime()();

  DateTimeColumn get updatedAt => dateTime()();

  @override
  List<Set<Column<Object>>> get uniqueKeys => [
    {creditCardId, periodEnd},
  ];

  @override
  List<String> get customConstraints => const [
    'CHECK (total_due_minor_units >= 0)',
    'CHECK (minimum_due_minor_units >= 0)',
    'CHECK (minimum_due_minor_units <= total_due_minor_units)',
    'CHECK (period_start <= period_end)',
  ];
}

/// An instalment plan on a card (card EMI) or paid from an account
/// (loan EMI): exactly one of [creditCardId] and [accountId] is set.
/// It spans billing cycles and is never owned by a statement.
///
/// Instalment k (1-based) is due k-1 months after [startDate] on the
/// same day (clamped in short months). When [recordsTransactions] is
/// true, paying an instalment records an expense linked through
/// `financial_transactions.emi_schedule_id`; otherwise instalments are
/// only counted (the purchase was already recorded in full).
class EmiSchedules extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  TextColumn get title => text()();

  @ReferenceName('cardEmis')
  TextColumn get creditCardId =>
      text().nullable().references(CreditCards, #uuid)();

  @ReferenceName('loanEmis')
  TextColumn get accountId => text().nullable().references(Accounts, #uuid)();

  /// The originating purchase, when known.
  @ReferenceName('originatedEmis')
  TextColumn get originTransactionId =>
      text().nullable().references(FinancialTransactions, #uuid)();

  /// Category of recorded instalments (required when
  /// [recordsTransactions] is true).
  TextColumn get categoryId =>
      text().nullable().references(Categories, #categoryId)();

  BoolColumn get recordsTransactions =>
      boolean().withDefault(const Constant(true))();

  IntColumn get totalMinorUnits => integer()();

  IntColumn get instalmentMinorUnits => integer()();

  IntColumn get totalInstalments => integer()();

  /// Instalments counted as paid without a linked transaction (paid
  /// before tracking began, or tracking-only plans).
  IntColumn get manualPaidInstalments =>
      integer().withDefault(const Constant(0))();

  /// Due date of the first instalment.
  DateTimeColumn get startDate => dateTime()();

  /// Display only (no interest is computed): rate x 100, e.g. 1450 is
  /// 14.50% a year.
  IntColumn get interestRateBasisPoints => integer().nullable()();

  IntColumn get reminderDaysBefore => integer().nullable()();

  BoolColumn get isActive => boolean().withDefault(const Constant(true))();

  DateTimeColumn get createdAt => dateTime()();

  @override
  List<String> get customConstraints => const [
    'CHECK ((credit_card_id IS NULL) <> (account_id IS NULL))',
    'CHECK (total_minor_units > 0)',
    'CHECK (instalment_minor_units > 0)',
    'CHECK (total_instalments BETWEEN 1 AND 600)',
    'CHECK (manual_paid_instalments >= 0)',
    'CHECK (reminder_days_before IS NULL OR reminder_days_before BETWEEN 0 AND 30)',
  ];
}
