// CSV import (Module 7): a tolerant reader, header-based column
// detection, and row-to-line mapping. Pure Dart. CSV is structured
// input, so present fields get high confidence and inferred ones low.

import 'dart:convert';

import 'extraction.dart';
import 'import_parsing.dart';

/// Parses CSV text (comma, semicolon or tab separated, quoted fields
/// with doubled quotes, CRLF or LF). Blank lines are dropped.
List<List<String>> parseCsv(String input) {
  var text = input;
  if (text.startsWith('\uFEFF')) {
    text = text.substring(1);
  }
  final delimiter = _detectDelimiter(text);
  final rows = <List<String>>[];
  var row = <String>[];
  final field = StringBuffer();
  var inQuotes = false;
  for (var i = 0; i < text.length; i++) {
    final c = text[i];
    if (inQuotes) {
      if (c == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          field.write('"');
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        field.write(c);
      }
      continue;
    }
    if (c == '"') {
      inQuotes = true;
    } else if (c == delimiter) {
      row.add(field.toString());
      field.clear();
    } else if (c == '\n' || c == '\r') {
      if (c == '\r' && i + 1 < text.length && text[i + 1] == '\n') {
        i++;
      }
      row.add(field.toString());
      field.clear();
      if (row.any((f) => f.trim().isNotEmpty)) {
        rows.add(row);
      }
      row = <String>[];
    } else {
      field.write(c);
    }
  }
  row.add(field.toString());
  if (row.any((f) => f.trim().isNotEmpty)) {
    rows.add(row);
  }
  return rows;
}

String _detectDelimiter(String text) {
  final firstLines = text.split('\n').take(10).join('\n');
  var best = ',';
  var bestCount = 0;
  for (final candidate in const [',', ';', '\t']) {
    var count = 0;
    var inQuotes = false;
    for (final c in firstLines.split('')) {
      if (c == '"') {
        inQuotes = !inQuotes;
      } else if (!inQuotes && c == candidate) {
        count++;
      }
    }
    if (count > bestCount) {
      best = candidate;
      bestCount = count;
    }
  }
  return best;
}

/// Fields a CSV column can map to.
const List<String> csvFields = [
  'date',
  'description',
  'amount',
  'debit',
  'credit',
  'type',
  'reference',
  'balance',
];

const Map<String, String> csvFieldLabels = {
  'date': 'Date',
  'description': 'Description',
  'amount': 'Amount (one column)',
  'debit': 'Money out (debit)',
  'credit': 'Money in (credit)',
  'type': 'Dr/Cr type',
  'reference': 'Reference / UTR',
  'balance': 'Balance',
};

const Map<String, List<String>> _headerWords = {
  'date': [
    'date',
    'txn date',
    'transaction date',
    'tran date',
    'value date',
    'posting date',
    'value dt',
    'txn dt',
  ],
  'description': [
    'description',
    'narration',
    'particulars',
    'details',
    'transaction details',
    'remarks',
    'merchant',
    'payee',
    'note',
    'title',
  ],
  'debit': [
    'debit',
    'debit amount',
    'withdrawal',
    'withdrawals',
    'withdrawal amt',
    'withdrawal amount',
    'dr',
    'dr amount',
    'paid out',
    'money out',
  ],
  'credit': [
    'credit',
    'credit amount',
    'deposit',
    'deposits',
    'deposit amt',
    'deposit amount',
    'cr',
    'cr amount',
    'paid in',
    'money in',
  ],
  'amount': ['amount', 'amt', 'transaction amount', 'txn amount', 'value'],
  'type': [
    'type',
    'dr cr',
    'cr dr',
    'debit credit',
    'transaction type',
    'txn type',
  ],
  'reference': [
    'reference',
    'ref',
    'ref no',
    'reference no',
    'reference number',
    'chq',
    'cheque',
    'chq no',
    'chq ref no',
    'chq ref number',
    'ref no cheque no',
    'utr',
    'utr no',
    'transaction id',
    'txn id',
  ],
  'balance': [
    'balance',
    'closing balance',
    'running balance',
    'available balance',
    'balance amt',
  ],
};

