import 'package:flutter/material.dart';

import '../../core/domain/budget.dart';
import '../../core/domain/money.dart';

String healthLabel(BudgetHealth health) => switch (health) {
  BudgetHealth.onTrack => 'On track',
  BudgetHealth.aheadOfPace => 'Spending faster than planned',
  BudgetHealth.over => 'Over budget',
};

IconData healthIcon(BudgetHealth health) => switch (health) {
  BudgetHealth.onTrack => Icons.check_circle_outline_rounded,
  BudgetHealth.aheadOfPace => Icons.speed_rounded,
  BudgetHealth.over => Icons.error_outline_rounded,
};

/// A labelled progress bar for one limit. Health is shown as text and an
/// icon as well as colour, so colour is never the only signal.
class BudgetProgressBar extends StatelessWidget {
  const BudgetProgressBar({
    super.key,
    required this.title,
    required this.progress,
    this.leading,
    this.showPace = false,
  });

  final String title;
  final BudgetProgress progress;
  final Widget? leading;

  /// Also show safe-per-day and projected spend.
  final bool showPace;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final health = progress.health;
    final color = switch (health) {
      BudgetHealth.onTrack => theme.colorScheme.primary,
      BudgetHealth.aheadOfPace => Colors.orange.shade700,
      BudgetHealth.over => theme.colorScheme.error,
    };
    String inr(int minor) => Money(minor, 'INR').format();
    final ratio = progress.limit <= 0
        ? 0.0
        : (progress.spent / progress.limit).clamp(0, 1).toDouble();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 8)],
            Expanded(
              child: Text(
                title,
                style: const TextStyle(fontWeight: FontWeight.w600),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Text(
              '${inr(progress.spent)} of ${inr(progress.limit)}',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ],
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(
          value: ratio,
          minHeight: 8,
          color: color,
          borderRadius: BorderRadius.circular(8),
          semanticsLabel: '$title budget',
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Icon(healthIcon(health), size: 16, color: color),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                '${healthLabel(health)} • ${progress.percentUsed}% used • '
                '${progress.remaining >= 0 ? '${inr(progress.remaining)} left' : '${inr(-progress.remaining)} over'}',
                style: theme.textTheme.bodySmall,
              ),
            ),
          ],
        ),
        if (showPace && progress.daysLeft > 0) ...[
          const SizedBox(height: 4),
          Text(
            'Safe to spend ${inr(progress.safePerDay)}/day for the next '
            '${progress.daysLeft} day(s). At this rate you will spend '
            '${inr(progress.projectedSpend)}.',
            style: theme.textTheme.bodySmall,
          ),
        ],
      ],
    );
  }
}
