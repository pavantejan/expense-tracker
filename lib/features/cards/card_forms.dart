import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_services.dart';
import '../../core/domain/credit_card.dart';
import '../../core/domain/money.dart';
import '../../core/utils/formatting.dart';
import '../../data/database/v2/app_database_v2.dart';
import '../../data/repositories/credit_card_repository.dart';
import '../common/ui.dart';

const Map<int, String> _reminderChoices = {
  -1: 'No reminder',
  0: 'On the due day',
  1: '1 day before',
  2: '2 days before',
  3: '3 days before',
  5: '5 days before',
  7: '1 week before',
};

Widget _dropdown<T>({
  Key? key,
  required String label,
  required T? value,
  required Map<T, String> items,
  required ValueChanged<T?> onChanged,
  String? helper,
}) {
  return DropdownButtonFormField<T>(
    key: key,
    initialValue: items.containsKey(value) ? value : null,
    isExpanded: true,
    decoration: InputDecoration(
      labelText: label,
      helperText: helper,
      border: const OutlineInputBorder(),
    ),
    items: [
      for (final e in items.entries)
        DropdownMenuItem(value: e.key, child: Text(e.value)),
    ],
    onChanged: onChanged,
  );
}

Widget _amountField({
  Key? key,
  required TextEditingController controller,
  required String label,
  bool required = true,
  bool allowZero = false,
  String? helper,
  ValueChanged<String>? onChanged,
}) {
  return TextFormField(
    key: key,
    controller: controller,
    keyboardType: const TextInputType.numberWithOptions(decimal: true),
    decoration: InputDecoration(
      labelText: label,
      helperText: helper,
      prefixText: '₹ ',
      border: const OutlineInputBorder(),
    ),
    onChanged: onChanged,
    validator: (v) {
      final text = (v ?? '').trim();
      if (text.isEmpty) {
        return required ? 'Enter an amount' : null;
      }
      final m = Money.tryParse(text);
      if (m == null || m.isNegative || (!allowZero && m.isZero)) {
        return 'Enter an amount (up to 2 decimals)';
      }
      return null;
    },
  );
}

Money? _optionalMoney(TextEditingController c) {
  final text = c.text.trim();
  return text.isEmpty ? null : Money.parse(text);
}

String _decimal(int? minor) =>
    minor == null ? '' : Money(minor, 'INR').toDecimalString();

Future<DateTime?> _pickDate(BuildContext context, DateTime initial) {
  return showDatePicker(
    context: context,
    initialDate: initial,
    firstDate: DateTime(2000),
    lastDate: DateTime(DateTime.now().year + 10),
  );
}

Widget _dateTile({
  Key? key,
  required IconData icon,
  required String label,
  required DateTime value,
  required VoidCallback onTap,
}) {
  return ListTile(
    key: key,
    contentPadding: EdgeInsets.zero,
    leading: Icon(icon),
    title: Text(label),
    subtitle: Text(formatDate(value)),
    onTap: onTap,
  );
}

/// Adds or edits a credit card. With [attachAccount], adds details to an
/// existing credit-card account.
class CardFormPage extends StatefulWidget {
  const CardFormPage({super.key, this.cardUuid, this.attachAccount});

  final String? cardUuid;
  final Account? attachAccount;

  @override
  State<CardFormPage> createState() => _CardFormPageState();
}

class _CardFormPageState extends State<CardFormPage> {
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _issuer = TextEditingController();
  final _lastFour = TextEditingController();
  final _limit = TextEditingController();
  final _owed = TextEditingController();
  int _billingDay = 15;
  int _dueDay = 5;
  int? _reminder = 3;
  bool _loading = true;
  bool _saving = false;
  AppServices? _services;

  bool get _isNew => widget.cardUuid == null && widget.attachAccount == null;

