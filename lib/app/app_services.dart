import 'dart:async';

import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:flutter/widgets.dart';

import '../core/backup/backup_codec.dart';
import '../core/backup/file_gateway.dart';
import '../core/database/database_factory.dart';
import '../core/import/import_platform.dart';
import '../core/notifications/notification_manager.dart';
import '../core/notifications/reminder_scheduler.dart';
import '../core/sync/sync_coordinator.dart';
import '../core/sync/v2/drift_v2_sync_store.dart';
import '../core/sync/v2/google_sheets_v2_backend.dart';
import '../core/sync/v2/sheets_v2_engine.dart';
import '../data/database/v2/app_database_v2.dart';
import '../data/notifications/notification.dart';
import '../data/repositories/account_repository.dart';
import '../data/repositories/budget_repository.dart';
import '../data/repositories/category_repository.dart';
import '../data/repositories/credit_card_repository.dart';
import '../data/repositories/financial_transaction_repository.dart';
import '../data/repositories/import_repository.dart';
import '../data/repositories/ledger_query_service.dart';
import '../data/repositories/merchant_tag_repository.dart';
import '../data/repositories/quick_entry_service.dart';
import '../data/repositories/recurring_repository.dart';
import '../data/repositories/template_repository.dart';

void _notifyBudgetAlert(BudgetAlertEvent event) {
  NotificationManager.instance.add(
    type: NotificationType.budgetAlert,
    title: event.title,
    message: event.message,
  );
}

/// The app's composition root (ADR-014): the one V2 database and the
/// services built on it. Replaces the old global database singleton.
/// Production code opens it once in `main`; tests construct it over an
/// in-memory database and close it in the test body.
class AppServices {
  /// [syncBackend] defaults to the real Google Sheets V2 backend;
  /// tests pass a fake. [files] defaults to the platform file pickers.
  /// [clock] is a test seam for the repositories. When
  /// [watchBudgetAlerts] is true, budget thresholds are checked after
  /// every ledger or budget change and new alerts go to [onBudgetAlert]
  /// (default: the in-app notification list).
  AppServices({
    required this.database,
    SheetsV2SyncBackend? syncBackend,
    FileGateway? files,
    DateTime Function()? clock,
    bool watchBudgetAlerts = false,
    void Function(BudgetAlertEvent event)? onBudgetAlert,
    ReminderScheduler? reminders,
    ImportStorage? importStorage,
    DocumentReader? documentReader,
    ImportPicker? importPicker,
    ShareIntake? shareIntake,
  }) : reminders = reminders ?? const NoopReminderScheduler(),
       importPicker = importPicker ?? const PlatformImportPicker(),
       shareIntake = shareIntake ?? const NoShareIntake(),
       accounts = AccountRepository(database, clock: clock),
       categories = CategoryRepository(database),
       transactions = FinancialTransactionRepository(database, clock: clock),
       merchantsTags = MerchantTagRepository(database, clock: clock),
       templates = TemplateRepository(database, clock: clock),
       backup = BackupCodec(database, clock: clock),
       files = files ?? const PlatformFileGateway(),
       _onBudgetAlert = onBudgetAlert ?? _notifyBudgetAlert {
    queries = LedgerQueryService(database, transactions);
    entries = QuickEntryService(
      database,
      transactions,
      accounts,
      merchantsTags,
      templates,
    );
    budgets = BudgetRepository(database, transactions, clock: clock);
    recurring = RecurringRepository(database, entries, clock: clock);
    cards = CreditCardRepository(
      database,
      accounts,
      transactions,
      clock: clock,
    );
    imports = ImportRepository(
      database,
      transactions,
      entries,
      importStorage ?? const PlatformImportStorage(),
      documentReader ?? PlatformDocumentReader(),
      clock: clock,
    );
    sync = SheetsSyncCoordinator(
      backend: syncBackend ?? GoogleSheetsV2Backend.instance,
      store: DriftV2SyncStore(database, transactions),
    );
    if (watchBudgetAlerts) {
      _budgetWatch = database
          .tableUpdates(
            TableUpdateQuery.onAllTables([
              database.financialTransactions,
              database.postings,
              database.budgets,
              database.budgetLines,
            ]),
          )
          .listen((_) => unawaited(checkBudgetAlerts()));
    }
  }

