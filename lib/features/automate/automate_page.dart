import 'package:flutter/material.dart';

import '../budgets/budgets_page.dart';
import '../common/section_landing.dart';

class AutomatePage extends StatelessWidget {
  const AutomatePage({super.key});

  @override
  Widget build(BuildContext context) {
    return SectionLandingPage(
      title: 'Automate',
      intro: 'Recurring transactions, bills, reminders and smart rules.',
      entries: [
        const SectionEntry(
          icon: Icons.autorenew_rounded,
          title: 'Recurring transactions',
          subtitle: 'Rent, salary, subscriptions',
        ),
        const SectionEntry(
          icon: Icons.event_note_rounded,
          title: 'Upcoming bills',
          subtitle: 'What is due soon',
        ),
        const SectionEntry(
          icon: Icons.alarm_rounded,
          title: 'Reminders',
          subtitle: 'Scheduled and delivered reminders',
        ),
        SectionEntry(
          key: const Key('automate-budget-alerts'),
          icon: Icons.notifications_active_outlined,
          title: 'Budget alerts',
          subtitle: 'Warnings at 80% and 100% of a budget',
          page: (_) => const BudgetAlertsPage(),
        ),
        const SectionEntry(
          icon: Icons.rule_rounded,
          title: 'Smart rules',
          subtitle: 'Auto-categorise by merchant',
        ),
      ],
    );
  }
}