  DateTime get _exampleClosing {
    final now = DateTime.now();
    return clampedDay(now.year, now.month, _billingDay);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      _services = AppScope.of(context);
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final attach = widget.attachAccount;
    if (attach != null) {
      _name.text = attach.name;
    }
    final uuid = widget.cardUuid;
    if (uuid != null) {
      final view = await _services!.cards.cardView(uuid);
      if (view != null) {
        _name.text = view.account.name;
        _issuer.text = view.card.issuer ?? '';
        _lastFour.text = view.card.lastFourDigits ?? '';
        _limit.text = _decimal(view.card.creditLimitMinorUnits);
        _billingDay = view.card.billingDayOfMonth;
        _dueDay = view.card.dueDayOfMonth;
        _reminder = view.card.reminderDaysBefore;
      }
    }
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _issuer.dispose();
    _lastFour.dispose();
    _limit.dispose();
    _owed.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }
    setState(() => _saving = true);
    final s = _services!;
    try {
      final draft = CardDraft(
        name: _name.text,
        issuer: _issuer.text,
        lastFourDigits: _lastFour.text,
        creditLimit: _optionalMoney(_limit),
        billingDay: _billingDay,
        dueDay: _dueDay,
        reminderDaysBefore: _reminder,
        openingOutstanding: _isNew ? _optionalMoney(_owed) : null,
      );
      if (widget.cardUuid != null) {
        await s.cards.updateCard(widget.cardUuid!, draft);
      } else if (widget.attachAccount != null) {
        await s.cards.attachCard(widget.attachAccount!.uuid, draft);
      } else {
        await s.cards.createCard(draft);
        unawaited(s.sync.requestSync());
      }
      unawaited(s.runRecurring());
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (error) {
      if (mounted) {
        showMessage(context, friendlyError(error));
      }
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final days = {for (var d = 1; d <= 31; d++) d: '$d'};
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.cardUuid == null ? 'Add credit card' : 'Edit card'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Form(
              key: _formKey,
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  TextFormField(
                    key: const Key('card-name'),
                    controller: _name,
                    readOnly: widget.attachAccount != null,
                    textCapitalization: TextCapitalization.words,
                    decoration: const InputDecoration(
                      labelText: 'Card name',
                      hintText: 'e.g. HDFC Millennia',
                      border: OutlineInputBorder(),
                    ),
                    validator: (v) =>
                        (v ?? '').trim().isEmpty ? 'Enter a name' : null,
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    key: const Key('card-issuer'),
                    controller: _issuer,
                    textCapitalization: TextCapitalization.words,
                    decoration: const InputDecoration(
                      labelText: 'Bank / issuer (optional)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    key: const Key('card-last-four'),
                    controller: _lastFour,
                    keyboardType: TextInputType.number,
                    maxLength: 4,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: 'Last 4 digits (optional)',
                      helperText:
                          'Only the last 4 digits are stored. Never enter '
                          'the full number, CVV or PIN.',
                      helperMaxLines: 2,
                      border: OutlineInputBorder(),
                    ),
                    validator: (v) {
                      final text = (v ?? '').trim();
                      return text.isEmpty || text.length == 4
                          ? null
                          : 'Enter exactly 4 digits';
                    },
                  ),
                  const SizedBox(height: 8),
                  _amountField(
                    key: const Key('card-limit'),
                    controller: _limit,
                    label: 'Credit limit (optional)',
                    required: false,
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: _dropdown<int>(
                          key: const Key('card-billing-day'),
                          label: 'Statement day',
                          value: _billingDay,
                          items: days,
                          onChanged: (v) =>
                              setState(() => _billingDay = v ?? _billingDay),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _dropdown<int>(
                          key: const Key('card-due-day'),
                          label: 'Payment due day',
                          value: _dueDay,
                          items: days,
                          onChanged: (v) =>
                              setState(() => _dueDay = v ?? _dueDay),
                        ),
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 8, 4, 16),
                    child: Text(
                      'For example, a statement on ${formatDate(_exampleClosing)} '
                      'is due on ${formatDate(dueDateForClosing(_exampleClosing, _billingDay, _dueDay))}.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                  _dropdown<int>(
                    key: const Key('card-reminder'),
                    label: 'Bill reminder',
                    value: _reminder ?? -1,
                    items: _reminderChoices,
                    onChanged: (v) => setState(
                      () => _reminder = v == null || v < 0 ? null : v,
                    ),
                  ),
                  if (_isNew) ...[
                    const SizedBox(height: 16),
                    _amountField(
                      key: const Key('card-owed'),
                      controller: _owed,
                      label: 'Amount owed today (optional)',
                      helper: 'What you currently owe on this card',
                      required: false,
                      allowZero: true,
                    ),
                  ],
                  const SizedBox(height: 24),
                  FilledButton.icon(
                    key: const Key('save-card'),
                    onPressed: _saving ? null : _save,
                    icon: const Icon(Icons.check_rounded),
                    label: const Text('Save'),
                  ),
                ],
              ),
            ),
    );
  }
}

