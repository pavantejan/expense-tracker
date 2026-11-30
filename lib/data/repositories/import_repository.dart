// Import & Scan pipeline (Module 7, blueprint section 9).
//
// intake (copy into app-private staging) -> extraction (CSV / PDF text /
// OCR / shared text) -> classification -> totals into the statement
// summary, lines into candidates -> duplicate detection -> review ->
// confirmation (one atomic transaction per candidate) -> cleanup.
//
// Rules: nothing is ever posted without the user confirming it; every
// stage is a stored state, so an interrupted import resumes; re-running
// extraction never re-creates confirmed lines; originals stay in
// app-private storage and are deleted by retention; nothing is uploaded
// and no document content is logged.

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../core/domain/credit_card.dart';
import '../../core/domain/ledger/posting_rules.dart';
import '../../core/domain/money.dart';
import '../../core/import/csv_import.dart';
import '../../core/import/extraction.dart';
import '../../core/import/import_parsing.dart';
import '../../core/import/import_platform.dart';
import '../../core/import/text_extraction.dart';
import '../database/v2/app_database_v2.dart';
import 'financial_transaction_repository.dart';
import 'quick_entry_service.dart';

/// Default retention of originals when the user has not chosen (owner
/// decision: 30 days).
const int defaultRetentionDays = 30;

/// Candidates at or above this confidence (and complete, and not
/// flagged as duplicates) can be confirmed together.
const int confirmAllThreshold = 70;

/// Duplicate scores (blueprint section 9.5).
const int duplicateReference = 100;
const int duplicateStrong = 80;
const int duplicateWeak = 50;

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

class CandidateEdit {
  const CandidateEdit({
    this.occurredAt,
    this.amount,
    this.description,
    this.merchant,
    this.direction,
    this.entryKind,
    this.accountUuid,
    this.counterAccountUuid,
    this.categoryId,
  });

  final DateTime? occurredAt;
  final Money? amount;
  final String? description;
  final String? merchant;
  final String? direction;
  final String? entryKind;
  final String? accountUuid;
  final String? counterAccountUuid;
  final String? categoryId;
}

class DocumentView {
  const DocumentView({
    required this.document,
    required this.candidates,
    this.bankSummary,
    this.cardStatement,
    this.pendingCardTotals,
    this.importedBefore,
  });

  final ImportDocument document;
  final List<ExtractionCandidate> candidates;
  final BankStatementSummary? bankSummary;
  final CardStatement? cardStatement;
  final StatementSummaryData? pendingCardTotals;

  /// When the same file was imported in an earlier batch.
  final DateTime? importedBefore;
}

class BatchView {
  const BatchView({required this.batch, required this.documents});

  final ImportBatch batch;
  final List<DocumentView> documents;

  Iterable<ExtractionCandidate> get candidates =>
      documents.expand((d) => d.candidates);

  int get pendingCount => candidates.where((c) => c.state == 'pending').length;
}

class ConfirmAllResult {
  const ConfirmAllResult(this.confirmed, this.failed);

  final int confirmed;
  final int failed;
}

/// Lowest confidence of the key fields of a candidate (0-100).
int candidateConfidence(ExtractionCandidate c) {
  final meta = decodeFieldMeta(c.fieldMeta);
  var lowest = 100;
  for (final field in keyFields) {
    final value = meta[field]?.confidence ?? 0;
    if (value < lowest) {
      lowest = value;
    }
  }
  return lowest;
}

/// Why a candidate cannot be confirmed yet, or null when it can.
String? candidateProblem(ExtractionCandidate c, {DateTime? now}) {
  if (c.amountMinorUnits == null) {
    return 'Add the amount.';
  }
  if (c.occurredAt == null) {
    return 'Add the date.';
  }
  if (now != null && _day(c.occurredAt!).isAfter(_day(now))) {
    return 'The date is in the future.';
  }
  if (c.accountId == null) {
    return 'Choose the account.';
  }
  if (c.entryKind == 'transfer') {
    if (c.counterAccountId == null) {
      return 'Choose the other account.';
    }
    if (c.counterAccountId == c.accountId) {
      return 'Choose two different accounts.';
    }
  } else if (c.categoryId == null) {
    return 'Choose a category.';
  }
  return null;
}

String _summaryJson(StatementSummaryData s) => jsonEncode({
  'issuer': s.issuer,
  'lastFour': s.lastFour,
  'periodStart': s.periodStart?.toIso8601String(),
  'periodEnd': s.periodEnd?.toIso8601String(),
  'statementDate': s.statementDate?.toIso8601String(),
  'dueDate': s.dueDate?.toIso8601String(),
  'totalDue': s.totalDue,
  'minimumDue': s.minimumDue,
  'creditLimit': s.creditLimit,
  'availableLimit': s.availableLimit,
  'previousBalance': s.previousBalance,
  'payments': s.payments,
  'purchases': s.purchases,
  'fees': s.fees,
  'taxes': s.taxes,
});

StatementSummaryData? _summaryFromJson(String? json) {
  if (json == null) {
    return null;
  }
  final Map<String, Object?> m;
  try {
    m = jsonDecode(json) as Map<String, Object?>;
  } catch (_) {
    return null;
  }
  DateTime? d(String key) =>
      m[key] == null ? null : DateTime.tryParse('${m[key]}');
  int? i(String key) => (m[key] as num?)?.toInt();
  return StatementSummaryData()
    ..issuer = m['issuer'] as String?
    ..lastFour = m['lastFour'] as String?
    ..periodStart = d('periodStart')
    ..periodEnd = d('periodEnd')
    ..statementDate = d('statementDate')
    ..dueDate = d('dueDate')
    ..totalDue = i('totalDue')
    ..minimumDue = i('minimumDue')
    ..creditLimit = i('creditLimit')
    ..availableLimit = i('availableLimit')
    ..previousBalance = i('previousBalance')
    ..payments = i('payments')
    ..purchases = i('purchases')
    ..fees = i('fees')
    ..taxes = i('taxes');
}

final RegExp _cardPaymentWords = RegExp(
  r'payment|thank you|autopay|neft|imps|upi',
  caseSensitive: false,
);

class ImportRepository {
  ImportRepository(
    this._database,
    this._transactions,
    this._entries,
    this._storage,
    this._reader, {
    DateTime Function()? clock,
    String Function()? uuidGenerator,
  }) : _clock = clock ?? DateTime.now,
       _newUuid = uuidGenerator ?? (() => const Uuid().v4());

