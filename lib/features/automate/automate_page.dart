import 'package:flutter/material.dart';

import '../budgets/budgets_page.dart';
import '../common/section_landing.dart';
import '../recurring/recurring_pages.dart';

class AutomatePage extends StatelessWidget {
  const AutomatePage({super.key});

  @override
  Widget build(BuildContext context) {
    return SectionLandingPage(
      title: 'Automate',
      intro: 'Recurring transactions, bills, reminders and smart rules.',
      entries: [
        SectionEntry(
          key: const Key('automate-recurring'),
          icon: Icons.autorenew_rounded,
          title: 'Recurring transactions',
          subtitle: 'Rent, salary, subscriptions',
          page: (_) => const RecurringRulesPage(),
        ),
        SectionEntry(
          key: const Key('automate-upcoming'),
          icon: Icons.event_note_rounded,
          title: 'Upcoming bills',
          subtitle: 'What is due soon',
          page: (_) => const UpcomingBillsPage(),
        ),
        SectionEntry(
          key: const Key('automate-reminders'),
          icon: Icons.alarm_rounded,
          title: 'Reminders',
          subtitle: 'Phone notifications before bills are due',
          page: (_) => const RemindersPage(),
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