/// Adds or edits a manual card statement (totals only).
class StatementFormPage extends StatefulWidget {
  const StatementFormPage({
    super.key,
    required this.cardUuid,
    this.statementUuid,
  });

  final String cardUuid;
  final String? statementUuid;

  @override
  State<StatementFormPage> createState() => _StatementFormPageState();
}

class _StatementFormPageState extends State<StatementFormPage> {
  final _formKey = GlobalKey<FormState>();
  final _total = TextEditingController();
  final _minimum = TextEditingController();
  final _previous = TextEditingController();
  final _payments = TextEditingController();
  final _purchases = TextEditingController();
  final _refunds = TextEditingController();
  final _fees = TextEditingController();
  final _taxes = TextEditingController();
  late DateTime _periodStart;
  late DateTime _periodEnd;
  late DateTime _statementDate;
  late DateTime _dueDate;
  bool _loading = true;
  bool _saving = false;
  AppServices? _services;

  List<TextEditingController> get _controllers => [
    _total,
    _minimum,
    _previous,
    _payments,
    _purchases,
    _refunds,
    _fees,
    _taxes,
  ];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      _services = AppScope.of(context);
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final cards = _services!.cards;
    final uuid = widget.statementUuid;
    final existing = uuid == null ? null : await cards.statementByUuid(uuid);
    if (existing != null) {
      _periodStart = existing.periodStart;
      _periodEnd = existing.periodEnd;
      _statementDate = existing.statementDate;
      _dueDate = existing.dueDate;
      _total.text = _decimal(existing.totalDueMinorUnits);
      _minimum.text = _decimal(existing.minimumDueMinorUnits);
      _previous.text = _decimal(existing.previousBalanceMinorUnits);
      _payments.text = _decimal(existing.paymentsMinorUnits);
      _purchases.text = _decimal(existing.purchasesMinorUnits);
      _refunds.text = _decimal(existing.refundsMinorUnits);
      _fees.text = _decimal(existing.feesMinorUnits);
      _taxes.text = _decimal(existing.taxesMinorUnits);
    } else {
      final suggested = await cards.suggestStatement(widget.cardUuid);
      _periodStart = suggested.periodStart;
      _periodEnd = suggested.periodEnd;
      _statementDate = suggested.statementDate;
      _dueDate = suggested.dueDate;
      _total.text = suggested.totalDue.toDecimalString();
      _minimum.text = suggested.minimumDue.toDecimalString();
    }
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _pick(String which) async {
    final initial = switch (which) {
      'start' => _periodStart,
      'end' => _periodEnd,
      'statement' => _statementDate,
      _ => _dueDate,
    };
    final picked = await _pickDate(context, initial);
    if (picked == null) {
      return;
    }
    setState(() {
      switch (which) {
        case 'start':
          _periodStart = picked;
        case 'end':
          _periodEnd = picked;
        case 'statement':
          _statementDate = picked;
        default:
          _dueDate = picked;
      }
    });
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }
    setState(() => _saving = true);
    final s = _services!;
    try {
      await s.cards.saveStatement(
        widget.cardUuid,
        StatementDraft(
          periodStart: _periodStart,
          periodEnd: _periodEnd,
          statementDate: _statementDate,
          dueDate: _dueDate,
          totalDue: Money.parse(_total.text.trim()),
          minimumDue: Money.parse(_minimum.text.trim()),
          previousBalance: _optionalMoney(_previous),
          payments: _optionalMoney(_payments),
          purchases: _optionalMoney(_purchases),
          refunds: _optionalMoney(_refunds),
          fees: _optionalMoney(_fees),
          taxes: _optionalMoney(_taxes),
        ),
        uuid: widget.statementUuid,
      );
      unawaited(s.runRecurring());
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (error) {
      if (mounted) {
        showMessage(context, friendlyError(error));
      }
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget optional(TextEditingController c, String label) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: _amountField(
        controller: c,
        label: label,
        required: false,
        allowZero: true,
      ),
    );
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.statementUuid == null ? 'Add statement' : 'Edit statement',
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Form(
              key: _formKey,
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  Text(
                    'Pre-filled from your card days and the app\'s balance. '
                    'Change anything to match your statement.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  _dateTile(
                    icon: Icons.first_page_rounded,
                    label: 'Period from',
                    value: _periodStart,
                    onTap: () => _pick('start'),
                  ),
                  _dateTile(
                    icon: Icons.last_page_rounded,
                    label: 'Period to',
                    value: _periodEnd,
                    onTap: () => _pick('end'),
                  ),
                  _dateTile(
                    icon: Icons.receipt_long_rounded,
                    label: 'Statement date',
                    value: _statementDate,
                    onTap: () => _pick('statement'),
                  ),
                  _dateTile(
                    key: const Key('statement-due-date'),
                    icon: Icons.event_rounded,
                    label: 'Payment due date',
                    value: _dueDate,
                    onTap: () => _pick('due'),
                  ),
                  const SizedBox(height: 8),
                  _amountField(
                    key: const Key('statement-total'),
                    controller: _total,
                    label: 'Total amount due',
                    allowZero: true,
                  ),
                  const SizedBox(height: 16),
                  _amountField(
                    key: const Key('statement-minimum'),
                    controller: _minimum,
                    label: 'Minimum amount due',
                    allowZero: true,
                  ),
                  const SizedBox(height: 8),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: const Text('More details (optional)'),
                    children: [
                      optional(_previous, 'Previous balance'),
                      optional(_payments, 'Payments / credits'),
                      optional(_purchases, 'Purchases / debits'),
                      optional(_refunds, 'Refunds'),
                      optional(_fees, 'Fees and charges'),
                      optional(_taxes, 'Taxes (GST)'),
                    ],
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    key: const Key('save-statement'),
                    onPressed: _saving ? null : _save,
                    icon: const Icon(Icons.check_rounded),
                    label: const Text('Save'),
                  ),
                ],
              ),
            ),
    );
  }
}