  final AppDatabaseV2 _database;
  final FinancialTransactionRepository _transactions;
  final QuickEntryService _entries;
  final ImportStorage _storage;
  final DocumentReader _reader;
  final DateTime Function() _clock;
  final String Function() _newUuid;

  static Never _fail(String message) =>
      throw PostingValidationException(message);

  Stream<T> watch<T>(Future<T> Function() load) async* {
    yield await load();
    await for (final _ in _database.tableUpdates(
      TableUpdateQuery.onAllTables([
        _database.importBatches,
        _database.importDocuments,
        _database.extractionCandidates,
        _database.bankStatementSummaries,
        _database.cardStatements,
        _database.financialTransactions,
      ]),
    )) {
      yield await load();
    }
  }

  // ---------------------------------------------------------------
  // Retention setting.
  // ---------------------------------------------------------------

  /// Days originals are kept; 0 means until the import is deleted.
  Future<int> retentionDays() async {
    final row = await _database.select(_database.appSettings).getSingleOrNull();
    return row?.documentRetentionDays ?? defaultRetentionDays;
  }

  /// Changes retention and re-dates the expiry of kept originals.
  Future<void> setRetentionDays(int days) async {
    if (days < 0 || days > 3650) {
      _fail('Choose 0 to 3650 days.');
    }
    await _database.transaction(() async {
      await _database
          .update(_database.appSettings)
          .write(AppSettingsCompanion(documentRetentionDays: Value(days)));
      final docs = await (_database.select(
        _database.importDocuments,
      )..where((t) => t.storedPath.isNotNull())).get();
      for (final doc in docs) {
        await (_database.update(
          _database.importDocuments,
        )..where((t) => t.id.equals(doc.id))).write(
          ImportDocumentsCompanion(
            retentionExpiresAt: Value(
              days == 0 ? null : doc.createdAt.add(Duration(days: days)),
            ),
          ),
        );
      }
    });
  }

  // ---------------------------------------------------------------
  // Intake.
  // ---------------------------------------------------------------

  /// Copies [files] and [texts] into app-private staging and records a
  /// batch. Temporary source copies are deleted. Returns the batch uuid.
  Future<String> createBatch({
    required String sourceKind,
    List<IncomingFile> files = const [],
    List<String> texts = const [],
  }) async {
    if (files.isEmpty && texts.every((t) => t.trim().isEmpty)) {
      _fail('Nothing to import.');
    }
    final now = _clock();
    final days = await retentionDays();
    final batchUuid = _newUuid();
    final root = await _storage.root();
    final dir = Directory('${root.path}/$batchUuid');
    await dir.create(recursive: true);
    final docs = <ImportDocumentsCompanion>[];
    try {
      for (final file in files) {
        final source = File(file.path);
        final bytes = await source.readAsBytes();
        final format = formatForFile(file.name, file.mimeType);
        final docUuid = _newUuid();
        final ext = switch (format) {
          'pdf' => 'pdf',
          'csv' => 'csv',
          'text' => 'txt',
          _ => 'img',
        };
        final stored = File('${dir.path}/$docUuid.$ext');
        await stored.writeAsBytes(bytes, flush: true);
        if (file.deleteSource && await source.exists()) {
          await source.delete();
        }
        docs.add(
          ImportDocumentsCompanion.insert(
            uuid: docUuid,
            batchId: batchUuid,
            format: format == 'other' ? 'image' : format,
            originalFileName: Value(file.name),
            storedPath: Value(stored.path),
            mimeType: Value(file.mimeType),
            contentHash: sha256.convert(bytes).toString(),
            retentionExpiresAt: Value(
              days == 0 ? null : now.add(Duration(days: days)),
            ),
            createdAt: now,
          ),
        );
      }
      for (final text in texts.where((t) => t.trim().isNotEmpty)) {
        final docUuid = _newUuid();
        final stored = File('${dir.path}/$docUuid.txt');
        final bytes = utf8.encode(text);
        await stored.writeAsBytes(bytes, flush: true);
        docs.add(
          ImportDocumentsCompanion.insert(
            uuid: docUuid,
            batchId: batchUuid,
            format: 'text',
            originalFileName: const Value('Shared text'),
            storedPath: Value(stored.path),
            mimeType: const Value('text/plain'),
            contentHash: sha256.convert(bytes).toString(),
            retentionExpiresAt: Value(
              days == 0 ? null : now.add(Duration(days: days)),
            ),
            createdAt: now,
          ),
        );
      }
      await _database.transaction(() async {
        await _database
            .into(_database.importBatches)
            .insert(
              ImportBatchesCompanion.insert(
                uuid: batchUuid,
                sourceKind: sourceKind,
                fileCount: Value(docs.length),
                createdAt: now,
                updatedAt: now,
              ),
            );
        for (final doc in docs) {
          await _database.into(_database.importDocuments).insert(doc);
        }
      });
    } catch (_) {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
      rethrow;
    }
    return batchUuid;
  }

  // ---------------------------------------------------------------
  // Extraction.
  // ---------------------------------------------------------------

  /// Extracts every document still waiting (pending, failed, or needing
  /// a password when [passwords] has one). Per-document failures never
  /// fail the batch. Safe to run again.
  Future<void> processBatch(
    String batchUuid, {
    Map<String, String> passwords = const {},
  }) async {
    final docs = await (_database.select(
      _database.importDocuments,
    )..where((t) => t.batchId.equals(batchUuid))).get();
    for (final doc in docs) {
      final waiting =
          doc.state == 'pending' ||
          doc.state == 'failed' ||
          (doc.state == 'needs_password' && passwords.containsKey(doc.uuid));
      if (waiting) {
        await processDocument(doc.uuid, password: passwords[doc.uuid]);
      }
    }
    await _refreshBatch(batchUuid);
  }

  Future<ImportDocument> _requireDocument(String uuid) async {
    final row = await (_database.select(
      _database.importDocuments,
    )..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
    if (row == null) {
      _fail('Unknown document.');
    }
    return row;
  }

  Future<void> _setDocumentState(
    ImportDocument doc,
    String state, {
    String? reason,
    bool? passwordProtected,
  }) async {
    await (_database.update(
      _database.importDocuments,
    )..where((t) => t.id.equals(doc.id))).write(
      ImportDocumentsCompanion(
        state: Value(state),
        failureReason: Value(reason),
        passwordProtected: passwordProtected == null
            ? const Value.absent()
            : Value(passwordProtected),
      ),
    );
  }

  Future<String> _readText(File file) async {
    final bytes = await file.readAsBytes();
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return latin1.decode(bytes);
    }
  }

