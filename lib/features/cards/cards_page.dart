import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_services.dart';
import '../../core/domain/credit_card.dart';
import '../../core/domain/money.dart';
import '../../core/utils/formatting.dart';
import '../../data/database/v2/app_database_v2.dart';
import '../../data/repositories/credit_card_repository.dart';
import '../common/ui.dart';
import 'card_forms.dart';

void _push(BuildContext context, Widget page) {
  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
}

Color statementStatusColor(BuildContext context, StatementPaymentStatus s) {
  final scheme = Theme.of(context).colorScheme;
  return switch (s) {
    StatementPaymentStatus.paid => Colors.green.shade700,
    StatementPaymentStatus.minimumPaid => Colors.orange.shade800,
    StatementPaymentStatus.due => scheme.primary,
    StatementPaymentStatus.overdue => scheme.error,
  };
}

class _StatusChip extends StatelessWidget {
  const _StatusChip(this.status);

  final StatementPaymentStatus status;

  @override
  Widget build(BuildContext context) {
    final color = statementStatusColor(context, status);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color),
      ),
      child: Text(
        statementStatusLabels[status]!,
        style: TextStyle(color: color, fontSize: 12),
      ),
    );
  }
}

/// Manage → Credit cards & EMI.
class CardsPage extends StatefulWidget {
  const CardsPage({super.key});

  @override
  State<CardsPage> createState() => _CardsPageState();
}

class _CardsData {
  const _CardsData(this.cards, this.emis, this.unlinked);

  final List<CardView> cards;
  final List<EmiView> emis;
  final List<Account> unlinked;
}

class _CardsPageState extends State<CardsPage> {
  AppServices? _services;
  Stream<_CardsData>? _data;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      final s = _services = AppScope.of(context);
      _data = s.cards.watch(
        () async => _CardsData(
          await s.cards.listCards(),
          await s.cards.listEmis(),
          await s.cards.accountsWithoutCard(),
        ),
      );
    }
  }

  Future<void> _add() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              key: const Key('add-card-option'),
              leading: const Icon(Icons.credit_card_rounded),
              title: const Text('Credit card'),
              onTap: () => Navigator.of(sheetContext).pop('card'),
            ),
            ListTile(
              key: const Key('add-emi-option'),
              leading: const Icon(Icons.event_repeat_rounded),
              title: const Text('EMI or loan'),
              onTap: () => Navigator.of(sheetContext).pop('emi'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || choice == null) {
      return;
    }
    _push(
      context,
      choice == 'card' ? const CardFormPage() : const EmiFormPage(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final today = DateTime.now();
    return Scaffold(
      appBar: AppBar(title: const Text('Credit cards & EMI')),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('add-card-or-emi'),
        onPressed: _add,
        icon: const Icon(Icons.add_rounded),
        label: const Text('Add'),
      ),
      body: StreamBuilder<_CardsData>(
        stream: _data,
        builder: (context, snapshot) {
          final data = snapshot.data;
          if (data == null) {
            return const Center(child: CircularProgressIndicator());
          }
          final theme = Theme.of(context);
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
            children: [
              for (final account in data.unlinked)
                Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    leading: const Icon(Icons.info_outline_rounded),
                    title: Text('Add card details for ${account.name}'),
                    subtitle: const Text(
                      'Statement and due days, limit and reminders',
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () =>
                        _push(context, CardFormPage(attachAccount: account)),
                  ),
                ),
              Text('Cards', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              if (data.cards.isEmpty)
                EmptyStateCard(
                  icon: Icons.credit_card_rounded,
                  title: 'No credit cards yet',
                  message:
                      'Add a card to track what you owe, your limit, '
                      'statements and due dates. Only the last 4 digits '
                      'are stored.',
                  actionLabel: 'Add card',
                  onAction: () => _push(context, const CardFormPage()),
                )
              else
                for (final view in data.cards)
                  CardSummaryTile(
                    view: view,
                    today: today,
                    onTap: () => _push(
                      context,
                      CardDetailPage(cardUuid: view.card.uuid),
                    ),
                  ),
              const SizedBox(height: 16),
              Text('EMIs and loans', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              if (data.emis.isEmpty)
                const Card(
                  child: ListTile(
                    leading: Icon(Icons.event_repeat_rounded),
                    title: Text('No EMIs'),
                    subtitle: Text(
                      'Track card EMIs and loan instalments with reminders.',
                    ),
                  ),
                )
              else
                for (final view in data.emis) EmiTile(view: view, today: today),
            ],
          );
        },
      ),
    );
  }
}

