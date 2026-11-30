import 'package:drift/drift.dart';

import 'accounts.dart';
import 'categories.dart';
import 'credit_cards.dart';
import 'financial_transactions.dart';

/// One import session (blueprint section 5.2, Module 7). Retained as
/// history; deleting a batch discards unconfirmed candidates and files.
@DataClassName('ImportBatch')
class ImportBatches extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  /// `camera`, `gallery`, `pdf`, `csv`, `share`, or `text`.
  TextColumn get sourceKind => text()();

  /// `in_progress`, `review`, `completed`, `partially_failed`, or
  /// `discarded`.
  TextColumn get state => text().withDefault(const Constant('in_progress'))();

  IntColumn get fileCount => integer().withDefault(const Constant(0))();

  IntColumn get confirmedCount => integer().withDefault(const Constant(0))();

  IntColumn get duplicateCount => integer().withDefault(const Constant(0))();

  /// Original files removed by retention or deletion (counts only).
  IntColumn get filesDeletedCount => integer().withDefault(const Constant(0))();

  DateTimeColumn get createdAt => dateTime()();

  DateTimeColumn get updatedAt => dateTime()();
}

/// One source file or shared text. Document-level metadata only: totals
/// live in the statement summary, lines in [ExtractionCandidates].
///
/// Mutual exclusion (normative): at most one of [accountId] and
/// [creditCardId] is set. Both null means unclassified.
@TableIndex(name: 'import_documents_hash', columns: {#contentHash})
class ImportDocuments extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  TextColumn get batchId => text().references(ImportBatches, #uuid)();

  @ReferenceName('importedDocuments')
  TextColumn get accountId => text().nullable().references(Accounts, #uuid)();

  @ReferenceName('importedCardDocuments')
  TextColumn get creditCardId =>
      text().nullable().references(CreditCards, #uuid)();

  /// `receipt`, `bank_statement`, `card_statement`, or `other`.
  TextColumn get documentKind => text().withDefault(const Constant('other'))();

  /// `image`, `pdf`, `csv`, or `text`.
  TextColumn get format => text()();

  TextColumn get originalFileName => text().nullable()();

  /// App-private staging path; null for text shares and once the file
  /// was removed by retention.
  TextColumn get storedPath => text().nullable()();

  TextColumn get mimeType => text().nullable()();

  IntColumn get pageCount => integer().nullable()();

  /// Classification confidence 0-100.
  IntColumn get classificationConfidence =>
      integer().withDefault(const Constant(0))();

  TextColumn get issuer => text().nullable()();

  DateTimeColumn get statementPeriodStart => dateTime().nullable()();

  DateTimeColumn get statementPeriodEnd => dateTime().nullable()();

  /// The password itself is never stored.
  BoolColumn get passwordProtected =>
      boolean().withDefault(const Constant(false))();

  /// SHA-256 of the content, for re-import detection.
  TextColumn get contentHash => text()();

  /// Confirmed CSV column mapping (JSON), when the format is CSV.
  TextColumn get csvMapping => text().nullable()();

  /// Card-statement totals found in the document (JSON), held only until
  /// the document is linked to a card; they then move to
  /// `card_statements` and this is cleared.
  TextColumn get pendingCardTotals => text().nullable()();

  DateTimeColumn get retentionExpiresAt => dateTime().nullable()();

  /// `pending`, `extracted`, `needs_password`, `needs_mapping`, or
  /// `failed`.
  TextColumn get state => text().withDefault(const Constant('pending'))();

  /// User-facing reason; never contains document content.
  TextColumn get failureReason => text().nullable()();

  DateTimeColumn get createdAt => dateTime()();

  @override
  List<String> get customConstraints => const [
    'CHECK (account_id IS NULL OR credit_card_id IS NULL)',
  ];
}

/// One parsed line awaiting review. Statement totals are never
/// candidates. [confirmedTransactionId] is the authoritative, unique link
/// to the transaction created on confirmation.
class ExtractionCandidates extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  TextColumn get documentId => text().references(ImportDocuments, #uuid)();

  IntColumn get lineIndex => integer()();

  DateTimeColumn get occurredAt => dateTime().nullable()();

  TextColumn get description => text().nullable()();

  TextColumn get merchant => text().nullable()();

  /// Always positive; [direction] gives the sign.
  IntColumn get amountMinorUnits => integer().nullable()();

  /// `debit` (money out of the account) or `credit` (money in).
  TextColumn get direction => text().withDefault(const Constant('debit'))();

  /// The amount text as found, kept for audit.
  TextColumn get rawAmountText => text().nullable()();

  TextColumn get reference => text().nullable()();

  TextColumn get channel => text().nullable()();

  IntColumn get runningBalanceMinorUnits => integer().nullable()();

  /// Per-field confidence (0-100) and source (`extracted`, `corrected`,
  /// `inferred`) as JSON: {"amount": {"c": 90, "s": "extracted"}, ...}.
  TextColumn get fieldMeta => text().withDefault(const Constant('{}'))();

  /// `expense`, `income`, or `transfer` when confirmed.
  TextColumn get entryKind => text().withDefault(const Constant('expense'))();

  @ReferenceName('candidateAccounts')
  TextColumn get accountId => text().nullable().references(Accounts, #uuid)();

  /// The other account of a transfer.
  @ReferenceName('candidateCounterAccounts')
  TextColumn get counterAccountId =>
      text().nullable().references(Accounts, #uuid)();

  TextColumn get categoryId =>
      text().nullable().references(Categories, #categoryId)();

  @ReferenceName('matchedCandidates')
  TextColumn get matchedTransactionId =>
      text().nullable().references(FinancialTransactions, #uuid)();

  IntColumn get duplicateScore => integer().nullable()();

  TextColumn get duplicateReason => text().nullable()();

  /// `pending`, `confirmed`, `duplicate_skipped`, `discarded`, or
  /// `undone` (confirmed, then its transaction was deleted by undo).
  TextColumn get state => text().withDefault(const Constant('pending'))();

  @ReferenceName('confirmedCandidates')
  TextColumn get confirmedTransactionId =>
      text().nullable().unique().references(FinancialTransactions, #uuid)();

  DateTimeColumn get reviewedAt => dateTime().nullable()();

  @override
  List<String> get customConstraints => const [
    'CHECK (amount_minor_units IS NULL OR amount_minor_units > 0)',
  ];
}

/// Totals and reconciliation of one imported bank statement.
@DataClassName('BankStatementSummary')
class BankStatementSummaries extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uuid => text().unique()();

  TextColumn get importDocumentId =>
      text().unique().references(ImportDocuments, #uuid)();

  TextColumn get accountId => text().nullable().references(Accounts, #uuid)();

  TextColumn get issuer => text().nullable()();

  /// Last four digits only.
  TextColumn get maskedAccountIdentity => text().nullable()();

  DateTimeColumn get periodStart => dateTime().nullable()();

  DateTimeColumn get periodEnd => dateTime().nullable()();

  /// Signed: a negative balance is an overdraft.
  IntColumn get openingBalanceMinorUnits => integer().nullable()();

  IntColumn get closingBalanceMinorUnits => integer().nullable()();

  IntColumn get totalDebitsMinorUnits => integer().nullable()();

  IntColumn get totalCreditsMinorUnits => integer().nullable()();

  IntColumn get lineCount => integer().withDefault(const Constant(0))();

  TextColumn get reconciliationStatus =>
      text().withDefault(const Constant('unreconciled'))();

  TextColumn get reconciliationNote => text().nullable()();
}