  /// The first rows of a CSV document, for choosing columns.
  Future<List<List<String>>> csvPreview(String documentUuid) async {
    final doc = await _requireDocument(documentUuid);
    final path = doc.storedPath;
    if (doc.format != 'csv' || path == null || !await File(path).exists()) {
      return const [];
    }
    return parseCsv(await _readText(File(path))).take(15).toList();
  }

  /// Extracts one document. [password] is used for this call only and
  /// never stored. [csvMapping] confirms or corrects CSV columns.
  /// [forcedKind] overrides classification.
  Future<void> processDocument(
    String documentUuid, {
    String? password,
    CsvMapping? csvMapping,
    String? forcedKind,
  }) async {
    final doc = await _requireDocument(documentUuid);
    final path = doc.storedPath;
    if (path == null || !await File(path).exists()) {
      await _setDocumentState(
        doc,
        'failed',
        reason: 'The original file is no longer kept.',
      );
      return;
    }
    ExtractionResult result;
    CsvMapping? usedMapping;
    int? pageCount;
    try {
      switch (doc.format) {
        case 'csv':
          final rows = parseCsv(await _readText(File(path)));
          usedMapping =
              csvMapping ??
              CsvMapping.fromJson(doc.csvMapping) ??
              detectCsvMapping(rows);
          if (usedMapping == null || !usedMapping.isUsable) {
            await _setDocumentState(
              doc,
              'needs_mapping',
              reason: 'Choose which columns hold the date and amount.',
            );
            return;
          }
          final csv = applyCsvMapping(rows, usedMapping);
          final kind =
              forcedKind ??
              (doc.documentKind == 'other'
                  ? 'bank_statement'
                  : doc.documentKind);
          result = ExtractionResult(
            documentKind: kind,
            confidence: 80,
            lines: csv.lines,
            summary: csv.summary,
          );
        case 'pdf':
          final text = await _reader.readPdf(path, password: password);
          pageCount = text.pages.length;
          result = extractFromText(text.text, forcedKind: forcedKind);
        case 'image':
          final text = await _reader.readImage(path);
          pageCount = 1;
          result = extractFromText(text.text, forcedKind: forcedKind);
        default:
          result = extractFromText(
            await _readText(File(path)),
            forcedKind: forcedKind,
          );
      }
    } on PdfPasswordRequiredException catch (e) {
      await _setDocumentState(
        doc,
        'needs_password',
        reason: e.wrongPassword
            ? 'The password is not correct.'
            : 'This PDF is protected. Enter its password.',
        passwordProtected: true,
      );
      return;
    } on DocumentReadException catch (e) {
      await _setDocumentState(doc, 'failed', reason: e.message);
      return;
    } catch (_) {
      await _setDocumentState(
        doc,
        'failed',
        reason: 'This file could not be read.',
      );
      return;
    }
    await _storeExtraction(
      doc,
      result,
      csvMapping: usedMapping,
      pageCount: pageCount,
      passwordProtected: password != null,
    );
  }

  Future<String?> _defaultAccount() async {
    final settings = await _database
        .select(_database.appSettings)
        .getSingleOrNull();
    final preferred =
        settings?.defaultAccountId ??
        (await _entries.defaultsFor(EntryKind.expense)).accountUuid;
    if (preferred != null) {
      final account = await (_database.select(
        _database.accounts,
      )..where((t) => t.uuid.equals(preferred))).getSingleOrNull();
      if (account != null && !account.isArchived) {
        return preferred;
      }
    }
    final first =
        await (_database.select(_database.accounts)
              ..where(
                (t) =>
                    t.isArchived.equals(false) &
                    t.kind.equals('credit_card_liability').not(),
              )
              ..orderBy([(t) => OrderingTerm(expression: t.displayOrder)])
              ..limit(1))
            .getSingleOrNull();
    return first?.uuid;
  }

  Future<String?> _categoryFor(String? merchantOrDescription) async {
    if (merchantOrDescription == null) {
      return null;
    }
    return _entries.suggestCategoryForMerchant(merchantOrDescription);
  }

