import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:expense_tracker/app/app_services.dart';
import 'package:expense_tracker/core/database/database_factory.dart';
import 'package:expense_tracker/core/domain/ledger/posting_rules.dart';
import 'package:expense_tracker/core/domain/money.dart';
import 'package:expense_tracker/core/import/csv_import.dart';
import 'package:expense_tracker/core/import/extraction.dart';
import 'package:expense_tracker/core/import/import_platform.dart';
import 'package:expense_tracker/data/database/v2/app_database_v2.dart';
import 'package:expense_tracker/data/repositories/credit_card_repository.dart';
import 'package:expense_tracker/data/repositories/import_repository.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test_helpers.dart';
import 'import_samples.dart';

Money inr(int minor) => Money(minor, 'INR');

/// Returns fixed text for PDFs and images; PDFs starting `LOCKED` need the
/// password `secret`; images containing `BROKEN` fail.
class FakeReader implements DocumentReader {
  FakeReader(this.textFor);

  final String Function(String path) textFor;

  @override
  Future<DocumentText> readImage(String path) async {
    if (await File(path).readAsString() == 'BROKEN') {
      throw const DocumentReadException('The image could not be read.');
    }
    return DocumentText([textFor(path)], usedOcr: true);
  }

  @override
  Future<DocumentText> readPdf(String path, {String? password}) async {
    final content = await File(path).readAsString();
    if (content.startsWith('LOCKED') && password != 'secret') {
      throw PdfPasswordRequiredException(wrongPassword: password != null);
    }
    return DocumentText([textFor(path)]);
  }
}

