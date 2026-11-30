import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_services.dart';
import '../../core/domain/money.dart';
import '../../core/domain/recurrence.dart';
import '../../core/utils/formatting.dart';
import '../../data/database/v2/app_database_v2.dart';
import '../../data/repositories/quick_entry_service.dart';
import '../../data/repositories/recurring_repository.dart';
import '../common/ui.dart';

/// Automate → Recurring transactions.
class RecurringRulesPage extends StatefulWidget {
  const RecurringRulesPage({super.key});

  @override
  State<RecurringRulesPage> createState() => _RecurringRulesPageState();
}

class _RecurringRulesPageState extends State<RecurringRulesPage> {
  AppServices? _services;
  Stream<List<RecurringRule>>? _rules;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      _services = AppScope.of(context);
      _rules = _services!.recurring.watchRules();
    }
  }

  void _open([String? uuid]) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => RecurringRuleFormPage(ruleUuid: uuid),
    ),
  );

  Future<void> _delete(RecurringRule rule) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete recurring item?'),
        content: Text(
          'Delete "${rule.title}" and its upcoming dates? Transactions '
          'already recorded from it are kept.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _services!.recurring.deleteRule(rule.uuid);
      unawaited(_services!.runRecurring());
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Recurring transactions')),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('add-recurring'),
        onPressed: _open,
        icon: const Icon(Icons.add_rounded),
        label: const Text('New recurring'),
      ),
      body: StreamBuilder<List<RecurringRule>>(
        stream: _rules,
        builder: (context, snapshot) {
          final rules = snapshot.data;
          if (rules == null) {
            return const Center(child: CircularProgressIndicator());
          }
          if (rules.isEmpty) {
            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                EmptyStateCard(
                  icon: Icons.autorenew_rounded,
                  title: 'Nothing recurring yet',
                  message:
                      'Add rent, salary, subscriptions or EMIs once. They '
                      'show up as upcoming bills, with a reminder if you '
                      'want one.',
                  actionLabel: 'Add recurring item',
                  onAction: _open,
                ),
              ],
            );
          }
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
            children: [
              for (final rule in rules)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: CircleAvatar(
                      child: Icon(switch (rule.kind) {
                        'income' => Icons.arrow_downward_rounded,
                        'transfer' => Icons.swap_horiz_rounded,
                        _ => Icons.receipt_long_rounded,
                      }),
                    ),
                    title: Text(
                      rule.title,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: FutureBuilder<DateTime?>(
                      future: _services!.recurring.nextDue(rule.uuid),
                      builder: (context, next) => Text(
                        [
                          formatMinor(rule.amountMinorUnits),
                          describeRecurrence(
                            start: rule.startDate,
                            frequency: rule.frequency,
                            interval: rule.interval,
                          ),
                          if (!rule.isActive)
                            'Paused'
                          else if (next.data != null)
                            'next ${formatDate(next.data!)}',
                          if (rule.autoPost) 'records automatically',
                        ].join(' • '),
                      ),
                    ),
                    trailing: PopupMenuButton<String>(
                      onSelected: (value) async {
                        switch (value) {
                          case 'pause':
                            await _services!.recurring.setActive(
                              rule.uuid,
                              !rule.isActive,
                            );
                            unawaited(_services!.runRecurring());
                          case 'delete':
                            await _delete(rule);
                        }
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: 'pause',
                          child: Text(rule.isActive ? 'Pause' : 'Resume'),
                        ),
                        const PopupMenuItem(
                          value: 'delete',
                          child: Text('Delete'),
                        ),
                      ],
                    ),
                    onTap: () => _open(rule.uuid),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class RecurringRuleFormPage extends StatefulWidget {
  const RecurringRuleFormPage({super.key, this.ruleUuid});

  final String? ruleUuid;

  @override
  State<RecurringRuleFormPage> createState() => _RecurringRuleFormPageState();
}

class _RecurringRuleFormPageState extends State<RecurringRuleFormPage> {
  final _formKey = GlobalKey<FormState>();
  final _title = TextEditingController();
  final _amount = TextEditingController();
  final _interval = TextEditingController(text: '1');
  EntryKind _kind = EntryKind.expense;
  String? _account;
  String? _from;
  String? _to;
  String? _category;
  String _channel = 'UPI';
  String _frequency = 'monthly';
  DateTime _start = DateTime.now();
  DateTime? _end;
  bool _autoPost = false;
  int? _reminder = 1;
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
    _accounts = await s.accounts.listAccounts(includeArchived: false);
    _categories = await s.categories.listCategories(includeArchived: false);
    _account = _accounts.firstOrNull?.uuid;
    _from = _accounts.where((a) => !isLiabilityKind(a.kind)).firstOrNull?.uuid;
    _to = _accounts.where((a) => a.uuid != _from).firstOrNull?.uuid;
    final uuid = widget.ruleUuid;
    if (uuid != null) {
      final rule = await s.recurring.ruleByUuid(uuid);
      if (rule != null) {
        _title.text = rule.title;
        _amount.text = Money(rule.amountMinorUnits, 'INR').toDecimalString();
        _interval.text = '${rule.interval}';
        _kind = EntryKind.values.byName(rule.kind);
        _account = rule.accountId ?? _account;
        _from = rule.sourceAccountId ?? _from;
        _to = rule.destinationAccountId ?? _to;
        _category = rule.categoryId;
        _channel = rule.paymentChannel;
        _frequency = rule.frequency;
        _start = rule.startDate;
        _end = rule.endDate;
        _autoPost = rule.autoPost;
        _reminder = rule.reminderDaysBefore;
      }
    }
    _fixCategory();
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  void _fixCategory() {
    final side = _kind == EntryKind.income ? 'income' : 'expense';
    final choices = categoriesForSide(_categories, side);
    if (!choices.any((c) => c.categoryId == _category)) {
      _category = choices.firstOrNull?.categoryId;
    }
  }

  @override
  void dispose() {
    _title.dispose();
    _amount.dispose();
    _interval.dispose();
    super.dispose();
  }

  Future<void> _pick({required bool start}) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: start ? _start : (_end ?? _start),
      firstDate: DateTime(2000),
      lastDate: DateTime(DateTime.now().year + 10),
    );
    if (picked != null) {
      setState(() => start ? _start = picked : _end = picked);
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }
    setState(() => _saving = true);
    try {
      await _services!.recurring.saveRule(
        RecurringRuleDraft(
          title: _title.text,
          kind: _kind,
          amount: Money.parse(_amount.text),
          frequency: _frequency,
          interval: int.parse(_interval.text.trim()),
          startDate: _start,
          endDate: _end,
          accountUuid: _account,
          fromAccountUuid: _from,
          toAccountUuid: _to,
          categoryId: _category,
          paymentChannel: _channel,
          autoPost: _autoPost,
          reminderDaysBefore: _reminder,
        ),
        uuid: widget.ruleUuid,
      );
      unawaited(_services!.runRecurring());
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

  Widget _dropdown<T>({
    Key? key,
    required String label,
    required T? value,
    required Map<T, String> items,
    required ValueChanged<T?> onChanged,
  }) {
    return DropdownButtonFormField<T>(
      key: key,
      initialValue: items.containsKey(value) ? value : null,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
      ),
      items: [
        for (final e in items.entries)
          DropdownMenuItem(value: e.key, child: Text(e.value)),
      ],
      onChanged: onChanged,
    );
  }

  @override
  Widget build(BuildContext context) {
    final accountNames = {for (final a in _accounts) a.uuid: a.name};
    final side = _kind == EntryKind.income ? 'income' : 'expense';
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.ruleUuid == null
              ? 'New recurring item'
              : 'Edit recurring item',
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _accounts.isEmpty
          ? const Padding(
              padding: EdgeInsets.all(16),
              child: EmptyStateCard(
                icon: Icons.account_balance_rounded,
                title: 'Add an account first',
                message: 'Recurring items are paid from or into an account.',
              ),
            )
          : Form(
              key: _formKey,
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  SegmentedButton<EntryKind>(
                    segments: const [
                      ButtonSegment(
                        value: EntryKind.expense,
                        label: Text('Expense'),
                      ),
                      ButtonSegment(
                        value: EntryKind.income,
                        label: Text('Income'),
                      ),
                      ButtonSegment(
                        value: EntryKind.transfer,
                        label: Text('Transfer'),
                      ),
                    ],
                    selected: {_kind},
                    onSelectionChanged: (s) => setState(() {
                      _kind = s.first;
                      _fixCategory();
                    }),
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    key: const Key('recurring-title'),
                    controller: _title,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: const InputDecoration(
                      labelText: 'Name',
                      hintText: 'e.g. Rent, Netflix, Salary',
                      border: OutlineInputBorder(),
                    ),
                    validator: (v) =>
                        (v ?? '').trim().isEmpty ? 'Enter a name' : null,
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    key: const Key('recurring-amount'),
                    controller: _amount,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'Expected amount',
                      helperText: 'You can change it each time you pay',
                      prefixText: '₹ ',
                      border: OutlineInputBorder(),
                    ),
                    validator: (v) {
                      final m = Money.tryParse(v ?? '');
                      return m == null || !m.isPositive
                          ? 'Enter an amount (up to 2 decimals)'
                          : null;
                    },
                  ),
                  const SizedBox(height: 16),
                  if (_kind == EntryKind.transfer) ...[
                    _dropdown<String>(
                      label: 'From account',
                      value: _from,
                      items: {
                        for (final a in _accounts)
                          if (!isLiabilityKind(a.kind)) a.uuid: a.name,
                      },
                      onChanged: (v) => setState(() => _from = v),
                    ),
                    const SizedBox(height: 16),
                    _dropdown<String>(
                      label: 'To account',
                      value: _to,
                      items: accountNames,
                      onChanged: (v) => setState(() => _to = v),
                    ),
                  ] else ...[
                    _dropdown<String>(
                      label: 'Account',
                      value: _account,
                      items: accountNames,
                      onChanged: (v) => setState(() => _account = v),
                    ),
                    const SizedBox(height: 16),
                    _dropdown<String>(
                      label: 'Category',
                      value: _category,
                      items: {
                        for (final c in categoriesForSide(_categories, side))
                          c.categoryId: c.name,
                      },
                      onChanged: (v) => setState(() => _category = v),
                    ),
                  ],
                  const SizedBox(height: 16),
                  _dropdown<String>(
                    label: 'Payment method',
                    value: _channel,
                    items: {for (final p in paymentMethodChoices) p: p},
                    onChanged: (v) => setState(() => _channel = v ?? 'UPI'),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      SizedBox(
                        width: 90,
                        child: TextFormField(
                          key: const Key('recurring-interval'),
                          controller: _interval,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'Every',
                            border: OutlineInputBorder(),
                          ),
                          onChanged: (_) => setState(() {}),
                          validator: (v) {
                            final n = int.tryParse((v ?? '').trim());
                            return n == null || n < 1 || n > 365
                                ? '1–365'
                                : null;
                          },
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _dropdown<String>(
                          key: const Key('recurring-frequency'),
                          label: 'Repeats',
                          value: _frequency,
                          items: const {
                            'daily': 'Day(s)',
                            'weekly': 'Week(s)',
                            'monthly': 'Month(s)',
                            'yearly': 'Year(s)',
                          },
                          onChanged: (v) =>
                              setState(() => _frequency = v ?? 'monthly'),
                        ),
                      ),
                    ],
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.event_rounded),
                    title: const Text('First due date'),
                    subtitle: Text(
                      '${formatDate(_start)} • '
                      '${describeRecurrence(start: _start, frequency: _frequency, interval: int.tryParse(_interval.text) ?? 1)}',
                    ),
                    onTap: () => _pick(start: true),
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.event_busy_rounded),
                    title: const Text('Ends'),
                    subtitle: Text(_end == null ? 'Never' : formatDate(_end!)),
                    trailing: _end == null
                        ? null
                        : IconButton(
                            tooltip: 'Never ends',
                            icon: const Icon(Icons.clear_rounded),
                            onPressed: () => setState(() => _end = null),
                          ),
                    onTap: () => _pick(start: false),
                  ),
                  _dropdown<int>(
                    label: 'Reminder',
                    value: _reminder ?? -1,
                    items: const {
                      -1: 'No reminder',
                      0: 'On the due day',
                      1: '1 day before',
                      2: '2 days before',
                      3: '3 days before',
                      7: '1 week before',
                    },
                    onChanged: (v) => setState(
                      () => _reminder = v == null || v < 0 ? null : v,
                    ),
                  ),
                  SwitchListTile(
                    key: const Key('recurring-autopost'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Record automatically'),
                    subtitle: const Text(
                      'Off: each date waits for you to Pay or Skip it. '
                      'On: it is recorded on the due date with the expected '
                      'amount.',
                    ),
                    value: _autoPost,
                    onChanged: (v) => setState(() => _autoPost = v),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    key: const Key('save-recurring'),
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

/// Automate → Upcoming bills: overdue and next 30 days, Pay or Skip.
class UpcomingBillsPage extends StatefulWidget {
  const UpcomingBillsPage({super.key});

  @override
  State<UpcomingBillsPage> createState() => _UpcomingBillsPageState();
}

class _UpcomingBillsPageState extends State<UpcomingBillsPage> {
  AppServices? _services;
  Stream<List<OccurrenceView>>? _items;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      _services = AppScope.of(context);
      _items = _services!.recurring.watchUpcoming();
      unawaited(_services!.runRecurring());
    }
  }

  Future<void> _pay(OccurrenceView view) async {
    final amount = await showDialog<Money>(
      context: context,
      builder: (_) => _PayDialog(view: view),
    );
    if (amount == null || !mounted) {
      return;
    }
    try {
      await _services!.recurring.pay(view.occurrence.uuid, amount: amount);
      unawaited(_services!.sync.requestSync());
      unawaited(_services!.runRecurring());
      if (mounted) {
        showMessage(context, '${view.rule.title} recorded.');
      }
    } catch (error) {
      if (mounted) {
        showMessage(context, friendlyError(error));
      }
    }
  }

  Future<void> _skip(OccurrenceView view) async {
    await _services!.recurring.skip(view.occurrence.uuid);
    unawaited(_services!.runRecurring());
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Upcoming bills')),
      body: StreamBuilder<List<OccurrenceView>>(
        stream: _items,
        builder: (context, snapshot) {
          final items = snapshot.data;
          if (items == null) {
            return const Center(child: CircularProgressIndicator());
          }
          if (items.isEmpty) {
            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                EmptyStateCard(
                  icon: Icons.event_available_rounded,
                  title: 'Nothing due in the next 30 days',
                  message: 'Recurring items appear here before they are due.',
                  actionLabel: 'Manage recurring items',
                  onAction: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const RecurringRulesPage(),
                    ),
                  ),
                ),
              ],
            );
          }
          final today = DateTime.now();
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              for (final view in items)
                OccurrenceTile(
                  view: view,
                  overdue: view.isOverdue(today),
                  onPay: () => _pay(view),
                  onSkip: () => _skip(view),
                ),
            ],
          );
        },
      ),
    );
  }
}

