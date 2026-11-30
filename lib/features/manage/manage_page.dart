import 'package:flutter/material.dart';

import '../accounts/accounts_page.dart';
import '../budgets/budgets_page.dart';
import '../cards/cards_page.dart';
import '../common/section_landing.dart';
import '../settings/backup_page.dart';

class ManagePage extends StatelessWidget {
  const ManagePage({super.key});

  @override
  Widget build(BuildContext context) {
    return SectionLandingPage(
      title: 'Manage',
      intro: 'Your accounts, budgets, cards and goals.',
      entries: [
        SectionEntry(
          key: const Key('manage-accounts'),
          icon: Icons.account_balance_rounded,
          title: 'Accounts',
          subtitle: 'Bank, cash, wallets and credit cards with balances',
          page: (_) => const AccountsPage(),
        ),
        SectionEntry(
          key: const Key('manage-budgets'),
          icon: Icons.pie_chart_rounded,
          title: 'Budgets',
          subtitle: 'Monthly limits and spending pace',
          page: (_) => const BudgetsPage(),
        ),
        SectionEntry(
          key: const Key('manage-cards'),
          icon: Icons.credit_card_rounded,
          title: 'Credit cards & EMI',
          subtitle: 'Limits, statements, due dates and instalments',
          page: (_) => const CardsPage(),
        ),
        const SectionEntry(
          icon: Icons.savings_rounded,
          title: 'Savings goals',
          subtitle: 'Save towards what matters',
        ),
        SectionEntry(
          key: const Key('manage-backup'),
          icon: Icons.backup_rounded,
          title: 'Backup & export',
          subtitle: 'CSV export, full backup file, and restore',
          page: (_) => const BackupPage(),
        ),
      ],
    );
  }
}