class CardSummaryTile extends StatelessWidget {
  const CardSummaryTile({
    super.key,
    required this.view,
    required this.today,
    this.onTap,
  });

  final CardView view;
  final DateTime today;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = view.statusOn(today);
    final utilisation = view.utilisation;
    final title = [
      view.account.name,
      if (view.masked.isNotEmpty) view.masked,
    ].join('  ');
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.credit_card_rounded),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (view.account.isArchived)
                    const Text('Archived')
                  else if (status != null)
                    _StatusChip(status),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                view.outstanding.isNegative
                    ? 'Credit balance ${(-view.outstanding).format()}'
                    : 'Owed ${view.outstanding.format()}',
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
              if (utilisation != null) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: (utilisation / 100).clamp(0, 1).toDouble(),
                  color: utilisation >= 80 ? theme.colorScheme.error : null,
                ),
                const SizedBox(height: 4),
                Text(
                  '$utilisation% of ${view.creditLimit!.format()} used • '
                  'available ${view.available!.format()}',
                  style: theme.textTheme.bodySmall,
                ),
              ],
              const SizedBox(height: 4),
              Text(
                'Next due ${formatDate(view.nextDueDate)}',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One EMI with its progress and actions.
class EmiTile extends StatelessWidget {
  const EmiTile({super.key, required this.view, required this.today});

  final EmiView view;
  final DateTime today;

  Future<void> _record(BuildContext context) async {
    final s = AppScope.of(context);
    Money? amount;
    if (view.schedule.recordsTransactions) {
      amount = await showDialog<Money>(
        context: context,
        builder: (_) => AmountDialog(
          title: 'Record instalment ${view.nextNumber} of ${view.plan.count}',
          message:
              'Recorded as an expense on '
              '${view.cardName ?? 'the paying account'}.',
          initial: view.nextAmount!,
        ),
      );
      if (amount == null) {
        return;
      }
    }
    try {
      await s.cards.payInstalment(view.schedule.uuid, amount: amount);
      unawaited(s.sync.requestSync());
      unawaited(s.runRecurring());
      if (context.mounted) {
        showMessage(context, '${view.schedule.title} instalment recorded.');
      }
    } catch (error) {
      if (context.mounted) {
        showMessage(context, friendlyError(error));
      }
    }
  }

  Future<void> _delete(BuildContext context) async {
    final s = AppScope.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete EMI?'),
        content: Text(
          'Delete "${view.schedule.title}"? Instalments already recorded '
          'stay as expenses.',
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
      await s.cards.deleteEmi(view.schedule.uuid);
      unawaited(s.runRecurring());
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = view.schedule;
    final nextDue = view.nextDue;
    final overdue =
        nextDue != null &&
        nextDue.isBefore(DateTime(today.year, today.month, today.day));
    final paid = view.paidCount.clamp(0, view.plan.count);
    final details = [
      '$paid of ${view.plan.count} paid',
      if (view.isComplete)
        'completed'
      else
        '${view.nextAmount!.format()} due ${formatDate(nextDue!)}',
      if (!s.isActive) 'paused',
    ].join(' • ');
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 4, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    s.title,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  key: Key('emi-menu-${s.uuid}'),
                  onSelected: (value) async {
                    final services = AppScope.of(context);
                    switch (value) {
                      case 'record':
                        await _record(context);
                      case 'edit':
                        _push(context, EmiFormPage(emiUuid: s.uuid));
                      case 'pause':
                        await services.cards.setEmiActive(s.uuid, !s.isActive);
                        unawaited(services.runRecurring());
                      case 'delete':
                        await _delete(context);
                    }
                  },
                  itemBuilder: (_) => [
                    if (!view.isComplete && s.isActive)
                      const PopupMenuItem(
                        value: 'record',
                        child: Text('Record instalment'),
                      ),
                    const PopupMenuItem(value: 'edit', child: Text('Edit')),
                    PopupMenuItem(
                      value: 'pause',
                      child: Text(s.isActive ? 'Pause' : 'Resume'),
                    ),
                    const PopupMenuItem(value: 'delete', child: Text('Delete')),
                  ],
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LinearProgressIndicator(value: paid / view.plan.count),
                  const SizedBox(height: 6),
                  Text(
                    details,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: overdue ? theme.colorScheme.error : null,
                    ),
                  ),
                  Text(
                    [
                      view.cardName == null ? 'Loan' : 'On ${view.cardName}',
                      'remaining ${view.remaining.format()}',
                      if (s.interestRateBasisPoints != null)
                        '${(s.interestRateBasisPoints! / 100).toStringAsFixed(2)}% a year',
                      if (!s.recordsTransactions) 'tracking only',
                    ].join(' • '),
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Asks for an amount, pre-filled with [initial].
class AmountDialog extends StatefulWidget {
  const AmountDialog({
    super.key,
    required this.title,
    required this.initial,
    this.message,
  });

  final String title;
  final String? message;
  final Money initial;

  @override
  State<AmountDialog> createState() => _AmountDialogState();
}

class _AmountDialogState extends State<AmountDialog> {
  late final _controller = TextEditingController(
    text: widget.initial.toDecimalString(),
  );
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final amount = Money.tryParse(_controller.text);
    if (amount == null || !amount.isPositive) {
      setState(() => _error = 'Enter an amount (up to 2 decimals)');
      return;
    }
    Navigator.of(context).pop(amount);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.message != null) ...[
            Text(widget.message!),
            const SizedBox(height: 12),
          ],
          TextField(
            key: const Key('amount-dialog-field'),
            controller: _controller,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              labelText: 'Amount',
              prefixText: '₹ ',
              errorText: _error,
              border: const OutlineInputBorder(),
            ),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('amount-dialog-ok'),
          onPressed: _submit,
          child: const Text('Record'),
        ),
      ],
    );
  }
}