  Future<void> _storeExtraction(
    ImportDocument doc,
    ExtractionResult result, {
    CsvMapping? csvMapping,
    int? pageCount,
    required bool passwordProtected,
  }) async {
    final summary = result.summary;
    await _database.transaction(() async {
      // Auto-link a card statement to the card with the same last 4.
      var creditCardId = doc.creditCardId;
      var accountId = doc.accountId;
      if (result.documentKind == 'card_statement' &&
          creditCardId == null &&
          accountId == null &&
          summary?.lastFour != null) {
        final cards = await (_database.select(
          _database.creditCards,
        )..where((t) => t.lastFourDigits.equals(summary!.lastFour!))).get();
        if (cards.length == 1) {
          creditCardId = cards.single.uuid;
        }
      }
      if (result.documentKind != 'card_statement') {
        creditCardId = null;
      }
      await (_database.update(
        _database.importDocuments,
      )..where((t) => t.id.equals(doc.id))).write(
        ImportDocumentsCompanion(
          documentKind: Value(result.documentKind),
          classificationConfidence: Value(result.confidence),
          issuer: Value(result.issuer),
          statementPeriodStart: Value(summary?.periodStart),
          statementPeriodEnd: Value(summary?.periodEnd),
          pageCount: Value(pageCount),
          csvMapping: Value(csvMapping?.toJson() ?? doc.csvMapping),
          state: const Value('extracted'),
          failureReason: const Value(null),
          passwordProtected: Value(doc.passwordProtected || passwordProtected),
          creditCardId: Value(creditCardId),
          accountId: Value(accountId),
          pendingCardTotals: Value(
            result.documentKind == 'card_statement' &&
                    summary != null &&
                    !summary.isEmpty
                ? _summaryJson(summary)
                : null,
          ),
        ),
      );

      // Re-extraction: replace unconfirmed lines; confirmed (and undone)
      // lines are kept and never re-created.
      final existing = await (_database.select(
        _database.extractionCandidates,
      )..where((t) => t.documentId.equals(doc.uuid))).get();
      final kept = {
        for (final c in existing)
          if (c.state == 'confirmed' || c.state == 'undone') c.lineIndex,
      };
      await (_database.delete(_database.extractionCandidates)..where(
            (t) =>
                t.documentId.equals(doc.uuid) &
                t.state.isNotIn(const ['confirmed', 'undone']),
          ))
          .go();

      String? cardAccount;
      if (creditCardId != null) {
        cardAccount = (await (_database.select(
          _database.creditCards,
        )..where((t) => t.uuid.equals(creditCardId!))).getSingle()).accountId;
      }
      final lineAccount =
          accountId ??
          cardAccount ??
          (result.documentKind == 'card_statement'
              ? null
              : await _defaultAccount());
      for (var i = 0; i < result.lines.length; i++) {
        if (kept.contains(i)) {
          continue;
        }
        final line = result.lines[i];
        final isCard = result.documentKind == 'card_statement';
        final credit = line.direction == 'credit';
        final kind = !credit
            ? 'expense'
            : isCard && _cardPaymentWords.hasMatch(line.description ?? '')
            ? 'transfer'
            : 'income';
        final category = kind == 'transfer'
            ? null
            : await _categoryFor(line.merchant ?? line.description) ?? 'other';
        final meta = Map<String, FieldMeta>.from(line.meta);
        await _database
            .into(_database.extractionCandidates)
            .insert(
              ExtractionCandidatesCompanion.insert(
                uuid: _newUuid(),
                documentId: doc.uuid,
                lineIndex: i,
                occurredAt: Value(line.date),
                description: Value(line.description),
                merchant: Value(line.merchant),
                amountMinorUnits: Value(line.amountMinorUnits),
                direction: Value(line.direction),
                rawAmountText: Value(line.rawAmount),
                reference: Value(line.reference),
                channel: Value(line.channel),
                runningBalanceMinorUnits: Value(line.balanceMinorUnits),
                fieldMeta: Value(encodeFieldMeta(meta)),
                entryKind: Value(kind),
                accountId: Value(lineAccount),
                categoryId: Value(category),
              ),
            );
      }

      // Bank totals go to their summary row (never to candidates).
      final bankSummary = await _bankSummaryFor(doc.uuid);
      if (result.documentKind == 'bank_statement' &&
          summary != null &&
          !summary.isEmpty) {
        final companion = BankStatementSummariesCompanion(
          accountId: Value(accountId),
          issuer: Value(summary.issuer ?? result.issuer),
          maskedAccountIdentity: Value(summary.lastFour),
          periodStart: Value(summary.periodStart),
          periodEnd: Value(summary.periodEnd),
          openingBalanceMinorUnits: Value(summary.openingBalance),
          closingBalanceMinorUnits: Value(summary.closingBalance),
          totalDebitsMinorUnits: Value(summary.totalDebits),
          totalCreditsMinorUnits: Value(summary.totalCredits),
          lineCount: Value(result.lines.length),
        );
        if (bankSummary == null) {
          await _database
              .into(_database.bankStatementSummaries)
              .insert(
                companion.copyWith(
                  uuid: Value(_newUuid()),
                  importDocumentId: Value(doc.uuid),
                ),
              );
        } else {
          await (_database.update(
            _database.bankStatementSummaries,
          )..where((t) => t.id.equals(bankSummary.id))).write(companion);
        }
      } else if (bankSummary != null) {
        await (_database.delete(
          _database.bankStatementSummaries,
        )..where((t) => t.id.equals(bankSummary.id))).go();
      }
      if (creditCardId != null) {
        await _linkCardStatement(doc.uuid, creditCardId);
      }
    });
    await detectDuplicates(doc.uuid);
    await _reconcileBank(doc.uuid);
  }

  Future<BankStatementSummary?> _bankSummaryFor(String documentUuid) {
    return (_database.select(
      _database.bankStatementSummaries,
    )..where((t) => t.importDocumentId.equals(documentUuid))).getSingleOrNull();
  }

  Future<CardStatement?> _cardStatementFor(String documentUuid) {
    return (_database.select(
      _database.cardStatements,
    )..where((t) => t.importDocumentId.equals(documentUuid))).getSingleOrNull();
  }

  /// Moves extracted card totals into a `card_statements` row for
  /// [creditCardUuid] (creating it, re-pointing it, or merging into an
  /// unreconciled manual statement for the same period).
  Future<void> _linkCardStatement(
    String documentUuid,
    String creditCardUuid,
  ) async {
    final doc = await _requireDocument(documentUuid);
    final existing = await _cardStatementFor(documentUuid);
    if (existing != null) {
      if (existing.creditCardId != creditCardUuid) {
        if (existing.reconciliationStatus == 'reconciled') {
          _fail(
            'This statement is reconciled and cannot move to another card.',
          );
        }
        await (_database.update(
          _database.cardStatements,
        )..where((t) => t.id.equals(existing.id))).write(
          CardStatementsCompanion(creditCardId: Value(creditCardUuid)),
        );
      }
      return;
    }
    final totals = _summaryFromJson(doc.pendingCardTotals);
    if (totals == null || totals.totalDue == null) {
      return;
    }
    final card = (await (_database.select(
      _database.creditCards,
    )..where((t) => t.uuid.equals(creditCardUuid))).getSingle());
    final lineDates =
        (await (_database.select(
              _database.extractionCandidates,
            )..where((t) => t.documentId.equals(documentUuid))).get())
            .map((c) => c.occurredAt)
            .whereType<DateTime>()
            .toList()
          ..sort();
    final periodEnd = _day(
      totals.periodEnd ??
          totals.statementDate ??
          (lineDates.isEmpty ? _clock() : lineDates.last),
    );
    final periodStart = _day(
      totals.periodStart ?? cycleStartFor(periodEnd, card.billingDayOfMonth),
    );
    final statementDate = _day(totals.statementDate ?? periodEnd);
    final dueDate = _day(
      totals.dueDate ??
          dueDateForClosing(
            periodEnd,
            card.billingDayOfMonth,
            card.dueDayOfMonth,
          ),
    );
    final total = totals.totalDue!;
    final minimum = (totals.minimumDue ?? 0).clamp(0, total);
    final now = _clock();
    final companion = CardStatementsCompanion(
      creditCardId: Value(creditCardUuid),
      importDocumentId: Value(documentUuid),
      issuer: Value(totals.issuer ?? card.issuer),
      maskedCardIdentity: Value(totals.lastFour ?? card.lastFourDigits),
      periodStart: Value(
        periodStart.isAfter(periodEnd) ? periodEnd : periodStart,
      ),
      periodEnd: Value(periodEnd),
      statementDate: Value(statementDate),
      dueDate: Value(dueDate.isBefore(periodEnd) ? periodEnd : dueDate),
      totalDueMinorUnits: Value(total),
      minimumDueMinorUnits: Value(minimum),
      creditLimitMinorUnits: Value(
        totals.creditLimit ?? card.creditLimitMinorUnits,
      ),
      availableLimitMinorUnits: Value(totals.availableLimit),
      previousBalanceMinorUnits: Value(totals.previousBalance),
      closingBalanceMinorUnits: Value(total),
      paymentsMinorUnits: Value(totals.payments),
      purchasesMinorUnits: Value(totals.purchases),
      feesMinorUnits: Value(totals.fees),
      taxesMinorUnits: Value(totals.taxes),
      source: const Value('import'),
      updatedAt: Value(now),
    );
    final samePeriod =
        await (_database.select(_database.cardStatements)..where(
              (t) =>
                  t.creditCardId.equals(creditCardUuid) &
                  t.periodEnd.equals(periodEnd),
            ))
            .getSingleOrNull();
    if (samePeriod != null) {
      if (samePeriod.reconciliationStatus == 'reconciled' ||
          samePeriod.importDocumentId != null) {
        // Keep the existing statement; the import's totals stay visible
        // in review only.
        return;
      }
      await (_database.update(
        _database.cardStatements,
      )..where((t) => t.id.equals(samePeriod.id))).write(companion);
    } else {
      await _database
          .into(_database.cardStatements)
          .insert(
            companion.copyWith(uuid: Value(_newUuid()), createdAt: Value(now)),
          );
    }
    await (_database.update(_database.importDocuments)
          ..where((t) => t.uuid.equals(documentUuid)))
        .write(const ImportDocumentsCompanion(pendingCardTotals: Value(null)));
  }