/// Adds or edits an EMI plan on a card or a loan.
class EmiFormPage extends StatefulWidget {
  const EmiFormPage({super.key, this.emiUuid, this.cardUuid});

  final String? emiUuid;

  /// Pre-selects this card for a new EMI.
  final String? cardUuid;

  @override
  State<EmiFormPage> createState() => _EmiFormPageState();
}

class _EmiFormPageState extends State<EmiFormPage> {
  final _formKey = GlobalKey<FormState>();
  final _title = TextEditingController();
  final _total = TextEditingController();
  final _instalment = TextEditingController();
  final _count = TextEditingController(text: '12');
  final _alreadyPaid = TextEditingController(text: '0');
  final _rate = TextEditingController();
  bool _onCard = true;
  String? _card;
  String? _account;
  String? _category;
  bool _records = true;
  DateTime _firstDue = DateTime.now();
  int? _reminder = 1;
  List<CardView> _cards = const [];
  List<Account> _accounts = const [];
  List<Category> _categories = const [];
  bool _loading = true;
  bool _saving = false;
  AppServices? _services;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      _services = AppScope.of(context);
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final s = _services!;
    _cards = await s.cards.listCards();
    _accounts = (await s.accounts.listAccounts(includeArchived: false))
        .where((a) => !isLiabilityKind(a.kind))
        .toList();
    _categories = categoriesForSide(
      await s.categories.listCategories(includeArchived: false),
      'expense',
    );
    _card = widget.cardUuid ?? _cards.firstOrNull?.card.uuid;
    _account = _accounts.firstOrNull?.uuid;
    _onCard = _cards.isNotEmpty || widget.cardUuid != null;
    final uuid = widget.emiUuid;
    final existing = uuid == null ? null : await s.cards.emiByUuid(uuid);
    if (existing != null) {
      _title.text = existing.title;
      _total.text = _decimal(existing.totalMinorUnits);
      _instalment.text = _decimal(existing.instalmentMinorUnits);
      _count.text = '${existing.totalInstalments}';
      _alreadyPaid.text = '${existing.manualPaidInstalments}';
      _rate.text = existing.interestRateBasisPoints == null
          ? ''
          : Money(existing.interestRateBasisPoints!, 'INR').toDecimalString();
      _onCard = existing.creditCardId != null;
      _card = existing.creditCardId ?? _card;
      _account = existing.accountId ?? _account;
      _category = existing.categoryId;
      _records = existing.recordsTransactions;
      _firstDue = existing.startDate;
      _reminder = existing.reminderDaysBefore;
    }
    _fixCategory();
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  void _fixCategory() {
    if (_categories.any((c) => c.categoryId == _category)) {
      return;
    }
    final preferred = _onCard ? 'shopping' : 'bills';
    _category =
        _categories
            .where((c) => c.categoryId == preferred)
            .firstOrNull
            ?.categoryId ??
        _categories.firstOrNull?.categoryId;
  }

