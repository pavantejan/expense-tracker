import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';

import 'accounts.dart';
import 'app_settings.dart';
import 'budgets.dart';
import 'categories.dart';
import 'credit_cards.dart';
import 'financial_transactions.dart';
import 'imports.dart';
import 'ledger_accounts.dart';
import 'merchants_tags.dart';
import 'notifications.dart';
import 'postings.dart';
import 'recurring.dart';
import 'transaction_history.dart';
import 'transaction_tags.dart';
import 'transaction_templates.dart';

part 'app_database_v2.g.dart';

/// File-backed database identity for the V2 database.
///
/// Single source of truth for the production database name. The factory
/// requests exactly this name through the default opener; tests
/// substitute a fake opener and assert the requested name, so the
/// identity is verified by an automated test without Flutter platform
/// channels. The old `expense_tracker` identity is never requested by
/// V2 code.
const String expenseTrackerV2DatabaseName = 'expense_tracker_v2';

/// Opens the file-backed V2 database for [name].
///
/// The production implementation uses drift_flutter. Tests substitute
/// a fake implementation that records [name] and returns an in-memory
/// executor, which is the seam the factory-identity test uses.
typedef V2DatabaseOpener = QueryExecutor Function(String name);

/// The separate V2 database for the Module 1 financial model
/// (blueprint sections 5 and 7, ADR-005, ADR-014).
///
/// This class is deliberately separate from the existing [AppDatabase]:
/// different database identity ([expenseTrackerV2DatabaseName]),
/// different schema (version 8, created with `onCreate`), and no
/// migration from the v7 database. The old database file is never
/// opened by this code.
///
/// Production construction must go through the V2 database factory
/// (`lib/core/database/database_factory.dart`), which runs the
/// idempotent baseline seeding before returning the database. The
/// optional [executor] parameter is test-only: tests pass an
/// in-memory or file-backed executor. The optional [opener] parameter
/// is also test-only: tests substitute a fake opener to verify the
/// requested database name without platform channels. Constructing
/// this class directly without the factory does not seed the baseline.
///
/// Foreign keys are enforced: [MigrationStrategy.beforeOpen] enables
/// `PRAGMA foreign_keys = ON`, as required by Drift for SQLite.
/// Stage 1 tests verify enforcement by attempting an orphan insert
/// and by reading the pragma back; enforcement is never assumed.
@DriftDatabase(
  tables: [
    Accounts,
    LedgerAccounts,
    Categories,
    FinancialTransactions,
    Postings,
    TransactionHistory,
    AppSettings,
    Notifications,
    Merchants,
    Tags,
    TransactionTags,
    TransactionTemplates,
    Budgets,
    BudgetLines,
    BudgetAlerts,
    RecurringRules,
    ScheduledOccurrences,
    CreditCards,
    CardStatements,
    EmiSchedules,
    ImportBatches,
    ImportDocuments,
    ExtractionCandidates,
    BankStatementSummaries,
  ],
)
class AppDatabaseV2 extends _$AppDatabaseV2 {
  AppDatabaseV2([QueryExecutor? executor, V2DatabaseOpener? opener])
    : super(
        executor ?? (opener ?? _defaultOpener)(expenseTrackerV2DatabaseName),
      );

  static QueryExecutor _defaultOpener(String name) {
    return driftDatabase(name: name);
  }

  /// Schema history of the V2 database (fresh baseline 8, blueprint
  /// section 7.4; later changes are ordinary migrations):
  /// - 8: Module 1 baseline (created with `onCreate`).
  /// - 9: Module 2 merchants, tags, transaction tags, templates, and
  ///   `financial_transactions.merchant_id`.
  /// - 10: Module 4 budgets, budget lines, budget alerts.
  /// - 11: Module 5 recurring rules and scheduled occurrences.
  /// - 12: Module 6 credit cards, card statements, EMI schedules, and
  ///   `financial_transactions.emi_schedule_id`.
  /// - 13: Module 7 import batches, documents, extraction candidates,
  ///   bank statement summaries.
  @override
  int get schemaVersion => 13;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (Migrator m) async {
      await m.createAll();
    },
    onUpgrade: (Migrator m, int from, int to) async {
      if (from < 9) {
        await m.createTable(merchants);
        await m.createTable(tags);
        await m.createTable(transactionTags);
        await m.createIndex(transactionTagsTag);
        await m.createTable(transactionTemplates);
        await m.addColumn(
          financialTransactions,
          financialTransactions.merchantId,
        );
      }
      if (from < 10) {
        await m.createTable(budgets);
        await m.createTable(budgetLines);
        await m.createTable(budgetAlerts);
      }
      if (from < 11) {
        await m.createTable(recurringRules);
        await m.createTable(scheduledOccurrences);
      }
      if (from < 12) {
        await m.createTable(creditCards);
        await m.createTable(cardStatements);
        await m.createTable(emiSchedules);
        await m.addColumn(
          financialTransactions,
          financialTransactions.emiScheduleId,
        );
      }
      if (from < 13) {
        await m.createTable(importBatches);
        await m.createTable(importDocuments);
        await m.createIndex(importDocumentsHash);
        await m.createTable(extractionCandidates);
        await m.createTable(bankStatementSummaries);
      }
    },
    beforeOpen: (details) async {
      await customStatement('PRAGMA foreign_keys = ON');
    },
  );
}
