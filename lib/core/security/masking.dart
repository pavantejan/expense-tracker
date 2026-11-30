// Masking of card and account numbers (blueprint sections 11.2, 11.5).
// This is the only place that formats a masked number: last four digits
// only, everywhere (screens, Sheets, notifications). Full numbers, CVV
// and PIN are never accepted or stored.

final RegExp _fourDigits = RegExp(r'^[0-9]{4}$');

/// Normalises user input to exactly four digits, or null when empty.
/// Throws [FormatException] for anything else (a full card number is
/// rejected rather than truncated, so it is never held by mistake).
String? parseLastFourDigits(String? input) {
  final trimmed = (input ?? '').replaceAll(' ', '');
  if (trimmed.isEmpty) {
    return null;
  }
  if (!_fourDigits.hasMatch(trimmed)) {
    throw const FormatException('Enter only the last 4 digits of the card.');
  }
  return trimmed;
}

/// `•••• 1234`, or an empty string without digits.
String maskedCardNumber(String? lastFourDigits) {
  if (lastFourDigits == null || !_fourDigits.hasMatch(lastFourDigits)) {
    return '';
  }
  return '•••• $lastFourDigits';
}
