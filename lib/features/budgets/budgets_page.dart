import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_services.dart';
import '../../core/categories/category.dart';
import '../../core/utils/formatting.dart';
import '../../data/database/v2/app_database_v2.dart';
import '../../data/repositories/budget_repository.dart';
import '../common/ui.dart';
import 'budget_form_page.dart';
import 'budget_widgets.dart';

/// Manage → Budgets: every budget with its progress this period.
class BudgetsPage extends StatefulWidget {
  const BudgetsPage({super.key});

  @override
  State<BudgetsPage> createState() => _BudgetsPageState();
}

class _BudgetsPageState extends State<BudgetsPage> {
  AppServices? _services;
  Stream<List<BudgetStatus>>? _statuses;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      final services = _services = AppScope.of(context);
      _statuses = services.budgets.watch(() async {
        final now = DateTime.now();
        return [
          for (final b in await services.budgets.listBudgets())
            await services.budgets.statusFor(b, date: now),
        ];
      });
    }
  }

  void _open(Widget page) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Budgets')),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('add-budget'),
        onPressed: () => _open(const BudgetFormPage()),
        icon: const Icon(Icons.add_rounded),
        label: const Text('New budget'),
      ),
      body: StreamBuilder<List<BudgetStatus>>(
        stream: _statuses,
        builder: (context, snapshot) {
          final statuses = snapshot.data;
          if (statuses == null) {
            return const Center(child: CircularProgressIndicator());
          }
          if (statuses.isEmpty) {
            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                EmptyStateCard(
                  icon: Icons.pie_chart_rounded,
                  title: 'Plan your spending',
                  message:
                      'Set a monthly limit overall or per category. You will '
                      'see how much is safe to spend each day and get an '
                      'alert at 80% and 100%.',
                  actionLabel: 'Create a budget',
                  onAction: () => _open(const BudgetFormPage()),
                ),
              ],
            );
          }
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
            children: [
              for (final status in statuses)
                Card(
                  margin: const EdgeInsets.only(bottom: 12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () =>
                        _open(BudgetDetailPage(budgetUuid: status.budget.uuid)),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: _BudgetSummary(status: status),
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

String periodLabel(Budget budget, BudgetStatus status) {
  final period = status.period;
  if (period == null) {
    return budget.periodKind == 'monthly'
        ? 'Starts ${formatMonth(budget.startDate)}'
        : 'Not running today';
  }
  if (budget.periodKind == 'monthly') {
    return formatMonth(period.start);
  }
  final last = period.endExclusive.subtract(const Duration(days: 1));
  return '${formatDate(period.start)} – ${formatDate(last)}';
}

class _BudgetSummary extends StatelessWidget {
  const _BudgetSummary({required this.status});

  final BudgetStatus status;

  @override
  Widget build(BuildContext context) {
    final budget = status.budget;
    final worst = [
      ...status.lines,
    ]..sort((a, b) => b.progress.percentUsed.compareTo(a.progress.percentUsed));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                budget.name,
                style: Theme.of(context).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.bold),
              ),
            ),
            if (!budget.isActive) const Chip(label: Text('Paused')),
          ],
        ),
        Text(periodLabel(budget, status)),
        const SizedBox(height: 12),
        if (status.period == null)
          const Text('No spending is measured outside the budget period.')
        else ...[
          if (status.overall != null)
            BudgetProgressBar(title: 'Overall', progress: status.overall!),
          for (final line in worst.take(status.overall == null ? 3 : 2)) ...[
            const SizedBox(height: 12),
            BudgetProgressBar(
              title: line.category?.name ?? line.line.categoryId,
              progress: line.progress,
            ),
          ],
          if (status.lines.length > (status.overall == null ? 3 : 2))
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '+ ${status.lines.length - (status.overall == null ? 3 : 2)} '
                'more categories',
              ),
            ),
        ],
      ],
    );
  }
}

class BudgetDetailPage extends StatefulWidget {
  const BudgetDetailPage({super.key, required this.budgetUuid});

  final String budgetUuid;

  @override
  State<BudgetDetailPage> createState() => _BudgetDetailPageState();
}

