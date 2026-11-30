// Parsing helpers shared by every import source (Module 7). Pure Dart.
//
// Amounts go through Money.parseNormalised only: the importer
// normalisation rule (blueprint section 9.2) is the one place rounding
// to whole paise is allowed. The raw text is kept for audit.
//
// Security: [sanitizeImportedText] masks anything that looks like a full
// card number before text is stored (only the last 4 digits survive).

import '../domain/money.dart';

const List<String> _monthAbbr = [
  'jan',
  'feb',
  'mar',
  'apr',
  'may',
  'jun',
  'jul',
  'aug',
  'sep',
  'oct',
  'nov',
  'dec',
];

int? _month(String text) {
  final key = text.toLowerCase();
  if (key.length < 3) {
    return null;
  }
  final index = _monthAbbr.indexOf(key.substring(0, 3));
  return index < 0 ? null : index + 1;
}

int _year(int y) => y < 100 ? 2000 + y : y;

DateTime? _date(int year, int month, int day) {
  if (month < 1 || month > 12 || day < 1 || day > 31) {
    return null;
  }
  final date = DateTime(year, month, day);
  // Reject roll-over such as 31/02.
  return date.month == month && date.day == day ? date : null;
}

final RegExp _isoDate = RegExp(r'\b(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})\b');
final RegExp _numericDate = RegExp(
  r'\b(\d{1,2})[-/.](\d{1,2})[-/.](\d{4}|\d{2})\b',
);
final RegExp _namedMonthDate = RegExp(
  r'\b(\d{1,2})(?:st|nd|rd|th)?[\s\-/.,]*([A-Za-z]{3,9})[\s\-/.,]*(\d{4}|\d{2})\b',
);
final RegExp _monthFirstDate = RegExp(
  r'\b([A-Za-z]{3,9})[\s\-/.]*(\d{1,2})(?:st|nd|rd|th)?,?[\s\-/.]*(\d{4})\b',
);

class FoundDate {
  const FoundDate(this.date, this.start, this.end);

  final DateTime date;
  final int start;
  final int end;
}

/// The first date in [text] with its position. Numeric dates are
/// day-first (Indian convention): 05/03/2026 is 5 March 2026.
FoundDate? findImportDate(String text) {
  final found = <FoundDate>[];
  void first(RegExp pattern, DateTime? Function(Match m) build) {
    for (final m in pattern.allMatches(text)) {
      final d = build(m);
      if (d != null) {
        found.add(FoundDate(d, m.start, m.end));
        return;
      }
    }
  }

  first(
    _isoDate,
    (m) => _date(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!)),
  );
  first(
    _numericDate,
    (m) => _date(_year(int.parse(m[3]!)), int.parse(m[2]!), int.parse(m[1]!)),
  );
  first(_namedMonthDate, (m) {
    final month = _month(m[2]!);
    return month == null
        ? null
        : _date(_year(int.parse(m[3]!)), month, int.parse(m[1]!));
  });
  first(_monthFirstDate, (m) {
    final month = _month(m[1]!);
    return month == null
        ? null
        : _date(int.parse(m[3]!), month, int.parse(m[2]!));
  });
  if (found.isEmpty) {
    return null;
  }
  found.sort((a, b) => a.start.compareTo(b.start));
  return found.first;
}

/// The first date found in [text].
DateTime? parseImportDate(String text) => findImportDate(text)?.date;

/// An amount as found in a document.
class ParsedAmount {
  const ParsedAmount({required this.amount, required this.raw, this.sign});

  /// Always non-negative.
  final Money amount;
  final String raw;

  /// `debit` / `credit` when the text says so (Dr/Cr, minus sign,
  /// brackets), otherwise null.
  final String? sign;
}

final RegExp _currency = RegExp(r'(₹|rs\.?|inr)', caseSensitive: false);
final RegExp _plainNumber = RegExp(r'^\d*\.?\d+$');