String _normaliseHeader(String text) => text
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
    .replaceAll(RegExp(r'\b(inr|rs)\b'), '')
    .trim()
    .replaceAll(RegExp(r'\s+'), ' ');

/// Which column holds which field, and where the header row is.
class CsvMapping {
  CsvMapping({required this.headerRow, required Map<String, int> columns})
    : columns = Map.unmodifiable(columns);

  /// Index of the header row; data starts on the next row. -1 when the
  /// file has no header.
  final int headerRow;
  final Map<String, int> columns;

  int? operator [](String field) => columns[field];

  bool get isUsable =>
      columns.containsKey('date') &&
      (columns.containsKey('amount') ||
          columns.containsKey('debit') ||
          columns.containsKey('credit'));

  CsvMapping withColumn(String field, int? index) {
    final next = Map<String, int>.from(columns);
    if (index == null) {
      next.remove(field);
    } else {
      next[field] = index;
    }
    return CsvMapping(headerRow: headerRow, columns: next);
  }

  String toJson() => jsonEncode({'headerRow': headerRow, 'columns': columns});

  static CsvMapping? fromJson(String? json) {
    if (json == null) {
      return null;
    }
    try {
      final decoded = jsonDecode(json) as Map<String, Object?>;
      final columns = (decoded['columns'] as Map).map(
        (k, v) => MapEntry('$k', (v as num).toInt()),
      );
      return CsvMapping(
        headerRow: (decoded['headerRow'] as num).toInt(),
        columns: columns,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Finds the header row (within the first 20 rows) and maps columns by
/// their names. Returns null when no usable header is found.
CsvMapping? detectCsvMapping(List<List<String>> rows) {
  CsvMapping? best;
  var bestScore = 0;
  for (var r = 0; r < rows.length && r < 20; r++) {
    final columns = <String, int>{};
    final headers = rows[r].map(_normaliseHeader).toList();
    // Exact names first, then "contains" for longer headers.
    for (final exact in [true, false]) {
      for (var c = 0; c < headers.length; c++) {
        final h = headers[c];
        if (h.isEmpty || columns.containsValue(c)) {
          continue;
        }
        for (final entry in _headerWords.entries) {
          if (columns.containsKey(entry.key)) {
            continue;
          }
          final hit = entry.value.any(
            (w) => exact ? h == w : (w.length > 3 && h.contains(w)),
          );
          if (hit) {
            columns[entry.key] = c;
            break;
          }
        }
      }
    }
    final mapping = CsvMapping(headerRow: r, columns: columns);
    if (mapping.isUsable && columns.length > bestScore) {
      best = mapping;
      bestScore = columns.length;
    }
  }
  return best;
}

final RegExp _totalsRow = RegExp(
  r'opening balance|closing balance|^total|grand total|statement summary|brought forward|carried forward',
  caseSensitive: false,
);

String? _cell(List<String> row, int? index) {
  if (index == null || index < 0 || index >= row.length) {
    return null;
  }
  final value = row[index].trim();
  return value.isEmpty ? null : value;
}

/// The result of applying a mapping: lines, and bank totals derived from
/// a balance column when present.
class CsvExtraction {
  CsvExtraction(this.lines, this.summary, this.skippedRows);

  final List<ParsedLine> lines;
  final StatementSummaryData? summary;

  /// Data rows that were neither a line nor a totals row (shown to the
  /// user as "not understood").
  final int skippedRows;
}

/// Turns data rows into lines. Totals rows are skipped (never lines).
/// With one signed amount column: negative is money out; when no amount
/// in the file is negative, every amount is treated as money out
/// (marked as inferred).
CsvExtraction applyCsvMapping(List<List<String>> rows, CsvMapping mapping) {
  final data = rows.skip(mapping.headerRow + 1).toList();
  final anyNegative = data.any((row) {
    final a = parseImportAmount(_cell(row, mapping['amount']) ?? '');
    return a?.sign == 'debit';
  });
  final lines = <ParsedLine>[];
  var skipped = 0;
  for (final row in data) {
    final description = _cell(row, mapping['description']);
    if (description != null && _totalsRow.hasMatch(description)) {
      continue;
    }
    final dateText = _cell(row, mapping['date']);
    final date = dateText == null ? null : parseImportDate(dateText);
    final debit = parseImportAmount(_cell(row, mapping['debit']) ?? '');
    final credit = parseImportAmount(_cell(row, mapping['credit']) ?? '');
    final single = parseImportAmount(_cell(row, mapping['amount']) ?? '');
    ParsedAmount? amount;
    String direction = 'debit';
    var directionMeta = const FieldMeta(95);
    if (debit != null && debit.amount.isPositive) {
      amount = debit;
      direction = 'debit';
    } else if (credit != null && credit.amount.isPositive) {
      amount = credit;
      direction = 'credit';
    } else if (single != null && single.amount.isPositive) {
      amount = single;
      final type = (_cell(row, mapping['type']) ?? '').toLowerCase();
      if (type.startsWith('cr') ||
          type.contains('credit') ||
          type.contains('deposit')) {
        direction = 'credit';
      } else if (type.startsWith('dr') ||
          type.contains('debit') ||
          type.contains('withdraw')) {
        direction = 'debit';
      } else if (single.sign != null) {
        direction = single.sign!;
      } else if (anyNegative) {
        direction = 'credit';
      } else {
        direction = 'debit';
        directionMeta = const FieldMeta(60, 'inferred');
      }
    }
    if (date == null || amount == null) {
      if (date == null && amount == null) {
        continue;
      }
      skipped++;
      continue;
    }
    final clean = description == null
        ? null
        : cleanDescription(sanitizeImportedText(description));
    final balance = parseImportAmount(_cell(row, mapping['balance']) ?? '');
    lines.add(
      ParsedLine(
        date: date,
        description: clean,
        amountMinorUnits: amount.amount.amountMinorUnits,
        direction: direction,
        rawAmount: amount.raw,
        reference: _cell(row, mapping['reference']),
        balanceMinorUnits: balance == null
            ? null
            : (balance.sign == 'debit'
                  ? -balance.amount.amountMinorUnits
                  : balance.amount.amountMinorUnits),
        meta: {
          'date': const FieldMeta(95),
          'amount': const FieldMeta(95),
          'description': FieldMeta(clean == null ? 30 : 90),
          'direction': directionMeta,
        },
      ),
    );
  }
  return CsvExtraction(lines, _bankTotals(lines), skipped);
}

/// Opening/closing balance and totals from a running-balance column.
StatementSummaryData? _bankTotals(List<ParsedLine> lines) {
  if (lines.isEmpty || lines.any((l) => l.balanceMinorUnits == null)) {
    return null;
  }
  final ordered = List<ParsedLine>.from(lines);
  if (ordered.first.date!.isAfter(ordered.last.date!)) {
    // Newest first: reverse so balances run forwards.
    ordered.setAll(0, ordered.reversed.toList());
  }
  int signed(ParsedLine l) =>
      l.direction == 'credit' ? l.amountMinorUnits! : -l.amountMinorUnits!;
  var debits = 0;
  var credits = 0;
  for (final l in ordered) {
    if (l.direction == 'credit') {
      credits += l.amountMinorUnits!;
    } else {
      debits += l.amountMinorUnits!;
    }
  }
  return StatementSummaryData()
    ..periodStart = ordered.first.date
    ..periodEnd = ordered.last.date
    ..openingBalance = ordered.first.balanceMinorUnits! - signed(ordered.first)
    ..closingBalance = ordered.last.balanceMinorUnits
    ..totalDebits = debits
    ..totalCredits = credits;
}
