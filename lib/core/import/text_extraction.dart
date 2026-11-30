// Text extraction (Module 7): classifies document text (from PDF text,
// OCR or a share) and parses receipts / payment confirmations and
// statement lines, with statement totals kept separate. Pure Dart and
// deterministic: the same text always gives the same result.

import 'extraction.dart';
import 'import_parsing.dart';

const List<String> _issuers = [
  'HDFC',
  'ICICI',
  'SBI',
  'Axis',
  'Kotak',
  'IDFC',
  'Yes Bank',
  'IndusInd',
  'AU Bank',
  'RBL',
  'Federal Bank',
  'Canara',
  'PNB',
  'Bank of Baroda',
  'Union Bank',
  'American Express',
  'Citi',
  'Standard Chartered',
  'HSBC',
  'OneCard',
  'Paytm',
  'PhonePe',
  'Google Pay',
  'GPay',
  'CRED',
  'Amazon Pay',
  'BHIM',
];

const Map<String, String> _issuerAliases = {
  'State Bank of India': 'SBI',
  'Amex': 'American Express',
  'Citibank': 'Citi',
};

String? guessIssuer(String text) {
  final lower = text.toLowerCase();
  for (final alias in _issuerAliases.entries) {
    if (lower.contains(alias.key.toLowerCase())) {
      return alias.value;
    }
  }
  for (final issuer in _issuers) {
    if (RegExp('\\b${RegExp.escape(issuer.toLowerCase())}\\b')
        .hasMatch(lower)) {
      return issuer;
    }
  }
  return null;
}

int _count(String lower, List<String> words) =>
    words.where((w) => lower.contains(w)).length;

const List<String> _cardWords = [
  'minimum amount due',
  'min amount due',
  'minimum due',
  'total amount due',
  'total due',
  'payment due date',
  'credit limit',
  'available credit',
  'card statement',
  'credit card',
];

const List<String> _bankWords = [
  'opening balance',
  'closing balance',
  'account statement',
  'statement of account',
  'withdrawal',
  'deposit',
  'account number',
  'a/c no',
  'ifsc',
  'branch',
];

const List<String> _receiptWords = [
  'paid',
  'payment successful',
  'transaction successful',
  'upi',
  'receipt',
  'invoice',
  'total',
  'bill',
  'order',
  'received',
  'sent',
  'gst',
];

/// Lines that start with a date (statement rows).
int _dateLines(List<String> lines) => lines.where((l) {
  final d = findImportDate(l);
  return d != null && d.start <= 3;
}).length;

/// Document kind and confidence (0-100) from its text.
({String kind, int confidence}) classifyText(String text) {
  final lower = text.toLowerCase();
  final lines = text.split('\n');
  final card = _count(lower, _cardWords);
  final bank = _count(lower, _bankWords);
  final receipt = _count(lower, _receiptWords);
  final dated = _dateLines(lines);
  if (card >= 2) {
    return (kind: 'card_statement', confidence: (55 + card * 10).clamp(0, 95));
  }
  if (bank >= 2 || (bank >= 1 && dated >= 3)) {
    return (kind: 'bank_statement', confidence: (55 + bank * 10).clamp(0, 95));
  }
  if (dated >= 3) {
    return (kind: 'bank_statement', confidence: 45);
  }
  if (receipt >= 1 || amountToken.hasMatch(text)) {
    return (kind: 'receipt', confidence: (50 + receipt * 10).clamp(0, 90));
  }
  return (kind: 'other', confidence: 20);
}

/// Extracts [text] according to its classified (or forced) kind.
ExtractionResult extractFromText(String text, {String? forcedKind}) {
  final classified = classifyText(text);
  final kind = forcedKind ?? classified.kind;
  final confidence = forcedKind == null ? classified.confidence : 100;
  final issuer = guessIssuer(text);
  switch (kind) {
    case 'card_statement':
    case 'bank_statement':
      final summary = kind == 'card_statement'
          ? parseCardSummary(text)
          : parseBankSummary(text);
      summary.issuer = issuer;
      return ExtractionResult(
        documentKind: kind,
        confidence: confidence,
        lines: parseStatementLines(text, card: kind == 'card_statement'),
        summary: summary,
        issuer: issuer,
      );
    default:
      final line = parseReceiptText(text);
      return ExtractionResult(
        documentKind: kind,
        confidence: confidence,
        lines: line == null ? const [] : [line],
        issuer: issuer,
      );
  }
}

// -----------------------------------------------------------------
// Receipts and payment confirmations.
// -----------------------------------------------------------------