  /// Opens (or creates on first launch) the `expense_tracker_v2`
  /// database. The old `expense_tracker` file is never opened.
  static Future<AppServices> open() async {
    final database = await const AppDatabaseV2Factory().create();
    final reminders = PlatformReminderScheduler();
    var alertId = 900000;
    return AppServices(
      database: database,
      watchBudgetAlerts: true,
      reminders: reminders,
      shareIntake: PlatformShareIntake(),
      onBudgetAlert: (event) {
        _notifyBudgetAlert(event);
        // Lock-screen text is masked: no amounts or category names.
        reminders
            .showNow(
              id: alertId++,
              title: event.title,
              body: 'Open Expense Tracker to see which budget.',
            )
            .ignore();
      },
    );
  }

  final AppDatabaseV2 database;
  final AccountRepository accounts;
  final CategoryRepository categories;
  final FinancialTransactionRepository transactions;
  final MerchantTagRepository merchantsTags;
  final TemplateRepository templates;
  final BackupCodec backup;
  final FileGateway files;
  late final LedgerQueryService queries;
  late final QuickEntryService entries;
  late final BudgetRepository budgets;
  late final RecurringRepository recurring;
  late final CreditCardRepository cards;
  late final ImportRepository imports;
  final ImportPicker importPicker;
  final ShareIntake shareIntake;
  final ReminderScheduler reminders;
  late final SheetsSyncCoordinator sync;

  final void Function(BudgetAlertEvent event) _onBudgetAlert;
  StreamSubscription<void>? _budgetWatch;
  bool _checking = false;
  bool _recheck = false;
  bool _closed = false;

  /// Runs one budget-alert check (single flight: a change arriving
  /// during a check triggers one more check afterwards).
  Future<void> checkBudgetAlerts() async {
    if (_checking) {
      _recheck = true;
      return;
    }
    _checking = true;
    try {
      do {
        _recheck = false;
        if (_closed) {
          return;
        }
        final events = await budgets.checkAlerts();
        if (_closed) {
          return;
        }
        events.forEach(_onBudgetAlert);
      } while (_recheck);
    } catch (_) {
      // A failed check must never affect saving; the next change retries.
    } finally {
      _checking = false;
    }
  }

  bool _recurringRunning = false;

  /// Generates due recurring items, auto-posts where enabled, and
  /// reschedules OS reminders (recurring items, card bills and EMIs). Safe to call often (app start, resume,
  /// after editing a rule). Never throws.
  Future<RecurringRunResult?> runRecurring() async {
    if (_recurringRunning || _closed) {
      return null;
    }
    _recurringRunning = true;
    try {
      final result = await recurring.processDue();
      if (result.posted > 0) {
        unawaited(sync.requestSync());
      }
      await reminders.replaceScheduled([
        ...await recurring.reminders(),
        ...await cards.reminders(),
      ]);
      return result;
    } catch (_) {
      return null;
    } finally {
      _recurringRunning = false;
    }
  }

  Future<void> close() async {
    _closed = true;
    await _budgetWatch?.cancel();
    sync.dispose();
    await database.close();
  }
}

/// Makes [AppServices] available to every screen.
class AppScope extends InheritedWidget {
  const AppScope({super.key, required this.services, required super.child});

  final AppServices services;

  static AppServices of(BuildContext context) {
    final scope = context.getInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'No AppScope found in the widget tree.');
    return scope!.services;
  }

  @override
  bool updateShouldNotify(AppScope oldWidget) => services != oldWidget.services;
}