  /// Links a document to a bank account or a card (never both) and sets
  /// its kind; the statement summary and pending lines follow in the
  /// same database transaction.
  Future<void> classifyDocument(
    String documentUuid, {
    required String kind,
    String? accountUuid,
    String? creditCardUuid,
  }) async {
    const kinds = {'receipt', 'bank_statement', 'card_statement', 'other'};
    if (!kinds.contains(kind)) {
      _fail('Unknown document type.');
    }
    if (accountUuid != null && creditCardUuid != null) {
      _fail('A document belongs to an account or a card, not both.');
    }
    if (kind == 'card_statement' && accountUuid != null) {
      _fail('A card statement belongs to a card.');
    }
    if (kind != 'card_statement' && creditCardUuid != null) {
      _fail('Only a card statement can belong to a card.');
    }
    await _database.transaction(() async {
      final doc = await _requireDocument(documentUuid);
      final linked = await _cardStatementFor(documentUuid);
      if (linked != null &&
          (kind != 'card_statement' || linked.creditCardId != creditCardUuid)) {
        if (linked.reconciliationStatus == 'reconciled') {
          _fail('This statement is reconciled and cannot be moved.');
        }
        if (kind != 'card_statement' || creditCardUuid == null) {
          // Totals go back to the document until a card is chosen.
          await (_database.update(
            _database.importDocuments,
          )..where((t) => t.id.equals(doc.id))).write(
            ImportDocumentsCompanion(
              pendingCardTotals: Value(
                kind == 'card_statement' ? _statementJson(linked) : null,
              ),
            ),
          );
          await (_database.delete(
            _database.cardStatements,
          )..where((t) => t.id.equals(linked.id))).go();
        }
      }
      await (_database.update(
        _database.importDocuments,
      )..where((t) => t.id.equals(doc.id))).write(
        ImportDocumentsCompanion(
          documentKind: Value(kind),
          accountId: Value(accountUuid),
          creditCardId: Value(creditCardUuid),
          classificationConfidence: const Value(100),
        ),
      );
      String? lineAccount = accountUuid;
      if (creditCardUuid != null) {
        final card = await (_database.select(
          _database.creditCards,
        )..where((t) => t.uuid.equals(creditCardUuid))).getSingleOrNull();
        if (card == null) {
          _fail('Unknown card.');
        }
        lineAccount = card.accountId;
        await _linkCardStatement(documentUuid, creditCardUuid);
      }
      if (lineAccount != null) {
        await (_database.update(_database.extractionCandidates)..where(
              (t) =>
                  t.documentId.equals(documentUuid) & t.state.equals('pending'),
            ))
            .write(
              ExtractionCandidatesCompanion(accountId: Value(lineAccount)),
            );
      }
      final bank = await _bankSummaryFor(documentUuid);
      if (bank != null) {
        await (_database.update(
          _database.bankStatementSummaries,
        )..where((t) => t.id.equals(bank.id))).write(
          BankStatementSummariesCompanion(
            accountId: Value(kind == 'bank_statement' ? accountUuid : null),
          ),
        );
      }
    });
    await detectDuplicates(documentUuid);
    await _reconcileBank(documentUuid);
  }

  String _statementJson(CardStatement s) => _summaryJson(
    StatementSummaryData()
      ..issuer = s.issuer
      ..lastFour = s.maskedCardIdentity
      ..periodStart = s.periodStart
      ..periodEnd = s.periodEnd
      ..statementDate = s.statementDate
      ..dueDate = s.dueDate
      ..totalDue = s.totalDueMinorUnits
      ..minimumDue = s.minimumDueMinorUnits
      ..creditLimit = s.creditLimitMinorUnits
      ..availableLimit = s.availableLimitMinorUnits
      ..previousBalance = s.previousBalanceMinorUnits
      ..payments = s.paymentsMinorUnits
      ..purchases = s.purchasesMinorUnits
      ..fees = s.feesMinorUnits
      ..taxes = s.taxesMinorUnits,
  );

  // ---------------------------------------------------------------
  // Duplicates (blueprint section 9.5).
  // ---------------------------------------------------------------

  Future<String?> _accountOf(FinancialTransaction tx, String? hint) async {
    final postings = await _transactions.getPostingsForTransaction(tx.uuid);
    String? first;
    for (final p in postings) {
      final ledger = await (_database.select(
        _database.ledgerAccounts,
      )..where((t) => t.ledgerAccountId.equals(p.ledgerAccountId))).getSingle();
      final account = ledger.userAccountId;
      if (account == null) {
        continue;
      }
      if (account == hint) {
        return account;
      }
      first ??= account;
    }
    return first;
  }

  /// Flags pending candidates of a document that match existing
  /// transactions. Deterministic: re-running gives the same flags.
  Future<void> detectDuplicates(String documentUuid) async {
    final candidates =
        await (_database.select(_database.extractionCandidates)..where(
              (t) =>
                  t.documentId.equals(documentUuid) & t.state.equals('pending'),
            ))
            .get();
    for (final c in candidates) {
      final match = await _bestMatch(c);
      await (_database.update(
        _database.extractionCandidates,
      )..where((t) => t.id.equals(c.id))).write(
        ExtractionCandidatesCompanion(
          matchedTransactionId: Value(match?.tx.uuid),
          duplicateScore: Value(match?.score),
          duplicateReason: Value(match?.reason),
        ),
      );
    }
  }