final RegExp _totalWords = RegExp(
  r'grand total|net amount|total amount|amount paid|total paid|you paid|paid|debited|amount|total|sent|received|credited',
  caseSensitive: false,
);

final RegExp _currencyMark = RegExp(r'₹|rs\.?|inr', caseSensitive: false);

final RegExp _reference = RegExp(
  r'(?:utr(?:\s*no\.?)?|upi\s*ref(?:erence)?(?:\s*(?:no|id)\.?)?|upi\s*transaction\s*id|ref(?:erence)?\.?\s*(?:no\.?|number|id)|transaction\s*id|txn\s*id|order\s*id)\s*[:#\-]?\s*([A-Za-z0-9]{6,30})',
  caseSensitive: false,
);

final RegExp _payee = RegExp(
  r'(?:paid to|sent to|payment to|to|merchant|payee|received from|from)\s*[:\-]?\s*([A-Za-z][A-Za-z0-9 &.,()\x27\-]{1,40})',
  caseSensitive: false,
);

const List<String> _noiseLine = [
  'payment successful',
  'transaction successful',
  'successful',
  'receipt',
  'invoice',
  'tax invoice',
  'gst',
  'date',
  'time',
  'upi',
  'total',
  'amount',
  'paid',
  'thank',
  'bank',
  'ref',
  'transaction',
  'order',
];

String? _merchantFrom(List<String> lines) {
  for (final line in lines) {
    final m = _payee.firstMatch(line);
    if (m != null) {
      final name = cleanDescription(
        m[1]!
            .split(
              RegExp(r'\s{2,}|\bon\b|\bvia\b|\bupi\b', caseSensitive: false),
            )
            .first,
      );
      if (name.length >= 2 && !RegExp(r'^\d').hasMatch(name)) {
        return name;
      }
    }
  }
  for (final line in lines) {
    final t = line.trim();
    final lower = t.toLowerCase();
    if (t.length < 3 ||
        !RegExp('[A-Za-z]{3}').hasMatch(t) ||
        amountToken.hasMatch(t) ||
        findImportDate(t) != null ||
        _noiseLine.any(lower.startsWith)) {
      continue;
    }
    return cleanDescription(t);
  }
  return null;
}

/// One receipt / payment confirmation, or null without an amount.
ParsedLine? parseReceiptText(String rawText) {
  final text = sanitizeImportedText(rawText);
  final lines = text
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  ParsedAmount? amount;
  var amountConfidence = 0;
  // 1. An amount on a line with a "total/paid" word (the last such line
  //    wins: totals come after items).
  for (final line in lines) {
    if (!_totalWords.hasMatch(line)) {
      continue;
    }
    final tokens = amountToken.allMatches(line).toList();
    if (tokens.isEmpty) {
      continue;
    }
    final parsed = parseImportAmount(tokens.last[0]!);
    if (parsed != null && parsed.amount.isPositive) {
      amount = parsed;
      amountConfidence = 85;
    }
  }
  // 2. Otherwise the largest currency-marked amount (a payment screen
  //    shows the amount as "₹ 1,250"), then the largest decimal amount.
  if (amount == null) {
    for (final currencyMarked in [true, false]) {
      for (final m in amountToken.allMatches(text)) {
        if (currencyMarked != _currencyMark.hasMatch(m[0]!)) {
          continue;
        }
        final parsed = parseImportAmount(m[0]!);
        if (parsed != null &&
            parsed.amount.isPositive &&
            (amount == null || parsed.amount > amount.amount)) {
          amount = parsed;
          amountConfidence = currencyMarked ? 75 : 50;
        }
      }
      if (amount != null) {
        break;
      }
    }
  }
  if (amount == null) {
    return null;
  }
  final date = parseImportDate(text);
  final reference = _reference.firstMatch(text)?[1];
  final merchant = _merchantFrom(lines);
  final lower = text.toLowerCase();
  final credit = RegExp(
    r'received from|credited|refund|cashback|money received',
  ).hasMatch(lower);
  final channel = lower.contains('upi')
      ? 'UPI'
      : lower.contains('card')
      ? 'Card'
      : lower.contains('cash')
      ? 'Cash'
      : null;
  return ParsedLine(
    date: date,
    description: merchant,
    merchant: merchant,
    amountMinorUnits: amount.amount.amountMinorUnits,
    direction: credit ? 'credit' : 'debit',
    rawAmount: amount.raw,
    reference: reference,
    channel: channel,
    meta: {
      'amount': FieldMeta(amountConfidence),
      'date': FieldMeta(date == null ? 0 : 80),
      'description': FieldMeta(merchant == null ? 0 : 65),
      'direction': FieldMeta(credit ? 70 : 60, 'inferred'),
      if (reference != null) 'reference': const FieldMeta(85),
    },
  );
}