/// One card: balance, statements and EMIs.
class CardDetailPage extends StatefulWidget {
  const CardDetailPage({super.key, required this.cardUuid});

  final String cardUuid;

  @override
  State<CardDetailPage> createState() => _CardDetailPageState();
}

class _CardDetail {
  const _CardDetail(this.card, this.statements, this.emis);

  final CardView? card;
  final List<StatementView> statements;
  final List<EmiView> emis;
}

class _CardDetailPageState extends State<CardDetailPage> {
  AppServices? _services;
  Stream<_CardDetail>? _data;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      final s = _services = AppScope.of(context);
      _data = s.cards.watch(() async {
        final card = await s.cards.cardView(widget.cardUuid);
        if (card == null) {
          return const _CardDetail(null, [], []);
        }
        return _CardDetail(
          card,
          await s.cards.statements(widget.cardUuid),
          await s.cards.listEmis(cardUuid: widget.cardUuid),
        );
      });
    }
  }

  Future<void> _payBill(CardView card, StatementView? latest) async {
    final s = _services!;
    final accounts = (await s.accounts.listAccounts(includeArchived: false))
        .where((a) => !isLiabilityKind(a.kind))
        .toList();
    if (!mounted) {
      return;
    }
    if (accounts.isEmpty) {
      showMessage(context, 'Add a bank or cash account to pay from.');
      return;
    }
    final result = await showDialog<_Payment>(
      context: context,
      builder: (_) =>
          _PayBillDialog(card: card, latest: latest, accounts: accounts),
    );
    if (result == null) {
      return;
    }
    try {
      await s.cards.payBill(
        widget.cardUuid,
        fromAccountUuid: result.fromAccountUuid,
        amount: result.amount,
      );
      unawaited(s.sync.requestSync());
      unawaited(s.runRecurring());
      if (mounted) {
        showMessage(context, 'Payment of ${result.amount.format()} recorded.');
      }
    } catch (error) {
      if (mounted) {
        showMessage(context, friendlyError(error));
      }
    }
  }

  Future<void> _archive(CardView card) async {
    final s = _services!;
    if (card.account.isArchived) {
      await s.cards.restoreCard(widget.cardUuid);
      unawaited(s.runRecurring());
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Archive card?'),
        content: const Text(
          'The card and its account are hidden from pickers. History, '
          'balances and statements are kept, and you can restore it.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Archive'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await s.cards.archiveCard(widget.cardUuid);
      unawaited(s.runRecurring());
    }
  }

  Future<void> _statementAction(String action, StatementView view) async {
    final s = _services!;
    try {
      switch (action) {
        case 'edit':
          _push(
            context,
            StatementFormPage(
              cardUuid: widget.cardUuid,
              statementUuid: view.statement.uuid,
            ),
          );
        case 'reconcile':
          final result = await s.cards.reconcile(view.statement.uuid);
          if (mounted) {
            showMessage(
              context,
              result.statement.reconciliationStatus == 'reconciled'
                  ? 'Statement matches the app. Marked reconciled.'
                  : 'Statement and app differ by '
                        '${result.difference.format()}. Check for missing '
                        'or extra transactions.',
            );
          }
        case 'delete':
          await s.cards.deleteStatement(view.statement.uuid);
      }
      unawaited(s.runRecurring());
    } catch (error) {
      if (mounted) {
        showMessage(context, friendlyError(error));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final today = DateTime.now();
    return StreamBuilder<_CardDetail>(
      stream: _data,
      builder: (context, snapshot) {
        final data = snapshot.data;
        final card = data?.card;
        return Scaffold(
          appBar: AppBar(
            title: Text(card?.account.name ?? 'Card'),
            actions: [
              if (card != null)
                PopupMenuButton<String>(
                  key: const Key('card-menu'),
                  onSelected: (value) {
                    switch (value) {
                      case 'edit':
                        _push(context, CardFormPage(cardUuid: widget.cardUuid));
                      case 'archive':
                        unawaited(_archive(card));
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(
                      value: 'edit',
                      child: Text('Edit card'),
                    ),
                    PopupMenuItem(
                      value: 'archive',
                      child: Text(
                        card.account.isArchived
                            ? 'Restore card'
                            : 'Archive card',
                      ),
                    ),
                  ],
                ),
            ],
          ),
          body: data == null
              ? const Center(child: CircularProgressIndicator())
              : card == null
              ? const Center(child: Text('This card no longer exists.'))
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
                  children: [
                    CardSummaryTile(view: card, today: today),
                    if (!card.account.isArchived)
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton.icon(
                              key: const Key('pay-card-bill'),
                              onPressed: () =>
                                  _payBill(card, data.statements.firstOrNull),
                              icon: const Icon(Icons.payments_rounded),
                              label: const Text('Pay bill'),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: OutlinedButton.icon(
                              key: const Key('add-statement'),
                              onPressed: () => _push(
                                context,
                                StatementFormPage(cardUuid: widget.cardUuid),
                              ),
                              icon: const Icon(Icons.receipt_long_rounded),
                              label: const Text('Add statement'),
                            ),
                          ),
                        ],
                      ),
                    const SizedBox(height: 16),
                    Text(
                      'Statements',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    if (data.statements.isEmpty)
                      const Card(
                        child: ListTile(
                          leading: Icon(Icons.receipt_long_rounded),
                          title: Text('No statements yet'),
                          subtitle: Text(
                            'Add the total and minimum due from your card '
                            'statement to track payment and check it '
                            'against the app.',
                          ),
                        ),
                      )
                    else
                      for (final view in data.statements)
                        _StatementTile(
                          view: view,
                          today: today,
                          onAction: (action) => _statementAction(action, view),
                        ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'EMIs on this card',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                        ),
                        TextButton.icon(
                          key: const Key('add-card-emi'),
                          onPressed: () => _push(
                            context,
                            EmiFormPage(cardUuid: widget.cardUuid),
                          ),
                          icon: const Icon(Icons.add_rounded),
                          label: const Text('Add EMI'),
                        ),
                      ],
                    ),
                    for (final view in data.emis)
                      EmiTile(view: view, today: today),
                  ],
                ),
        );
      },
    );
  }
}