  @override
  void dispose() {
    _title.dispose();
    _total.dispose();
    _instalment.dispose();
    _count.dispose();
    _alreadyPaid.dispose();
    _rate.dispose();
    super.dispose();
  }

  /// Instalment preview: the entered one, or the total split evenly.
  Money? get _instalmentValue {
    final typed = Money.tryParse(_instalment.text.trim());
    if (typed != null) {
      return typed;
    }
    final total = Money.tryParse(_total.text.trim());
    final count = int.tryParse(_count.text.trim());
    if (total == null || count == null || count < 1) {
      return null;
    }
    return Money(total.amountMinorUnits ~/ count, 'INR');
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }
    final instalment = _instalmentValue;
    if (instalment == null) {
      return;
    }
    setState(() => _saving = true);
    final s = _services!;
    try {
      final rate = Money.tryParse(_rate.text.trim());
      await s.cards.saveEmi(
        EmiDraft(
          title: _title.text,
          total: Money.parse(_total.text.trim()),
          instalment: instalment,
          count: int.parse(_count.text.trim()),
          firstDue: _firstDue,
          creditCardUuid: _onCard ? _card : null,
          accountUuid: _onCard ? null : _account,
          categoryId: _records ? _category : null,
          recordsTransactions: _records,
          alreadyPaid: int.tryParse(_alreadyPaid.text.trim()) ?? 0,
          interestRateBasisPoints: rate?.amountMinorUnits,
          reminderDaysBefore: _reminder,
        ),
        uuid: widget.emiUuid,
      );
      unawaited(s.runRecurring());
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (error) {
      if (mounted) {
        showMessage(context, friendlyError(error));
      }
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  String? _countValidator(String? v, {required int min}) {
    final n = int.tryParse((v ?? '').trim());
    return n == null || n < min || n > 600 ? '$min–600' : null;
  }

  @override
  Widget build(BuildContext context) {
    final preview = _instalmentValue;
    final noPayer = _onCard ? _cards.isEmpty : _accounts.isEmpty;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.emiUuid == null ? 'Add EMI' : 'Edit EMI'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Form(
              key: _formKey,
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: true, label: Text('Card EMI')),
                      ButtonSegment(value: false, label: Text('Loan EMI')),
                    ],
                    selected: {_onCard},
                    onSelectionChanged: (v) => setState(() {
                      _onCard = v.first;
                      _fixCategory();
                    }),
                  ),
                  const SizedBox(height: 16),
                  if (noPayer)
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.info_outline_rounded),
                        title: Text(
                          _onCard
                              ? 'Add a credit card first'
                              : 'Add a bank account first',
                        ),
                      ),
                    )
                  else if (_onCard)
                    _dropdown<String>(
                      key: const Key('emi-card'),
                      label: 'Card',
                      value: _card,
                      items: {
                        for (final c in _cards)
                          c.card.uuid: [
                            c.account.name,
                            if (c.masked.isNotEmpty) c.masked,
                          ].join(' '),
                      },
                      onChanged: (v) => setState(() => _card = v),
                    )
                  else
                    _dropdown<String>(
                      key: const Key('emi-account'),
                      label: 'Paid from',
                      value: _account,
                      items: {for (final a in _accounts) a.uuid: a.name},
                      onChanged: (v) => setState(() => _account = v),
                    ),
                  const SizedBox(height: 16),
                  TextFormField(
                    key: const Key('emi-title'),
                    controller: _title,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: const InputDecoration(
                      labelText: 'Name',
                      hintText: 'e.g. Phone, Laptop, Home loan',
                      border: OutlineInputBorder(),
                    ),
                    validator: (v) =>
                        (v ?? '').trim().isEmpty ? 'Enter a name' : null,
                  ),
                  const SizedBox(height: 16),
                  _amountField(
                    key: const Key('emi-total'),
                    controller: _total,
                    label: 'Total to repay',
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 120,
                        child: TextFormField(
                          key: const Key('emi-count'),
                          controller: _count,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'Instalments',
                            border: OutlineInputBorder(),
                          ),
                          onChanged: (_) => setState(() {}),
                          validator: (v) => _countValidator(v, min: 1),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _amountField(
                          key: const Key('emi-instalment'),
                          controller: _instalment,
                          label: 'Monthly instalment',
                          required: false,
                          helper:
                              _instalment.text.trim().isEmpty && preview != null
                              ? 'Empty: ${preview.format()} (split evenly)'
                              : null,
                          onChanged: (_) => setState(() {}),
                        ),
                      ),
                    ],
                  ),
                  _dateTile(
                    key: const Key('emi-first-due'),
                    icon: Icons.event_rounded,
                    label: 'First instalment due',
                    value: _firstDue,
                    onTap: () async {
                      final picked = await _pickDate(context, _firstDue);
                      if (picked != null) {
                        setState(() => _firstDue = picked);
                      }
                    },
                  ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: TextFormField(
                          key: const Key('emi-already-paid'),
                          controller: _alreadyPaid,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'Already paid',
                            helperText: 'Instalments paid before today',
                            border: OutlineInputBorder(),
                          ),
                          validator: (v) => _countValidator(v, min: 0),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextFormField(
                          key: const Key('emi-rate'),
                          controller: _rate,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          decoration: const InputDecoration(
                            labelText: 'Interest % a year',
                            helperText: 'Optional, for reference',
                            suffixText: '%',
                            border: OutlineInputBorder(),
                          ),
                          validator: (v) {
                            final text = (v ?? '').trim();
                            if (text.isEmpty) {
                              return null;
                            }
                            final m = Money.tryParse(text);
                            return m == null ||
                                    m.isNegative ||
                                    m.amountMinorUnits > 10000
                                ? '0–100'
                                : null;
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    key: const Key('emi-records'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Record each instalment as an expense'),
                    subtitle: Text(
                      _onCard
                          ? 'On: each instalment is a card expense (use this '
                                'when the full purchase was not recorded). '
                                'Off: you already recorded the full purchase; '
                                'instalments are only counted.'
                          : 'On: each instalment is an expense from the '
                                'paying account. Off: instalments are only '
                                'counted.',
                    ),
                    value: _records,
                    onChanged: (v) => setState(() => _records = v),
                  ),
                  if (_records) ...[
                    const SizedBox(height: 8),
                    _dropdown<String>(
                      key: const Key('emi-category'),
                      label: 'Category',
                      value: _category,
                      items: {
                        for (final c in _categories) c.categoryId: c.name,
                      },
                      onChanged: (v) => setState(() => _category = v),
                    ),
                  ],
                  const SizedBox(height: 16),
                  _dropdown<int>(
                    label: 'Reminder',
                    value: _reminder ?? -1,
                    items: _reminderChoices,
                    onChanged: (v) => setState(
                      () => _reminder = v == null || v < 0 ? null : v,
                    ),
                  ),
                  const SizedBox(height: 24),
                  FilledButton.icon(
                    key: const Key('save-emi'),
                    onPressed: _saving || noPayer ? null : _save,
                    icon: const Icon(Icons.check_rounded),
                    label: const Text('Save'),
                  ),
                ],
              ),
            ),
    );
  }
}