/// Parses one amount cell such as `₹1,23,456.789`, `-250`, `(250.00)`,
/// `1,200.50 Dr` or `500 CR`. Returns null when it is not an amount.
ParsedAmount? parseImportAmount(String text) {
  final raw = text.trim();
  var s = raw.replaceAll(_currency, '').replaceAll(RegExp(r'\s'), '');
  if (s.isEmpty) {
    return null;
  }
  String? sign;
  final lower = s.toLowerCase();
  if (lower.endsWith('dr') || lower.endsWith('dr.')) {
    sign = 'debit';
    s = s.substring(0, lower.lastIndexOf('dr'));
  } else if (lower.endsWith('cr') || lower.endsWith('cr.')) {
    sign = 'credit';
    s = s.substring(0, lower.lastIndexOf('cr'));
  }
  s = s.replaceAll(',', '');
  if (s.startsWith('(') && s.endsWith(')')) {
    sign ??= 'debit';
    s = s.substring(1, s.length - 1);
  }
  if (s.startsWith('-')) {
    sign ??= 'debit';
    s = s.substring(1);
  } else if (s.startsWith('+')) {
    sign ??= 'credit';
    s = s.substring(1);
  }
  if (s.isEmpty || !_plainNumber.hasMatch(s)) {
    return null;
  }
  final money = Money.tryParseNormalised(s);
  if (money == null) {
    return null;
  }
  return ParsedAmount(amount: money, raw: raw, sign: sign);
}

/// Amount-looking tokens in a line: a number with two decimals (Indian or
/// western grouping) or a currency-prefixed number, with optional
/// sign/brackets and a Dr/Cr suffix.
final RegExp amountToken = RegExp(
  r'(?:(?:₹|rs\.?|inr)\s?)?[-+]?\(?(?:\d{1,3}(?:,\d{2,3})+|\d+)\.\d{1,2}\)?(?:\s?(?:dr|cr)\b\.?)?'
  r'|(?:₹|rs\.?|inr)\s?[-+]?(?:\d{1,3}(?:,\d{2,3})+|\d+)(?:\s?(?:dr|cr)\b\.?)?',
  caseSensitive: false,
);

final RegExp _cardNumber = RegExp(r'\b(?:\d[ -]?){12,18}\d\b');
final RegExp _maskedCard = RegExp(
  r'(?:[xX*•]{2,}[\s-]*)+(?:\d{0,6}[xX*•]+[\s-]*)*(\d{4})\b',
);

/// Masks full card numbers to their last four digits. Runs of 13+
/// digits (cards are 13-19 digits) are masked; 12-digit UPI references
/// are kept.
String sanitizeImportedText(String text) {
  return text.replaceAllMapped(_cardNumber, (m) {
    final digits = m[0]!.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.length < 13) {
      return m[0]!;
    }
    return 'XXXX${digits.substring(digits.length - 4)}';
  });
}

/// Last four digits of a masked or full card/account number in [text].
String? findLastFour(String text) {
  final masked = _maskedCard.firstMatch(text);
  if (masked != null) {
    return masked[1];
  }
  for (final full in _cardNumber.allMatches(text)) {
    final digits = full[0]!.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.length >= 13) {
      return digits.substring(digits.length - 4);
    }
  }
  return null;
}

final RegExp _nonWord = RegExp(r'[^a-z0-9]+');

/// Lower-case words of 3+ letters, numbers dropped (for matching).
Set<String> descriptionWords(String? text) {
  if (text == null) {
    return const {};
  }
  return text
      .toLowerCase()
      .split(_nonWord)
      .where((w) => w.length >= 3 && int.tryParse(w) == null)
      .toSet();
}

/// Word overlap (Jaccard) of two descriptions, 0-1.
double descriptionSimilarity(String? a, String? b) {
  final wa = descriptionWords(a);
  final wb = descriptionWords(b);
  if (wa.isEmpty || wb.isEmpty) {
    return 0;
  }
  return wa.intersection(wb).length / wa.union(wb).length;
}

/// Tidies a narration: collapses spaces, trims separators.
String cleanDescription(String text) {
  return text
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(RegExp(r'^[\s\-:|/,]+|[\s\-:|/,]+$'), '')
      .trim();
}