class _StatementTile extends StatelessWidget {
  const _StatementTile({
    required this.view,
    required this.today,
    required this.onAction,
  });

  final StatementView view;
  final DateTime today;
  final ValueChanged<String> onAction;

  @override
  Widget build(BuildContext context) {
    final st = view.statement;
    final reconciled = st.reconciliationStatus == 'reconciled';
    final lines = [
      'Total ${view.totalDue.format()} • minimum '
          '${formatMinor(st.minimumDueMinorUnits)} • due '
          '${formatDate(st.dueDate)}',
      'Paid ${view.paid.format()}'
          '${view.remaining.isPositive ? ' • left ${view.remaining.format()}' : ''}',
      if (reconciled)
        'Reconciled with the app'
      else if (st.reconciliationStatus == 'discrepancy')
        st.reconciliationNote ?? 'Does not match the app',
    ];
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        title: Row(
          children: [
            Expanded(
              child: Text(
                '${formatDate(st.periodStart)} – ${formatDate(st.periodEnd)}',
              ),
            ),
            _StatusChip(view.statusOn(today)),
          ],
        ),
        subtitle: Text(lines.join('\n')),
        isThreeLine: true,
        trailing: PopupMenuButton<String>(
          key: Key('statement-menu-${st.uuid}'),
          onSelected: onAction,
          itemBuilder: (_) => [
            if (!reconciled) ...[
              const PopupMenuItem(
                value: 'reconcile',
                child: Text('Check against app'),
              ),
              const PopupMenuItem(value: 'edit', child: Text('Edit')),
              const PopupMenuItem(value: 'delete', child: Text('Delete')),
            ] else
              const PopupMenuItem(
                enabled: false,
                value: 'none',
                child: Text('Reconciled statements are locked'),
              ),
          ],
        ),
      ),
    );
  }
}