class OccurrenceTile extends StatelessWidget {
  const OccurrenceTile({
    super.key,
    required this.view,
    required this.overdue,
    this.onPay,
    this.onSkip,
  });

  final OccurrenceView view;
  final bool overdue;
  final VoidCallback? onPay;
  final VoidCallback? onSkip;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final due = view.occurrence.dueDate;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  overdue ? Icons.error_outline_rounded : Icons.event_rounded,
                  color: overdue ? theme.colorScheme.error : null,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    view.rule.title,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                Text(
                  formatMinor(view.occurrence.amountMinorUnits),
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(left: 32, top: 2),
              child: Text(
                overdue
                    ? 'Overdue • was due ${formatDate(due)}'
                    : 'Due ${formatDate(due)}',
              ),
            ),
            if (onPay != null)
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(onPressed: onSkip, child: const Text('Skip')),
                  FilledButton.tonal(
                    key: ValueKey('pay-${view.occurrence.uuid}'),
                    onPressed: onPay,
                    child: Text(
                      view.rule.kind == 'income' ? 'Received' : 'Pay',
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _PayDialog extends StatefulWidget {
  const _PayDialog({required this.view});

  final OccurrenceView view;

  @override
  State<_PayDialog> createState() => _PayDialogState();
}

class _PayDialogState extends State<_PayDialog> {
  late final _controller = TextEditingController(
    text: Money(
      widget.view.occurrence.amountMinorUnits,
      'INR',
    ).toDecimalString(),
  );
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Record ${widget.view.rule.title}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            key: const Key('pay-amount'),
            controller: _controller,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              labelText: 'Amount',
              prefixText: '₹ ',
              errorText: _error,
            ),
          ),
          const SizedBox(height: 8),
          const Text('It is saved as a normal transaction.'),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('pay-confirm'),
          onPressed: () {
            final money = Money.tryParse(_controller.text);
            if (money == null || !money.isPositive) {
              setState(() => _error = 'Enter a valid amount');
              return;
            }
            Navigator.of(context).pop(money);
          },
          child: const Text('Save'),
        ),
      ],
    );
  }
}