class _BudgetDetailPageState extends State<BudgetDetailPage> {
  AppServices? _services;
  DateTime _date = DateTime.now();
  Stream<BudgetStatus?>? _status;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      _services = AppScope.of(context);
      _subscribe();
    }
  }

  void _subscribe() {
    final services = _services!;
    final date = _date;
    _status = services.budgets.watch(() async {
      final budget = await services.budgets.budgetByUuid(widget.budgetUuid);
      return budget == null
          ? null
          : services.budgets.statusFor(budget, date: date);
    });
  }

  void _shiftMonth(int delta) {
    setState(() {
      _date = DateTime(_date.year, _date.month + delta, 1);
      final now = DateTime.now();
      if (_date.year == now.year && _date.month == now.month) {
        _date = now;
      }
      _subscribe();
    });
  }

  Future<void> _delete(Budget budget) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete budget?'),
        content: Text(
          'Delete "${budget.name}" and its alert history? Your '
          'transactions are not affected.',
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
    if (confirmed != true || !mounted) {
      return;
    }
    await _services!.budgets.deleteBudget(budget.uuid);
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<BudgetStatus?>(
      stream: _status,
      builder: (context, snapshot) {
        final status = snapshot.data;
        if (status == null) {
          return Scaffold(
            appBar: AppBar(),
            body: Center(
              child: snapshot.connectionState == ConnectionState.waiting
                  ? const CircularProgressIndicator()
                  : const Text('This budget no longer exists.'),
            ),
          );
        }
        final budget = status.budget;
        return Scaffold(
          appBar: AppBar(
            title: Text(budget.name),
            actions: [
              IconButton(
                tooltip: 'Edit',
                icon: const Icon(Icons.edit_rounded),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => BudgetFormPage(budgetUuid: budget.uuid),
                  ),
                ),
              ),
              PopupMenuButton<String>(
                onSelected: (value) {
                  if (value == 'pause') {
                    unawaited(
                      _services!.budgets.setActive(
                        budget.uuid,
                        !budget.isActive,
                      ),
                    );
                  } else {
                    unawaited(_delete(budget));
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: 'pause',
                    child: Text(
                      budget.isActive ? 'Pause alerts' : 'Resume alerts',
                    ),
                  ),
                  const PopupMenuItem(value: 'delete', child: Text('Delete')),
                ],
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (budget.periodKind == 'monthly')
                MonthSelector(
                  month: monthStart(_date),
                  onChanged: (m) => _shiftMonth(
                    (m.year - _date.year) * 12 + m.month - _date.month,
                  ),
                )
              else
                Text(
                  periodLabel(budget, status),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              if (!budget.isActive)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text('Alerts are paused for this budget.'),
                ),
              const SizedBox(height: 16),
              if (status.period == null)
                const EmptyStateCard(
                  icon: Icons.event_busy_rounded,
                  title: 'Not running in this period',
                  message: 'Pick a period inside the budget dates.',
                )
              else ...[
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: status.overall != null
                        ? BudgetProgressBar(
                            key: const Key('overall-progress'),
                            title: 'Overall',
                            progress: status.overall!,
                            showPace: true,
                          )
                        : AmountRow(
                            label: 'Total spent (all categories)',
                            minor: status.totalSpent,
                          ),
                  ),
                ),
                const SizedBox(height: 8),
                for (final line in status.lines)
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: BudgetProgressBar(
                        title: line.category?.name ?? line.line.categoryId,
                        leading: Icon(
                          line.category == null
                              ? Icons.category_rounded
                              : iconForCategory(
                                  line.category!.categoryId,
                                  line.category!.iconCodePoint,
                                ),
                        ),
                        progress: line.progress,
                        showPace: true,
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                Text(
                  'Spending counts expenses net of refunds, the same totals '
                  'as your monthly summary. Alerts fire at '
                  '${budget.alertAtPercent}% and 100%.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class AmountRow extends StatelessWidget {
  const AmountRow({super.key, required this.label, required this.minor});

  final String label;
  final int minor;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(child: Text(label)),
        Text(
          formatMinor(minor),
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
      ],
    );
  }
}

/// Automate → Budget alerts: alerts fired so far.
class BudgetAlertsPage extends StatefulWidget {
  const BudgetAlertsPage({super.key});

  @override
  State<BudgetAlertsPage> createState() => _BudgetAlertsPageState();
}

class _BudgetAlertsPageState extends State<BudgetAlertsPage> {
  Stream<List<BudgetAlert>>? _alerts;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _alerts ??= AppScope.of(context).budgets.watchAlerts();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Budget alerts')),
      body: StreamBuilder<List<BudgetAlert>>(
        stream: _alerts,
        builder: (context, snapshot) {
          final alerts = snapshot.data ?? const <BudgetAlert>[];
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const Text(
                'You get an alert when a budget reaches its early-warning '
                'level (80% by default) and when it goes over 100%. Each '
                'alert fires once per budget period.',
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const BudgetsPage()),
                ),
                icon: const Icon(Icons.pie_chart_rounded),
                label: const Text('Manage budgets'),
              ),
              const SizedBox(height: 12),
              if (alerts.isEmpty)
                const EmptyStateCard(
                  icon: Icons.notifications_none_rounded,
                  title: 'No alerts yet',
                  message: 'Alerts from your budgets will appear here.',
                )
              else
                for (final alert in alerts)
                  Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: Icon(
                        alert.thresholdPercent == 100
                            ? Icons.error_outline_rounded
                            : Icons.warning_amber_rounded,
                      ),
                      title: Text(
                        alert.thresholdPercent == 100
                            ? 'Over budget'
                            : 'Reached ${alert.thresholdPercent}%',
                      ),
                      subtitle: Text(
                        '${alert.message}\n${formatDate(alert.firedAt)}',
                      ),
                      isThreeLine: true,
                    ),
                  ),
            ],
          );
        },
      ),
    );
  }
}