class _Payment {
  const _Payment(this.fromAccountUuid, this.amount);

  final String fromAccountUuid;
  final Money amount;
}

class _PayBillDialog extends StatefulWidget {
  const _PayBillDialog({
    required this.card,
    required this.latest,
    required this.accounts,
  });

  final CardView card;
  final StatementView? latest;
  final List<Account> accounts;

  @override
  State<_PayBillDialog> createState() => _PayBillDialogState();
}

class _PayBillDialogState extends State<_PayBillDialog> {
  late String _from = widget.accounts.first.uuid;
  final _amount = TextEditingController();
  String? _error;

  Map<String, Money> get _choices {
    final latest = widget.latest;
    final outstanding = widget.card.outstanding;
    return {
      if (latest != null && latest.remaining.isPositive)
        'Statement balance': latest.remaining,
      if (latest != null &&
          latest.statement.minimumDueMinorUnits > latest.paid.amountMinorUnits)
        'Minimum due': Money(
          latest.statement.minimumDueMinorUnits - latest.paid.amountMinorUnits,
          'INR',
        ),
      if (outstanding.isPositive) 'Full outstanding': outstanding,
    };
  }

  @override
  void initState() {
    super.initState();
    final first = _choices.values.firstOrNull;
    if (first != null) {
      _amount.text = first.toDecimalString();
    }
  }

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  void _submit() {
    final amount = Money.tryParse(_amount.text);
    if (amount == null || !amount.isPositive) {
      setState(() => _error = 'Enter an amount (up to 2 decimals)');
      return;
    }
    Navigator.of(context).pop(_Payment(_from, amount));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Pay card bill'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DropdownButtonFormField<String>(
              initialValue: _from,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Pay from',
                border: OutlineInputBorder(),
              ),
              items: [
                for (final a in widget.accounts)
                  DropdownMenuItem(value: a.uuid, child: Text(a.name)),
              ],
              onChanged: (v) => setState(() => _from = v ?? _from),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              children: [
                for (final e in _choices.entries)
                  ActionChip(
                    label: Text('${e.key} ${e.value.format()}'),
                    onPressed: () => setState(
                      () => _amount.text = e.value.toDecimalString(),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('pay-bill-amount'),
              controller: _amount,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                labelText: 'Amount',
                prefixText: '₹ ',
                errorText: _error,
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('pay-bill-confirm'),
          onPressed: _submit,
          child: const Text('Pay'),
        ),
      ],
    );
  }
}