  Future<({FinancialTransaction tx, int score, String reason})?> _bestMatch(
    ExtractionCandidate c,
  ) async {
    final amount = c.amountMinorUnits;
    final date = c.occurredAt;
    if (amount == null) {
      return null;
    }
    final query = _database.select(_database.financialTransactions)
      ..where(
        (t) =>
            t.status.equals('active') &
            t.amountMinorUnits.equals(amount) &
            t.kind.isIn(const [
              'expense',
              'income',
              'transfer',
              'card_payment',
              'refund',
            ]),
      )
      ..orderBy([(t) => OrderingTerm(expression: t.id)]);
    final reference = c.reference;
    ({FinancialTransaction tx, int score, String reason})? best;
    for (final tx in await query.get()) {
      // A transaction already linked to another candidate of this same
      // line is the line itself, not a duplicate.
      if (tx.uuid == c.confirmedTransactionId) {
        continue;
      }
      if (reference != null &&
          reference.length >= 6 &&
          (tx.notes ?? '').contains(reference)) {
        return (tx: tx, score: duplicateReference, reason: 'Same reference');
      }
      if (date == null) {
        continue;
      }
      final days = _day(tx.occurredAt).difference(_day(date)).inDays.abs();
      if (days > 1) {
        continue;
      }
      final account = await _accountOf(tx, c.accountId);
      final sameAccount = c.accountId != null && account == c.accountId;
      final similar =
          descriptionSimilarity(c.description ?? c.merchant, tx.description) >=
          0.34;
      if (sameAccount && similar) {
        if (best == null || best.score < duplicateStrong) {
          best = (
            tx: tx,
            score: duplicateStrong,
            reason: 'Same account, amount and date, similar description',
          );
        }
      } else {
        best ??= (tx: tx, score: duplicateWeak, reason: 'Same amount and date');
      }
    }
    return best;
  }

  // ---------------------------------------------------------------
  // Review.
  // ---------------------------------------------------------------

