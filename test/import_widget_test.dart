import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:expense_tracker/app/app.dart';
import 'package:expense_tracker/app/app_services.dart';
import 'package:expense_tracker/core/database/database_factory.dart';
import 'package:expense_tracker/core/domain/money.dart';
import 'package:expense_tracker/core/import/import_platform.dart';
import 'package:expense_tracker/features/import/import_pages.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test_helpers.dart';
import 'import_samples.dart';

class _Reader implements DocumentReader {
  @override
  Future<DocumentText> readImage(String path) async =>
      const DocumentText([upiReceipt], usedOcr: true);

  @override
  Future<DocumentText> readPdf(String path, {String? password}) async =>
      const DocumentText([cardStatementText]);
}

class _Picker implements ImportPicker {
  _Picker(this.dir);

  final Directory dir;

  Future<List<IncomingFile>> _one(String name, String body, String mime) async {
    final f = File('${dir.path}/$name');
    await f.writeAsString(body);
    return [IncomingFile(path: f.path, name: name, mimeType: mime)];
  }

  @override
  Future<List<IncomingFile>> pickCsv() => _one('hdfc.csv', hdfcCsv, 'text/csv');

  @override
  Future<List<IncomingFile>> pickImages() =>
      _one('pay.jpg', 'img', 'image/jpeg');

  @override
  Future<List<IncomingFile>> pickPdfs() =>
      _one('stmt.pdf', 'pdf', 'application/pdf');

  @override
  Future<List<IncomingFile>> takePhoto() =>
      _one('photo.jpg', 'img', 'image/jpeg');
}

class _Shares implements ShareIntake {
  _Shares(this.initial);

  final List<SharedItem> initial;
  final controller = StreamController<List<SharedItem>>.broadcast();

  @override
  Future<List<SharedItem>> takeInitial() async => initial;

  @override
  Stream<List<SharedItem>> get shares => controller.stream;
}

void main() {
  late Directory temp;

  Future<AppServices> services(
    WidgetTester tester, {
    ShareIntake? shares,
  }) async {
    return (await tester.runAsync(() async {
      temp = await Directory.systemTemp.createTemp('import_widget');
      final database = await const AppDatabaseV2Factory().create(
        executor: NativeDatabase.memory(),
      );
      final s = AppServices(
        database: database,
        syncBackend: SignedOutBackend(),
        importStorage: DirectoryImportStorage(
          Directory('${temp.path}/staging'),
        ),
        documentReader: _Reader(),
        importPicker: _Picker(temp),
        shareIntake: shares,
      );
      await s.accounts.createAccount(
        name: 'Bank',
        kind: 'bank',
        openingBalance: Money(10000000, 'INR'),
        openingOccurredAt: DateTime(2025, 1, 1),
      );
      return s;
    }))!;
  }

  /// Lets database and file work finish while progress spinners show.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      if (i > 3 && find.byType(CircularProgressIndicator).evaluate().isEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();
  }

  Future<void> finish(WidgetTester tester, AppServices s) async {
    await tester.pump(const Duration(seconds: 6));
    await closeServices(tester, s);
    await tester.runAsync(() => temp.delete(recursive: true));
  }

  testWidgets('CSV import: review and import all ready lines', (tester) async {
    final s = await services(tester);
    await pumpWithServices(tester, s, const ImportCenterPage());
    await tester.tap(find.byKey(const Key('import-csv')));
    await settle(tester);
    expect(find.text('Review import'), findsOneWidget);
    expect(find.textContaining('Statement of: Not linked'), findsOneWidget);
    expect(find.textContaining('Bank'), findsWidgets);
    expect(find.textContaining('NEFT CR-ACME CORP-SALARY MAR'), findsOneWidget);
    expect(find.text('Import 3 ready'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-ready')));
    await settle(tester);
    expect(find.text('3 transactions imported.'), findsOneWidget);
    expect(
      find.textContaining('Imported lines match the statement balance.'),
      findsOneWidget,
    );
    final txs = (await tester.runAsync(
      () => s.transactions.listTransactions(status: 'active'),
    ))!;
    expect(txs.where((t) => t.source == 'import'), hasLength(3));
    await finish(tester, s);
  });

  testWidgets('photo import: check one line, then import it', (tester) async {
    final s = await services(tester);
    await pumpWithServices(tester, s, const ImportCenterPage());
    await tester.tap(find.byKey(const Key('import-gallery')));
    await settle(tester);
    expect(find.text('Ramesh Kirana Store'), findsOneWidget);
    expect(find.textContaining('1 line needs a look'), findsOneWidget);
    await tester.tap(find.text('Ramesh Kirana Store'));
    await settle(tester);
    expect(find.text('Imported line'), findsOneWidget);
    expect(find.text('Reference: 412345678901'), findsOneWidget);
    await tester.tap(find.byKey(const Key('candidate-confirm')));
    await settle(tester);
    expect(find.text('Review import'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
    await finish(tester, s);
  });

  testWidgets('a share that launched the app opens its review', (tester) async {
    final shares = _Shares([const SharedItem.text(upiReceipt)]);
    final s = await services(tester, shares: shares);
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(ExpenseTrackerApp(services: s));
    await settle(tester);
    expect(find.text('Review import'), findsOneWidget);
    expect(find.text('Ramesh Kirana Store'), findsOneWidget);
    final batches = (await tester.runAsync(s.imports.listBatches))!;
    expect(batches.single.sourceKind, 'share');
    await shares.controller.close();
    await finish(tester, s);
  });
}