// -----------------------------------------------------------------
// Statement lines.
// -----------------------------------------------------------------

final RegExp _summaryLine = RegExp(
  r'opening balance|closing balance|^\s*total|grand total|minimum (amount )?due|total (amount )?due|payment due|credit limit|available (credit )?limit|previous balance|statement (date|period)|brought forward|carried forward|page \d',
  caseSensitive: false,
);

final RegExp _creditWords = RegExp(
  r'\b(payment received|payment thank|thank you|refund|reversal|cashback|credit|deposit|salary|interest credit|neft cr|imps cr|by transfer)\b',
  caseSensitive: false,
);

final RegExp _upiRef = RegExp(r'\b(\d{12})\b');

/// Transaction rows of a statement: a date near the start, then a
/// description, then one or more amounts. Totals rows are skipped.
List<ParsedLine> parseStatementLines(String rawText, {required bool card}) {
  final text = sanitizeImportedText(rawText);
  final result = <ParsedLine>[];
  int? previousBalance;
  for (final rawLine in text.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty || _summaryLine.hasMatch(line)) {
      continue;
    }
    final found = findImportDate(line);
    if (found == null || found.start > 3) {
      continue;
    }
    var rest = line.substring(found.end);
    // A second (value/posting) date right after the first is dropped.
    final second = findImportDate(rest);
    if (second != null && second.start <= 2) {
      rest = rest.substring(second.end);
    }
    final tokens = amountToken.allMatches(rest).toList();
    if (tokens.isEmpty) {
      continue;
    }
    final amounts = [
      for (final t in tokens) (match: t, parsed: parseImportAmount(t[0]!)),
    ].where((a) => a.parsed != null).toList();
    if (amounts.isEmpty) {
      continue;
    }
    ParsedAmount txn;
    int? balance;
    if (!card && amounts.length >= 2) {
      txn = amounts[amounts.length - 2].parsed!;
      final b = amounts.last.parsed!;
      balance = b.sign == 'debit'
          ? -b.amount.amountMinorUnits
          : b.amount.amountMinorUnits;
    } else {
      txn = amounts.first.parsed!;
    }
    if (!txn.amount.isPositive) {
      continue;
    }
    final descriptionText = cleanDescription(
      rest.substring(0, amounts.first.match.start),
    );
    String direction;
    FieldMeta directionMeta;
    if (txn.sign != null) {
      direction = txn.sign!;
      directionMeta = const FieldMeta(90);
    } else if (balance != null && previousBalance != null) {
      direction = balance > previousBalance ? 'credit' : 'debit';
      directionMeta = const FieldMeta(85);
    } else if (_creditWords.hasMatch(descriptionText)) {
      direction = 'credit';
      directionMeta = const FieldMeta(70, 'inferred');
    } else {
      direction = 'debit';
      directionMeta = const FieldMeta(60, 'inferred');
    }
    if (balance != null) {
      previousBalance = balance;
    }
    result.add(
      ParsedLine(
        date: found.date,
        description: descriptionText.isEmpty ? null : descriptionText,
        amountMinorUnits: txn.amount.amountMinorUnits,
        direction: direction,
        rawAmount: txn.raw,
        reference: _upiRef.firstMatch(descriptionText)?[1],
        channel:
            RegExp(r'\bupi\b', caseSensitive: false).hasMatch(descriptionText)
            ? 'UPI'
            : null,
        balanceMinorUnits: balance,
        meta: {
          'date': const FieldMeta(85),
          'amount': const FieldMeta(80),
          'description': FieldMeta(descriptionText.isEmpty ? 20 : 70),
          'direction': directionMeta,
        },
      ),
    );
  }
  return result;
}

// -----------------------------------------------------------------
// Statement totals.
// -----------------------------------------------------------------

/// The amount after [label] on its line, or the first amount on the
/// next line.
int? _amountAfter(List<String> lines, RegExp label, {bool signed = false}) {
  for (var i = 0; i < lines.length; i++) {
    final m = label.firstMatch(lines[i]);
    if (m == null) {
      continue;
    }
    final sameLine = amountToken.firstMatch(lines[i].substring(m.end));
    final token =
        sameLine ??
        (i + 1 < lines.length ? amountToken.firstMatch(lines[i + 1]) : null);
    final parsed = token == null ? null : parseImportAmount(token[0]!);
    if (parsed != null) {
      final value = parsed.amount.amountMinorUnits;
      return signed && parsed.sign == 'debit' ? -value : value;
    }
  }
  return null;
}