/// Automate → Reminders: permission, scheduled reminders, test message.
class RemindersPage extends StatefulWidget {
  const RemindersPage({super.key});

  @override
  State<RemindersPage> createState() => _RemindersPageState();
}

class _RemindersPageState extends State<RemindersPage> {
  AppServices? _services;
  bool? _enabled;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      _services = AppScope.of(context);
      unawaited(_refresh());
    }
  }

  Future<void> _refresh() async {
    final enabled = await _services!.reminders.areEnabled();
    if (mounted) {
      setState(() => _enabled = enabled);
    }
  }

  @override
  Widget build(BuildContext context) {
    final services = _services!;
    return Scaffold(
      appBar: AppBar(title: const Text('Reminders')),
      body: FutureBuilder(
        future: services.recurring.reminders(),
        builder: (context, snapshot) {
          final reminders = snapshot.data ?? const [];
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Card(
                child: ListTile(
                  leading: Icon(
                    _enabled == true
                        ? Icons.notifications_active_rounded
                        : Icons.notifications_off_outlined,
                  ),
                  title: Text(
                    _enabled == true
                        ? 'Phone notifications are on'
                        : 'Phone notifications are off',
                  ),
                  subtitle: const Text(
                    'Reminders show only the item name, never amounts.',
                  ),
                  trailing: _enabled == true
                      ? null
                      : FilledButton(
                          key: const Key('allow-notifications'),
                          onPressed: () async {
                            await services.reminders.requestPermission();
                            await services.runRecurring();
                            await _refresh();
                          },
                          child: const Text('Allow'),
                        ),
                ),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () => services.reminders.showNow(
                  id: 1,
                  title: 'Test reminder',
                  body: 'Reminders from Expense Tracker look like this.',
                ),
                icon: const Icon(Icons.notifications_rounded),
                label: const Text('Send a test notification'),
              ),
              const SizedBox(height: 16),
              Text('Scheduled', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              if (reminders.isEmpty)
                const EmptyStateCard(
                  icon: Icons.alarm_off_rounded,
                  title: 'No reminders scheduled',
                  message:
                      'Turn on a reminder on a recurring item to be told '
                      'before it is due.',
                )
              else
                for (final r in reminders)
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: const Icon(Icons.alarm_rounded),
                      title: Text(r.title),
                      subtitle: Text(
                        '${formatDate(r.at)} at '
                        '${r.at.hour.toString().padLeft(2, '0')}:'
                        '${r.at.minute.toString().padLeft(2, '0')}',
                      ),
                    ),
                  ),
            ],
          );
        },
      ),
    );
  }
}
