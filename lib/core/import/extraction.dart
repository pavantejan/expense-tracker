// Extraction results shared by CSV, PDF, image and text imports
// (Module 7). Pure Dart.

import 'dart:convert';

/// Confidence (0-100) and source of one extracted field.
class FieldMeta {
  const FieldMeta(this.confidence, [this.source = 'extracted']);

  final int confidence;

  /// `extracted`, `corrected`, or `inferred`.
  final String source;

  Map<String, Object> toJson() => {'c': confidence, 's': source};

  static FieldMeta fromJson(Object? json) {
    if (json is Map) {
      return FieldMeta(
        (json['c'] as num?)?.toInt() ?? 0,
        (json['s'] as String?) ?? 'extracted',
      );
    }
    return const FieldMeta(0);
  }
}

String encodeFieldMeta(Map<String, FieldMeta> meta) =>
    jsonEncode({for (final e in meta.entries) e.key: e.value.toJson()});

Map<String, FieldMeta> decodeFieldMeta(String json) {
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } on FormatException {
    return {};
  }
  if (decoded is! Map) {
    return {};
  }
  return {
    for (final e in decoded.entries) '${e.key}': FieldMeta.fromJson(e.value),
  };
}

/// Fields a reviewer must see before confirming: amount, date and
/// description. A line's confidence is the lowest of these.
const List<String> keyFields = ['amount', 'date', 'description'];

/// One transaction line found in a document (never a totals row).
class ParsedLine {
  ParsedLine({
    this.date,
    this.description,
    this.merchant,
    this.amountMinorUnits,
    this.direction = 'debit',
    this.rawAmount,
    this.reference,
    this.channel,
    this.balanceMinorUnits,
    Map<String, FieldMeta>? meta,
  }) : meta = meta ?? {};

  DateTime? date;
  String? description;
  String? merchant;
  int? amountMinorUnits;

  /// `debit` (money out) or `credit` (money in).
  String direction;
  String? rawAmount;
  String? reference;
  String? channel;
  int? balanceMinorUnits;
  final Map<String, FieldMeta> meta;

  int get confidence {
    var lowest = 100;
    for (final field in keyFields) {
      final c = meta[field]?.confidence ?? 0;
      if (c < lowest) {
        lowest = c;
      }
    }
    return lowest;
  }
}

/// Statement totals: card or bank. Never turned into candidates.
class StatementSummaryData {
  String? issuer;
  String? lastFour;
  DateTime? periodStart;
  DateTime? periodEnd;
  DateTime? statementDate;
  DateTime? dueDate;
  int? totalDue;
  int? minimumDue;
  int? creditLimit;
  int? availableLimit;
  int? previousBalance;
  int? payments;
  int? purchases;
  int? fees;
  int? taxes;

  /// Bank statements: signed balances.
  int? openingBalance;
  int? closingBalance;
  int? totalDebits;
  int? totalCredits;

  bool get isEmpty =>
      totalDue == null &&
      minimumDue == null &&
      dueDate == null &&
      openingBalance == null &&
      closingBalance == null &&
      totalDebits == null &&
      totalCredits == null;
}

/// What one document produced.
class ExtractionResult {
  ExtractionResult({
    required this.documentKind,
    required this.confidence,
    required this.lines,
    this.summary,
    this.issuer,
  });

  /// `receipt`, `bank_statement`, `card_statement`, or `other`.
  final String documentKind;
  final int confidence;
  final List<ParsedLine> lines;
  final StatementSummaryData? summary;
  final String? issuer;
}