DateTime? _dateAfter(List<String> lines, RegExp label) {
  for (var i = 0; i < lines.length; i++) {
    final m = label.firstMatch(lines[i]);
    if (m == null) {
      continue;
    }
    final same = parseImportDate(lines[i].substring(m.end));
    if (same != null) {
      return same;
    }
    if (i + 1 < lines.length) {
      final next = parseImportDate(lines[i + 1]);
      if (next != null) {
        return next;
      }
    }
  }
  return null;
}

({DateTime? start, DateTime? end}) _period(List<String> lines) {
  final label = RegExp(
    r'statement period|billing period|billing cycle|period|from',
    caseSensitive: false,
  );
  for (final line in lines) {
    final m = label.firstMatch(line);
    if (m == null) {
      continue;
    }
    final rest = line.substring(m.end);
    final first = findImportDate(rest);
    if (first == null) {
      continue;
    }
    final second = findImportDate(rest.substring(first.end));
    if (second != null) {
      return (start: first.date, end: second.date);
    }
  }
  return (start: null, end: null);
}

RegExp _label(String pattern) => RegExp(pattern, caseSensitive: false);

/// Card statement totals (best effort; reviewed by the user).
StatementSummaryData parseCardSummary(String rawText) {
  final text = sanitizeImportedText(rawText);
  final lines = text.split('\n').map((l) => l.trim()).toList();
  final period = _period(lines);
  final cardLine = lines.firstWhere(
    (l) =>
        RegExp(r'card', caseSensitive: false).hasMatch(l) &&
        findLastFour(l) != null,
    orElse: () => '',
  );
  return StatementSummaryData()
    ..lastFour = cardLine.isEmpty ? null : findLastFour(cardLine)
    ..periodStart = period.start
    ..periodEnd = period.end
    ..statementDate = _dateAfter(lines, _label(r'statement date'))
    ..dueDate = _dateAfter(lines, _label(r'payment due date|due date'))
    ..totalDue = _amountAfter(
      lines,
      _label(r'total (amount )?due|total payment due|total outstanding'),
    )
    ..minimumDue = _amountAfter(
      lines,
      _label(r'min(imum)? (amount )?(payment )?due'),
    )
    ..availableLimit = _amountAfter(lines, _label(r'available (credit )?limit'))
    ..creditLimit = _amountAfter(
      lines,
      _label(r'(?<!available )(?<!cash )credit limit'),
    )
    ..previousBalance = _amountAfter(
      lines,
      _label(r'previous (statement )?balance|opening balance'),
    )
    ..payments = _amountAfter(lines, _label(r'payments?(/| and )credits?'))
    ..purchases = _amountAfter(
      lines,
      _label(r'purchases?(/| and )(debits?|other charges)'),
    )
    ..fees = _amountAfter(lines, _label(r'fees?( and| &)? charges'))
    ..taxes = _amountAfter(lines, _label(r'\bgst\b|\btaxes\b'));
}

/// Bank statement totals (best effort; reviewed by the user).
StatementSummaryData parseBankSummary(String rawText) {
  final text = sanitizeImportedText(rawText);
  final lines = text.split('\n').map((l) => l.trim()).toList();
  final period = _period(lines);
  String? lastFour;
  for (final line in lines) {
    if (!RegExp(r'a/?c|account', caseSensitive: false).hasMatch(line)) {
      continue;
    }
    lastFour = findLastFour(line);
    final digits = RegExp(r'\b\d{9,18}\b').firstMatch(line)?[0];
    lastFour ??= digits?.substring(digits.length - 4);
    if (lastFour != null) {
      break;
    }
  }
  return StatementSummaryData()
    ..lastFour = lastFour
    ..periodStart = period.start
    ..periodEnd = period.end
    ..openingBalance = _amountAfter(
      lines,
      _label(r'opening balance'),
      signed: true,
    )
    ..closingBalance = _amountAfter(
      lines,
      _label(r'closing balance'),
      signed: true,
    )
    ..totalDebits = _amountAfter(lines, _label(r'total (debits?|withdrawals?)'))
    ..totalCredits = _amountAfter(lines, _label(r'total (credits?|deposits?)'));
}