  Future<ExtractionCandidate> _requireCandidate(String uuid) async {
    final row = await (_database.select(
      _database.extractionCandidates,
    )..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
    if (row == null) {
      _fail('Unknown line.');
    }
    return row;
  }

  /// Applies corrections; changed key fields are marked `corrected`.
  Future<ExtractionCandidate> updateCandidate(
    String uuid,
    CandidateEdit edit,
  ) async {
    final c = await _requireCandidate(uuid);
    if (c.state != 'pending') {
      _fail('Only lines waiting for review can be changed.');
    }
    final amount = edit.amount;
    if (amount != null &&
        (!amount.isPositive || amount.currencyCode != 'INR')) {
      _fail('The amount must be greater than zero.');
    }
    if (edit.entryKind != null &&
        !const {'expense', 'income', 'transfer'}.contains(edit.entryKind)) {
      _fail('Unknown type.');
    }
    if (edit.direction != null &&
        !const {'debit', 'credit'}.contains(edit.direction)) {
      _fail('Unknown direction.');
    }
    final meta = decodeFieldMeta(c.fieldMeta);
    void corrected(String field, bool changed) {
      if (changed) {
        meta[field] = const FieldMeta(100, 'corrected');
      }
    }

    String? clean(String? s) {
      final t = s?.trim();
      return t == null || t.isEmpty ? null : sanitizeImportedText(t);
    }

    final description = edit.description == null
        ? c.description
        : clean(edit.description);
    final merchant = edit.merchant == null ? c.merchant : clean(edit.merchant);
    corrected(
      'date',
      edit.occurredAt != null &&
          (c.occurredAt == null ||
              _day(edit.occurredAt!) != _day(c.occurredAt!)),
    );
    corrected(
      'amount',
      amount != null && amount.amountMinorUnits != c.amountMinorUnits,
    );
    corrected(
      'description',
      edit.description != null && description != c.description,
    );
    corrected(
      'direction',
      edit.direction != null && edit.direction != c.direction,
    );
    await (_database.update(
      _database.extractionCandidates,
    )..where((t) => t.id.equals(c.id))).write(
      ExtractionCandidatesCompanion(
        occurredAt: edit.occurredAt == null
            ? const Value.absent()
            : Value(_day(edit.occurredAt!)),
        amountMinorUnits: amount == null
            ? const Value.absent()
            : Value(amount.amountMinorUnits),
        description: Value(description),
        merchant: Value(merchant),
        direction: edit.direction == null
            ? const Value.absent()
            : Value(edit.direction!),
        entryKind: edit.entryKind == null
            ? const Value.absent()
            : Value(edit.entryKind!),
        accountId: edit.accountUuid == null
            ? const Value.absent()
            : Value(edit.accountUuid),
        counterAccountId: edit.counterAccountUuid == null
            ? const Value.absent()
            : Value(edit.counterAccountUuid),
        categoryId: edit.categoryId == null
            ? const Value.absent()
            : Value(edit.categoryId),
        fieldMeta: Value(encodeFieldMeta(meta)),
      ),
    );
    final updated = await _requireCandidate(uuid);
    final match = await _bestMatch(updated);
    await (_database.update(
      _database.extractionCandidates,
    )..where((t) => t.id.equals(c.id))).write(
      ExtractionCandidatesCompanion(
        matchedTransactionId: Value(match?.tx.uuid),
        duplicateScore: Value(match?.score),
        duplicateReason: Value(match?.reason),
      ),
    );
    return _requireCandidate(uuid);
  }

  String _channelFor(ExtractionCandidate c, Account account) {
    final channel = c.channel;
    if (channel != null && paymentChannels.contains(channel)) {
      return channel;
    }
    return switch (account.kind) {
      'credit_card_liability' => 'Card',
      'cash' => 'Cash',
      'wallet' => 'UPI',
      _ => 'Bank Transfer',
    };
  }

  /// Confirms one line: creates its transaction (`source = import`) and
  /// the unique candidate link in one database transaction.
  Future<FinancialTransaction> confirmCandidate(String uuid) async {
    final tx = await _database.transaction(() async {
      final c = await _requireCandidate(uuid);
      if (c.state != 'pending') {
        _fail('This line was already handled.');
      }
      final now = _clock();
      final problem = candidateProblem(c, now: now);
      if (problem != null) {
        _fail(problem);
      }
      final account = await (_database.select(
        _database.accounts,
      )..where((t) => t.uuid.equals(c.accountId!))).getSingle();
      final date = c.occurredAt!;
      final occurredAt = _day(date) == _day(now)
          ? now
          : DateTime(date.year, date.month, date.day, 12);
      final credit = c.direction == 'credit';
      final kind = EntryKind.values.byName(c.entryKind);
      final reference = c.reference;
      final created = await _entries.create(
        EntryDraft(
          kind: kind,
          amount: Money(c.amountMinorUnits!, 'INR'),
          occurredAt: occurredAt,
          paymentChannel: _channelFor(c, account),
          accountUuid: kind == EntryKind.transfer ? null : c.accountId,
          fromAccountUuid: kind == EntryKind.transfer
              ? (credit ? c.counterAccountId : c.accountId)
              : null,
          toAccountUuid: kind == EntryKind.transfer
              ? (credit ? c.accountId : c.counterAccountId)
              : null,
          categoryId: kind == EntryKind.transfer ? null : c.categoryId,
          description: c.description ?? c.merchant,
          notes: reference == null ? null : 'Ref: $reference',
          merchantName: kind == EntryKind.transfer ? null : c.merchant,
          source: 'import',
        ),
      );
      await (_database.update(
        _database.extractionCandidates,
      )..where((t) => t.id.equals(c.id))).write(
        ExtractionCandidatesCompanion(
          state: const Value('confirmed'),
          confirmedTransactionId: Value(created.uuid),
          reviewedAt: Value(now),
        ),
      );
      return created;
    });
    final doc = await _requireDocument(
      (await _requireCandidate(uuid)).documentId,
    );
    await _reconcileBank(doc.uuid);
    await _refreshBatch(doc.batchId);
    return tx;
  }

  /// Candidates that "Confirm all" would confirm.
  bool isReady(ExtractionCandidate c, {DateTime? now}) =>
      c.state == 'pending' &&
      candidateProblem(c, now: now ?? _clock()) == null &&
      (c.duplicateScore ?? 0) < duplicateWeak &&
      candidateConfidence(c) >= confirmAllThreshold;

  /// Confirms every ready line of a batch; others stay for review.
  Future<ConfirmAllResult> confirmReady(String batchUuid) async {
    final view = await batchView(batchUuid);
    var confirmed = 0;
    var failed = 0;
    for (final c in view.candidates.where((c) => isReady(c)).toList()) {
      try {
        await confirmCandidate(c.uuid);
        confirmed++;
      } on PostingValidationException {
        failed++;
      }
    }
    return ConfirmAllResult(confirmed, failed);
  }

  Future<void> _setCandidateState(String uuid, String state) async {
    final c = await _requireCandidate(uuid);
    if (c.state == 'confirmed' || c.state == 'undone') {
      _fail('This line was already imported.');
    }
    await (_database.update(
      _database.extractionCandidates,
    )..where((t) => t.id.equals(c.id))).write(
      ExtractionCandidatesCompanion(
        state: Value(state),
        reviewedAt: Value(state == 'pending' ? null : _clock()),
      ),
    );
    final doc = await _requireDocument(c.documentId);
    await _refreshBatch(doc.batchId);
  }

  /// Skips a line as a duplicate of its matched transaction.
  Future<void> skipAsDuplicate(String uuid) async {
    final c = await _requireCandidate(uuid);
    if (c.matchedTransactionId == null) {
      _fail('This line has no matching transaction.');
    }
    await _setCandidateState(uuid, 'duplicate_skipped');
  }

  Future<void> discardCandidate(String uuid) =>
      _setCandidateState(uuid, 'discarded');

  Future<void> restoreCandidate(String uuid) =>
      _setCandidateState(uuid, 'pending');

  /// Undo: deletes (soft, synced as tombstones) every transaction this
  /// batch created. Returns how many were undone; lines whose
  /// transaction cannot be deleted (e.g. it has a refund) are kept.
  Future<int> undoBatch(String batchUuid) async {
    final view = await batchView(batchUuid);
    var undone = 0;
    for (final c in view.candidates.where((c) => c.state == 'confirmed')) {
      try {
        await _database.transaction(() async {
          final tx = await _transactions.getTransactionByUuid(
            c.confirmedTransactionId!,
          );
          if (tx != null && tx.status == 'active') {
            await _transactions.deleteTransaction(tx.uuid);
          }
          await (_database.update(
            _database.extractionCandidates,
          )..where((t) => t.id.equals(c.id))).write(
            const ExtractionCandidatesCompanion(state: Value('undone')),
          );
        });
        undone++;
      } on PostingValidationException {
        // Kept: the transaction has dependents.
      }
    }
    await _refreshBatch(batchUuid);
    return undone;
  }

  /// Deletes an import: unconfirmed lines are discarded and original
  /// files removed. Confirmed transactions stay (use undo first).
  Future<void> deleteBatch(String batchUuid) async {
    final docs = await (_database.select(
      _database.importDocuments,
    )..where((t) => t.batchId.equals(batchUuid))).get();
    var removed = 0;
    for (final doc in docs) {
      if (await _deleteOriginal(doc)) {
        removed++;
      }
      await (_database.update(_database.extractionCandidates)..where(
            (t) => t.documentId.equals(doc.uuid) & t.state.equals('pending'),
          ))
          .write(
            const ExtractionCandidatesCompanion(state: Value('discarded')),
          );
    }
    final batch = await _requireBatch(batchUuid);
    await (_database.update(
      _database.importBatches,
    )..where((t) => t.id.equals(batch.id))).write(
      ImportBatchesCompanion(
        state: const Value('discarded'),
        filesDeletedCount: Value(batch.filesDeletedCount + removed),
        updatedAt: Value(_clock()),
      ),
    );
    final root = await _storage.root();
    final dir = Directory('${root.path}/$batchUuid');
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  Future<bool> _deleteOriginal(ImportDocument doc) async {
    final path = doc.storedPath;
    if (path == null) {
      return false;
    }
    final file = File(path);
    if (await file.exists()) {
      await file.delete();
    }
    await (_database.update(_database.importDocuments)
          ..where((t) => t.id.equals(doc.id)))
        .write(const ImportDocumentsCompanion(storedPath: Value(null)));
    return true;
  }

  // ---------------------------------------------------------------
  // Batches.
  // ---------------------------------------------------------------

  Future<ImportBatch> _requireBatch(String uuid) async {
    final row = await (_database.select(
      _database.importBatches,
    )..where((t) => t.uuid.equals(uuid))).getSingleOrNull();
    if (row == null) {
      _fail('Unknown import.');
    }
    return row;
  }

  Future<List<ImportBatch>> listBatches() {
    return (_database.select(_database.importBatches)..orderBy([
          (t) => OrderingTerm(expression: t.createdAt, mode: OrderingMode.desc),
          (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
        ]))
        .get();
  }

  Future<BatchView> batchView(String batchUuid) async {
    final batch = await _requireBatch(batchUuid);
    final docs =
        await (_database.select(_database.importDocuments)
              ..where((t) => t.batchId.equals(batchUuid))
              ..orderBy([(t) => OrderingTerm(expression: t.id)]))
            .get();
    final views = <DocumentView>[];
    for (final doc in docs) {
      final candidates =
          await (_database.select(_database.extractionCandidates)
                ..where((t) => t.documentId.equals(doc.uuid))
                ..orderBy([(t) => OrderingTerm(expression: t.lineIndex)]))
              .get();
      final earlier =
          await (_database.select(_database.importDocuments)
                ..where(
                  (t) =>
                      t.contentHash.equals(doc.contentHash) &
                      t.batchId.equals(batchUuid).not(),
                )
                ..orderBy([(t) => OrderingTerm(expression: t.createdAt)])
                ..limit(1))
              .getSingleOrNull();
      views.add(
        DocumentView(
          document: doc,
          candidates: candidates,
          bankSummary: await _bankSummaryFor(doc.uuid),
          cardStatement: await _cardStatementFor(doc.uuid),
          pendingCardTotals: _summaryFromJson(doc.pendingCardTotals),
          importedBefore: earlier?.createdAt,
        ),
      );
    }
    return BatchView(batch: batch, documents: views);
  }

  /// Recomputes counts and state: `review` while lines wait, otherwise
  /// `completed` (or `partially_failed` when a document failed).
  Future<void> _refreshBatch(String batchUuid) async {
    final view = await batchView(batchUuid);
    if (view.batch.state == 'discarded') {
      return;
    }
    final candidates = view.candidates.toList();
    final failedDocs = view.documents
        .where((d) => d.document.state != 'extracted')
        .length;
    final pending = candidates.where((c) => c.state == 'pending').length;
    final String state;
    if (pending > 0) {
      state = 'review';
    } else if (failedDocs > 0) {
      state = 'partially_failed';
    } else if (view.documents.every((d) => d.document.state == 'extracted')) {
      state = 'completed';
    } else {
      state = 'in_progress';
    }
    final now = _clock();
    await (_database.update(
      _database.importBatches,
    )..where((t) => t.id.equals(view.batch.id))).write(
      ImportBatchesCompanion(
        state: Value(state),
        confirmedCount: Value(
          candidates.where((c) => c.state == 'confirmed').length,
        ),
        duplicateCount: Value(
          candidates
              .where((c) => (c.duplicateScore ?? 0) >= duplicateWeak)
              .length,
        ),
        updatedAt: Value(now),
      ),
    );
  }

  /// Bank statement check (blueprint section 9.6): opening + credits -
  /// debits over confirmed lines must equal closing (1 paisa
  /// tolerance). Never creates balancing entries.
  Future<void> _reconcileBank(String documentUuid) async {
    final summary = await _bankSummaryFor(documentUuid);
    if (summary == null) {
      return;
    }
    final opening = summary.openingBalanceMinorUnits;
    final closing = summary.closingBalanceMinorUnits;
    String status;
    String? note;
    if (opening == null || closing == null) {
      status = 'unreconciled';
      note = 'Opening or closing balance not found.';
    } else {
      final lines =
          await (_database.select(_database.extractionCandidates)..where(
                (t) =>
                    t.documentId.equals(documentUuid) &
                    t.state.isIn(const ['confirmed', 'duplicate_skipped']),
              ))
              .get();
      var movement = 0;
      for (final c in lines) {
        final amount = c.amountMinorUnits ?? 0;
        movement += c.direction == 'credit' ? amount : -amount;
      }
      final drift = opening + movement - closing;
      if (drift.abs() <= 1) {
        status = 'reconciled';
        note = null;
      } else {
        status = 'discrepancy';
        note =
            'Lines imported so far differ from the statement by '
            '${Money(drift.abs(), 'INR').format()}.';
      }
    }
    await (_database.update(
      _database.bankStatementSummaries,
    )..where((t) => t.id.equals(summary.id))).write(
      BankStatementSummariesCompanion(
        reconciliationStatus: Value(status),
        reconciliationNote: Value(note),
      ),
    );
  }

  // ---------------------------------------------------------------
  // Cleanup (blueprint section 9.7).
  // ---------------------------------------------------------------

  /// Deletes expired originals, originals of deleted imports, and any
  /// staging file no row refers to (orphans after a crash). Returns how
  /// many files were removed.
  /// Comparable form of a path (separators differ between how paths are
  /// built and how directory listings return them on some platforms).
  static String _pathKey(String path) =>
      File(path).absolute.path.replaceAll('\\', '/');

  Future<int> cleanup() async {
    final now = _clock();
    var removed = 0;
    final docs = await _database.select(_database.importDocuments).get();
    final batches = {
      for (final b in await _database.select(_database.importBatches).get())
        b.uuid: b,
    };
    final referenced = <String>{};
    for (final doc in docs) {
      final path = doc.storedPath;
      if (path == null) {
        continue;
      }
      final expired =
          doc.retentionExpiresAt != null &&
          !doc.retentionExpiresAt!.isAfter(now);
      final discarded = batches[doc.batchId]?.state == 'discarded';
      if (expired || discarded) {
        if (await _deleteOriginal(doc)) {
          removed++;
          final batch = batches[doc.batchId]!;
          await (_database.update(
            _database.importBatches,
          )..where((t) => t.id.equals(batch.id))).write(
            ImportBatchesCompanion(
              filesDeletedCount: Value(batch.filesDeletedCount + 1),
            ),
          );
          batches[doc.batchId] = batch.copyWith(
            filesDeletedCount: batch.filesDeletedCount + 1,
          );
        }
      } else {
        referenced.add(_pathKey(path));
      }
    }
    final root = await _storage.root();
    await for (final entity in root.list(recursive: true)) {
      if (entity is File && !referenced.contains(_pathKey(entity.path))) {
        await entity.delete();
        removed++;
      }
    }
    await for (final entity in root.list()) {
      if (entity is Directory && await entity.list().isEmpty) {
        await entity.delete();
      }
    }
    // Shares copied by Android but never picked up (app killed first).
    final inbox = Directory('${root.parent.path}/share_inbox');
    if (await inbox.exists()) {
      await for (final entity in inbox.list()) {
        if (entity is File &&
            now.difference(await entity.lastModified()).inMinutes >= 10) {
          await entity.delete();
          removed++;
        }
      }
    }
    return removed;
  }
}
