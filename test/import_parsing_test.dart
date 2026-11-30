import 'package:expense_tracker/core/domain/money.dart';
import 'package:expense_tracker/core/import/csv_import.dart';
import 'package:expense_tracker/core/import/extraction.dart';
import 'package:expense_tracker/core/import/import_parsing.dart';
import 'package:expense_tracker/core/import/text_extraction.dart';
import 'package:flutter_test/flutter_test.dart';

import 'import_samples.dart';

void main() {
  group('import parsing', () {
    test('dates are day-first and validated', () {
      expect(parseImportDate('05/03/2026'), DateTime(2026, 3, 5));
      expect(parseImportDate('05-03-26'), DateTime(2026, 3, 5));
      expect(parseImportDate('2026-03-05'), DateTime(2026, 3, 5));
      expect(parseImportDate('5 Mar 2026'), DateTime(2026, 3, 5));
      expect(parseImportDate('05-MAR-26'), DateTime(2026, 3, 5));
      expect(parseImportDate('March 5, 2026'), DateTime(2026, 3, 5));
      expect(parseImportDate('31/02/2026'), isNull);
      expect(parseImportDate('no date here'), isNull);
    });

    test('amounts: grouping, currency, Dr/Cr, brackets, normalisation', () {
      ParsedAmount p(String s) => parseImportAmount(s)!;
      expect(p('₹1,23,456.78').amount, Money(12345678, 'INR'));
      expect(p('Rs. 500').amount, Money(50000, 'INR'));
      expect(p('1,200.50 Dr').sign, 'debit');
      expect(p('500 CR').sign, 'credit');
      expect(p('(250.00)').sign, 'debit');
      expect(p('-99.5').amount, Money(9950, 'INR'));
      // Importer rule: more than 2 decimals is rounded half away from 0.
      expect(p('10.005').amount, Money(1001, 'INR'));
      expect(p('10.005').raw, '10.005');
      expect(parseImportAmount('abc'), isNull);
      expect(parseImportAmount(''), isNull);
    });

    test('full card numbers are masked; UPI references kept', () {
      expect(
        sanitizeImportedText('POS 4111 1111 1111 1111 AMAZON'),
        'POS XXXX1111 AMAZON',
      );
      expect(
        sanitizeImportedText('UPI 612345678901 ok'),
        'UPI 612345678901 ok',
      );
      expect(findLastFour('Card No: 4893 XXXX XXXX 1234'), '1234');
      expect(findLastFour('A/c XXXXXXX5678'), '5678');
    });

    test('description similarity', () {
      expect(descriptionSimilarity('SWIGGY BANGALORE', 'Swiggy order'), 1 / 3);
      expect(descriptionSimilarity('', 'x'), 0);
    });
  });

  group('CSV import', () {
    test('reader handles quotes, commas and blank lines', () {
      final rows = parseCsv('a,"b, c","d ""q"""\r\n\r\n1,2,3\n');
      expect(rows, [
        ['a', 'b, c', 'd "q"'],
        ['1', '2', '3'],
      ]);
      expect(parseCsv('x;y\n1;2'), [
        ['x', 'y'],
        ['1', '2'],
      ]);
    });

    test('bank export: header found, totals skipped, card masked', () {
      final rows = parseCsv(hdfcCsv);
      final mapping = detectCsvMapping(rows)!;
      expect(mapping.headerRow, 2);
      expect(mapping['date'], 0);
      expect(mapping['description'], 1);
      expect(mapping['reference'], 2);
      expect(mapping['debit'], 4);
      expect(mapping['credit'], 5);
      expect(mapping['balance'], 6);
      final result = applyCsvMapping(rows, mapping);
      expect(result.lines, hasLength(3));
      final swiggy = result.lines[0];
      expect(swiggy.date, DateTime(2026, 3, 1));
      expect(swiggy.amountMinorUnits, 45000);
      expect(swiggy.direction, 'debit');
      expect(swiggy.reference, '0000612345678901');
      final salary = result.lines[1];
      expect(salary.direction, 'credit');
      expect(salary.amountMinorUnits, 7500000);
      expect(result.lines[2].description, 'POS XXXX1111 AMAZON, BANGALORE');
      expect(result.lines[2].amountMinorUnits, 129950);
      final summary = result.summary!;
      expect(summary.openingBalance, 5000000);
      expect(summary.closingBalance, 12325050);
      expect(summary.totalDebits, 45000 + 129950);
      expect(summary.totalCredits, 7500000);
      expect(
        summary.openingBalance! + summary.totalCredits! - summary.totalDebits!,
        summary.closingBalance,
      );
    });

    test('single unsigned amount column is inferred as money out', () {
      final rows = parseCsv('Date,Description,Amount\n2026-03-01,Tea,20\n');
      final mapping = detectCsvMapping(rows)!;
      final line = applyCsvMapping(rows, mapping).lines.single;
      expect(line.direction, 'debit');
      expect(line.meta['direction']!.source, 'inferred');
    });

    test('signed amount column: positive is money in', () {
      final rows = parseCsv(
        'Date,Description,Amount\n01/03/2026,Shop,-20\n02/03/2026,Refund,5\n',
      );
      final lines = applyCsvMapping(rows, detectCsvMapping(rows)!).lines;
      expect(lines.map((l) => l.direction), ['debit', 'credit']);
    });

    test('no recognisable header gives no mapping', () {
      expect(detectCsvMapping(parseCsv('foo,bar\n1,2\n')), isNull);
    });

    test('mapping round-trips through JSON', () {
      final m = CsvMapping(headerRow: 0, columns: {'date': 0, 'amount': 2});
      final back = CsvMapping.fromJson(m.toJson())!;
      expect(back.headerRow, 0);
      expect(back['amount'], 2);
    });
  });

  group('text extraction', () {
    test('card statement: totals separate from lines', () {
      final result = extractFromText(cardStatementText);
      expect(result.documentKind, 'card_statement');
      expect(result.issuer, 'HDFC');
      final s = result.summary!;
      expect(s.lastFour, '1234');
      expect(s.statementDate, DateTime(2026, 3, 15));
      expect(s.dueDate, DateTime(2026, 4, 5));
      expect(s.periodStart, DateTime(2026, 2, 16));
      expect(s.periodEnd, DateTime(2026, 3, 15));
      expect(s.totalDue, 1234567);
      expect(s.minimumDue, 62000);
      expect(s.creditLimit, 10000000);
      expect(s.availableLimit, 8765433);
      final lines = result.lines;
      expect(lines, hasLength(4));
      expect(lines.map((l) => l.amountMinorUnits), [
        45000,
        299900,
        500000,
        145050,
      ]);
      expect(lines[2].direction, 'credit');
      expect(lines[0].direction, 'debit');
      expect(lines[0].description, 'SWIGGY BANGALORE');
    });

    test('UPI confirmation becomes one line', () {
      final result = extractFromText(upiReceipt);
      expect(result.documentKind, 'receipt');
      final line = result.lines.single;
      expect(line.amountMinorUnits, 125000);
      expect(line.date, DateTime(2026, 3, 12));
      expect(line.merchant, 'Ramesh Kirana Store');
      expect(line.reference, '412345678901');
      expect(line.channel, 'UPI');
      expect(line.direction, 'debit');
      expect(line.confidence, greaterThanOrEqualTo(65));
    });

    test('bank statement text: balance gives direction', () {
      final result = extractFromText(bankText);
      expect(result.documentKind, 'bank_statement');
      expect(result.issuer, 'SBI');
      expect(result.summary!.openingBalance, 1000000);
      expect(result.summary!.closingBalance, 5680000);
      expect(result.summary!.lastFour, '5678');
      final lines = result.lines;
      expect(lines, hasLength(3));
      expect(lines.map((l) => l.direction), ['debit', 'credit', 'debit']);
      expect(lines[1].amountMinorUnits, 5000000);
      expect(lines[1].balanceMinorUnits, 5800000);
    });

    test('forced kind overrides classification', () {
      final result = extractFromText(upiReceipt, forcedKind: 'other');
      expect(result.documentKind, 'other');
      expect(result.confidence, 100);
    });

    test('field meta encodes and decodes', () {
      final meta = {'amount': const FieldMeta(80, 'corrected')};
      final back = decodeFieldMeta(encodeFieldMeta(meta));
      expect(back['amount']!.confidence, 80);
      expect(back['amount']!.source, 'corrected');
      expect(decodeFieldMeta('nonsense'), isEmpty);
    });
  });
}