void main() {
  late Directory temp;
  late AppServices s;
  late ImportRepository repo;
  late String bank;
  var now = DateTime(2026, 3, 20, 10);
  var readerText = upiReceipt;

  Future<IncomingFile> file(String name, String content, String mime) async {
    final f = File('${temp.path}/incoming_$name');
    await f.writeAsString(content);
    return IncomingFile(path: f.path, name: name, mimeType: mime);
  }

  setUp(() async {
    now = DateTime(2026, 3, 20, 10);
    readerText = upiReceipt;
    temp = await Directory.systemTemp.createTemp('import_test');
    final database = await const AppDatabaseV2Factory().create(
      executor: NativeDatabase.memory(),
    );
    s = AppServices(
      database: database,
      syncBackend: SignedOutBackend(),
      clock: () => now,
      importStorage: DirectoryImportStorage(Directory('${temp.path}/staging')),
      documentReader: FakeReader((_) => readerText),
    );
    repo = s.imports;
    bank = (await s.accounts.createAccount(
      name: 'Bank',
      kind: 'bank',
      openingBalance: inr(10000000),
      openingOccurredAt: DateTime(2026, 1, 1),
    )).uuid;
  });

  tearDown(() async {
    await s.close();
    await temp.delete(recursive: true);
  });

  test('CSV: stage, extract, confirm, reconcile, re-run, undo', () async {
    final incoming = await file('hdfc.csv', hdfcCsv, 'text/csv');
    final batchUuid = await repo.createBatch(
      sourceKind: 'csv',
      files: [incoming],
    );
    expect(File(incoming.path).existsSync(), isFalse, reason: 'source moved');
    await repo.processBatch(batchUuid);
    var view = await repo.batchView(batchUuid);
    final doc = view.documents.single;
    expect(doc.document.state, 'extracted');
    expect(doc.document.documentKind, 'bank_statement');
    expect(File(doc.document.storedPath!).existsSync(), isTrue);
    expect(doc.document.storedPath, contains('staging'));
    expect(doc.document.retentionExpiresAt, DateTime(2026, 4, 19, 10));
    expect(doc.candidates, hasLength(3));
    expect(doc.candidates.every((c) => c.accountId == bank), isTrue);
    expect(doc.bankSummary!.openingBalanceMinorUnits, 5000000);
    expect(view.batch.state, 'review');

    final result = await repo.confirmReady(batchUuid);
    expect(result.confirmed, 3);
    view = await repo.batchView(batchUuid);
    expect(view.batch.state, 'completed');
    expect(view.batch.confirmedCount, 3);
    expect(
      view.documents.single.bankSummary!.reconciliationStatus,
      'reconciled',
    );
    final salary = view.candidates.firstWhere((c) => c.direction == 'credit');
    final tx = (await s.transactions.getTransactionByUuid(
      salary.confirmedTransactionId!,
    ))!;
    expect(tx.kind, 'income');
    expect(tx.source, 'import');
    expect(tx.notes, 'Ref: N062260001');
    expect(tx.occurredAt, DateTime(2026, 3, 2, 12));

    // Re-running extraction never re-creates confirmed lines.
    await repo.processDocument(doc.document.uuid);
    view = await repo.batchView(batchUuid);
    expect(view.candidates, hasLength(3));
    expect(view.candidates.every((c) => c.state == 'confirmed'), isTrue);

    // Importing the same file again: flagged, nothing ready.
    final again = await repo.createBatch(
      sourceKind: 'csv',
      files: [await file('hdfc.csv', hdfcCsv, 'text/csv')],
    );
    await repo.processBatch(again);
    final second = await repo.batchView(again);
    expect(second.documents.single.importedBefore, isNotNull);
    expect(
      second.candidates.map((c) => c.duplicateScore),
      everyElement(greaterThanOrEqualTo(duplicateStrong)),
    );
    expect(second.candidates.where((c) => repo.isReady(c)), isEmpty);

    // Undo deletes the created transactions through the normal path.
    expect(await repo.undoBatch(batchUuid), 3);
    final deleted = (await s.transactions.getTransactionByUuid(tx.uuid))!;
    expect(deleted.status, 'deleted');
    view = await repo.batchView(batchUuid);
    expect(view.candidates.every((c) => c.state == 'undone'), isTrue);
  });

  test('receipt image: merchant, reference and category learning', () async {
    final batchUuid = await repo.createBatch(
      sourceKind: 'gallery',
      files: [await file('pay.jpg', 'x', 'image/jpeg')],
    );
    await repo.processBatch(batchUuid);
    final c = (await repo.batchView(batchUuid)).candidates.single;
    expect(c.amountMinorUnits, 125000);
    expect(c.merchant, 'Ramesh Kirana Store');
    expect(c.accountId, bank);
    expect(c.categoryId, 'other');
    expect(c.entryKind, 'expense');

    await repo.updateCandidate(c.uuid, const CandidateEdit(categoryId: 'food'));
    final tx = await repo.confirmCandidate(c.uuid);
    expect(tx.description, 'Ramesh Kirana Store');
    expect(tx.paymentChannel, 'UPI');
    expect(tx.notes, 'Ref: 412345678901');
    expect(tx.merchantId, isNotNull);

    // The merchant now suggests Food for the next receipt.
    final next = await repo.createBatch(
      sourceKind: 'share',
      texts: [upiReceipt.replaceAll('412345678901', '499999999999')],
    );
    await repo.processBatch(next);
    final second = (await repo.batchView(next)).candidates.single;
    expect(second.categoryId, 'food');
    expect(second.duplicateScore, duplicateStrong);
    expect(second.matchedTransactionId, tx.uuid);
    await repo.skipAsDuplicate(second.uuid);
    expect((await repo.batchView(next)).batch.state, 'completed');
  });

  test('corrections are marked and confirmation validates', () async {
    final batchUuid = await repo.createBatch(
      sourceKind: 'text',
      texts: ['Paid ₹ 99.00 to Tea Stall'],
    );
    await repo.processBatch(batchUuid);
    final c = (await repo.batchView(batchUuid)).candidates.single;
    expect(c.occurredAt, isNull);
    expect(repo.isReady(c), isFalse);
    await expectLater(
      repo.confirmCandidate(c.uuid),
      throwsA(isA<PostingValidationException>()),
    );
    await expectLater(
      repo
          .updateCandidate(
            c.uuid,
            CandidateEdit(occurredAt: DateTime(2026, 3, 25)),
          )
          .then((_) => repo.confirmCandidate(c.uuid)),
      throwsA(isA<PostingValidationException>()),
      reason: 'future date',
    );
    final edited = await repo.updateCandidate(
      c.uuid,
      CandidateEdit(occurredAt: DateTime(2026, 3, 19), amount: inr(12000)),
    );
    final meta = decodeFieldMeta(edited.fieldMeta);
    expect(meta['date']!.source, 'corrected');
    expect(meta['amount']!.source, 'corrected');
    final tx = await repo.confirmCandidate(c.uuid);
    expect(tx.amountMinorUnits, 12000);
    await expectLater(
      repo.confirmCandidate(c.uuid),
      throwsA(isA<PostingValidationException>()),
    );
  });

  test('protected PDF asks for the password and never stores it', () async {
    final batchUuid = await repo.createBatch(
      sourceKind: 'pdf',
      files: [await file('locked.pdf', 'LOCKED', 'application/pdf')],
    );
    await repo.processBatch(batchUuid);
    var doc = (await repo.batchView(batchUuid)).documents.single;
    expect(doc.document.state, 'needs_password');
    await repo.processBatch(batchUuid, passwords: {doc.document.uuid: 'nope'});
    doc = (await repo.batchView(batchUuid)).documents.single;
    expect(doc.document.failureReason, 'The password is not correct.');
    await repo.processBatch(
      batchUuid,
      passwords: {doc.document.uuid: 'secret'},
    );
    doc = (await repo.batchView(batchUuid)).documents.single;
    expect(doc.document.state, 'extracted');
    expect(doc.document.passwordProtected, isTrue);
    expect(doc.document.toString(), isNot(contains('secret')));
  });

  test('one unreadable file does not fail the others', () async {
    final batchUuid = await repo.createBatch(
      sourceKind: 'gallery',
      files: [
        await file('broken.jpg', 'BROKEN', 'image/jpeg'),
        await file('good.jpg', 'x', 'image/jpeg'),
      ],
    );
    await repo.processBatch(batchUuid);
    final view = await repo.batchView(batchUuid);
    expect(view.documents.map((d) => d.document.state), [
      'failed',
      'extracted',
    ]);
    expect(view.batch.state, 'review');
    await repo.discardCandidate(view.candidates.single.uuid);
    expect((await repo.batchView(batchUuid)).batch.state, 'partially_failed');
  });

  test('CSV without known headers waits for a column mapping', () async {
    final batchUuid = await repo.createBatch(
      sourceKind: 'csv',
      files: [
        await file(
          'odd.csv',
          'When,What,How much\n01/03/2026,Tea,20\n',
          'text/csv',
        ),
      ],
    );
    await repo.processBatch(batchUuid);
    final doc = (await repo.batchView(batchUuid)).documents.single;
    expect(doc.document.state, 'needs_mapping');
    await repo.processDocument(
      doc.document.uuid,
      csvMapping: CsvMapping(
        headerRow: 0,
        columns: {'date': 0, 'description': 1, 'amount': 2},
      ),
    );
    final after = (await repo.batchView(batchUuid)).documents.single;
    expect(after.document.state, 'extracted');
    expect(after.candidates.single.amountMinorUnits, 2000);
    expect(CsvMapping.fromJson(after.document.csvMapping)!['amount'], 2);
  });

  group('card statements', () {
    late CreditCard card;

    setUp(() async {
      card = await s.cards.createCard(
        const CardDraft(
          name: 'HDFC Card',
          lastFourDigits: '1234',
          billingDay: 15,
          dueDay: 5,
        ),
      );
      readerText = cardStatementText;
    });

    test(
      'auto-linked by last 4: totals to the statement, lines to review',
      () async {
        final batchUuid = await repo.createBatch(
          sourceKind: 'pdf',
          files: [await file('stmt.pdf', 'pdf', 'application/pdf')],
        );
        await repo.processBatch(batchUuid);
        final doc = (await repo.batchView(batchUuid)).documents.single;
        expect(doc.document.creditCardId, card.uuid);
        expect(doc.document.accountId, isNull);
        expect(doc.document.pendingCardTotals, isNull);
        final statement = doc.cardStatement!;
        expect(statement.source, 'import');
        expect(statement.totalDueMinorUnits, 1234567);
        expect(statement.minimumDueMinorUnits, 62000);
        expect(statement.dueDate, DateTime(2026, 4, 5));
        expect(statement.creditCardId, card.uuid);
        expect(doc.candidates, hasLength(4));
        expect(
          doc.candidates.every((c) => c.accountId == card.accountId),
          isTrue,
        );
        final payment = doc.candidates[2];
        expect(payment.entryKind, 'transfer');
        expect(candidateProblem(payment), 'Choose the other account.');
        await repo.updateCandidate(
          payment.uuid,
          CandidateEdit(counterAccountUuid: bank),
        );
        final tx = await repo.confirmCandidate(payment.uuid);
        expect(tx.kind, 'card_payment');
        expect(tx.sourceAccountId, bank);
        expect(tx.destinationAccountId, card.accountId);
      },
    );

    test(
      'classification is exclusive and moves the totals atomically',
      () async {
        readerText = cardStatementText.replaceAll('1234', '9999');
        final batchUuid = await repo.createBatch(
          sourceKind: 'pdf',
          files: [await file('stmt.pdf', 'pdf', 'application/pdf')],
        );
        await repo.processBatch(batchUuid);
        var doc = (await repo.batchView(batchUuid)).documents.single;
        expect(doc.document.creditCardId, isNull);
        expect(doc.pendingCardTotals!.totalDue, 1234567);
        expect(doc.candidates.first.accountId, isNull);
        final docUuid = doc.document.uuid;

        await expectLater(
          repo.classifyDocument(
            docUuid,
            kind: 'card_statement',
            accountUuid: bank,
            creditCardUuid: card.uuid,
          ),
          throwsA(isA<PostingValidationException>()),
        );
        await expectLater(
          repo.classifyDocument(
            docUuid,
            kind: 'card_statement',
            accountUuid: bank,
          ),
          throwsA(isA<PostingValidationException>()),
        );
        await expectLater(
          s.database
              .into(s.database.importDocuments)
              .insert(
                ImportDocumentsCompanion.insert(
                  uuid: 'bad',
                  batchId: batchUuid,
                  format: 'pdf',
                  contentHash: 'h',
                  createdAt: now,
                  accountId: Value(bank),
                  creditCardId: Value(card.uuid),
                ),
              ),
          throwsA(anything),
          reason: 'the database rejects both links too',
        );

        await repo.classifyDocument(
          docUuid,
          kind: 'card_statement',
          creditCardUuid: card.uuid,
        );
        doc = (await repo.batchView(batchUuid)).documents.single;
        expect(doc.cardStatement!.creditCardId, card.uuid);
        expect(doc.pendingCardTotals, isNull);
        expect(doc.candidates.first.accountId, card.accountId);

        await repo.classifyDocument(docUuid, kind: 'other');
        doc = (await repo.batchView(batchUuid)).documents.single;
        expect(doc.cardStatement, isNull);
        expect(doc.document.creditCardId, isNull);
        expect(await s.cards.statements(card.uuid), isEmpty);
      },
    );
  });

  test('cleanup: expired originals, deleted imports and orphans', () async {
    final first = await repo.createBatch(
      sourceKind: 'text',
      texts: ['Paid ₹ 10.00 to A'],
    );
    final second = await repo.createBatch(
      sourceKind: 'text',
      texts: ['Paid ₹ 20.00 to B'],
    );
    await repo.processBatch(second);
    final root = Directory('${temp.path}/staging');
    final orphan = File('${root.path}/stray.tmp')..writeAsStringSync('x');
    expect(await repo.cleanup(), 1, reason: 'only the orphan');
    expect(orphan.existsSync(), isFalse);

    await repo.deleteBatch(second);
    final deleted = await repo.batchView(second);
    expect(deleted.batch.state, 'discarded');
    expect(deleted.documents.single.document.storedPath, isNull);
    expect(deleted.candidates.single.state, 'discarded');

    now = DateTime(2026, 4, 20, 10);
    expect(await repo.cleanup(), 1, reason: 'first batch expired');
    final expired = await repo.batchView(first);
    expect(expired.documents.single.document.storedPath, isNull);
    expect(expired.batch.filesDeletedCount, 1);
    expect(root.listSync(recursive: true).whereType<File>(), isEmpty);
  });

  test('retention 0 keeps originals until the import is deleted', () async {
    await repo.setRetentionDays(0);
    expect(await repo.retentionDays(), 0);
    final batchUuid = await repo.createBatch(
      sourceKind: 'text',
      texts: ['Paid ₹ 10.00 to A'],
    );
    final doc = (await repo.batchView(batchUuid)).documents.single;
    expect(doc.document.retentionExpiresAt, isNull);
    now = DateTime(2030, 1, 1);
    expect(await repo.cleanup(), 0);
  });

  test('v12 to v13 migration adds the import tables', () async {
    final schema = File('test/fixtures/schema_v12.sql').readAsStringSync();
    final db = AppDatabaseV2(
      NativeDatabase.memory(
        setup: (raw) {
          if (raw.select('PRAGMA user_version').single.values.first != 0) {
            return;
          }
          raw.execute(schema);
          raw.execute('PRAGMA user_version = 12');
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
    expect(await db.select(db.importBatches).get(), isEmpty);
    expect(await db.select(db.importDocuments).get(), isEmpty);
    expect(await db.select(db.extractionCandidates).get(), isEmpty);
    expect(await db.select(db.bankStatementSummaries).get(), isEmpty);
  });
}
