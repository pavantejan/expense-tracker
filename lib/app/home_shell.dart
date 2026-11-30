import 'dart:async';

import 'package:flutter/material.dart';

import 'app_services.dart';

import '../core/import/import_platform.dart';
import '../features/automate/automate_page.dart';
import '../features/dashboard/dashboard_page.dart';
import '../features/import/import_pages.dart';
import '../features/manage/manage_page.dart';
import '../features/track/track_page.dart';
import '../features/understand/understand_page.dart';

/// The five primary destinations (blueprint section 12.1). Each tab
/// keeps its own navigation stack and scroll state.
class HomeShell extends StatefulWidget {
  const HomeShell({super.key});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _index = 0;
  AppLifecycleListener? _lifecycle;
  StreamSubscription<List<SharedItem>>? _shares;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Recurring items may have come due while the app was in the
    // background.
    final services = AppScope.of(context);
    _lifecycle ??= AppLifecycleListener(
      onResume: () => unawaited(services.runRecurring()),
    );
    if (_shares == null) {
      // Shares from other apps: received while running (warm) or the
      // one that launched the app (cold). Both open the import review on
      // the Track tab.
      _shares = services.shareIntake.shares.listen(_importShared);
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        _importShared(await services.shareIntake.takeInitial());
      });
    }
  }

  void _importShared(List<SharedItem> items) {
    if (!mounted || items.isEmpty) {
      return;
    }
    setState(() => _index = 1);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final navigator = _navigatorKeys[1].currentState;
      if (navigator == null || !mounted) {
        return;
      }
      navigator.popUntil((r) => r.isFirst);
      unawaited(
        startImport(
          AppScope.of(context),
          navigator,
          sourceKind: 'share',
          files: [
            for (final item in items)
              if (item.file != null) item.file!,
          ],
          texts: [
            for (final item in items)
              if (item.text != null) item.text!,
          ],
        ),
      );
    });
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    unawaited(_shares?.cancel());
    super.dispose();
  }

  final _navigatorKeys = List.generate(5, (_) => GlobalKey<NavigatorState>());

  static const _pages = <Widget>[
    DashboardPage(),
    TrackPage(),
    ManagePage(),
    UnderstandPage(),
    AutomatePage(),
  ];

  void _select(int index) {
    if (index == _index) {
      // Re-tapping a tab returns to its landing page.
      _navigatorKeys[index].currentState?.popUntil((r) => r.isFirst);
      return;
    }
    setState(() => _index = index);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          return;
        }
        final navigator = _navigatorKeys[_index].currentState;
        if (navigator != null && navigator.canPop()) {
          navigator.pop();
        } else if (_index != 0) {
          setState(() => _index = 0);
        } else {
          Navigator.of(context).maybePop();
        }
      },
      child: Scaffold(
        body: IndexedStack(
          index: _index,
          children: [
            for (var i = 0; i < _pages.length; i++)
              Navigator(
                key: _navigatorKeys[i],
                onGenerateRoute: (_) =>
                    MaterialPageRoute<void>(builder: (_) => _pages[i]),
              ),
          ],
        ),
        bottomNavigationBar: NavigationBar(
          selectedIndex: _index,
          onDestinationSelected: _select,
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.home_outlined),
              selectedIcon: Icon(Icons.home_rounded),
              label: 'Home',
            ),
            NavigationDestination(
              icon: Icon(Icons.receipt_long_outlined),
              selectedIcon: Icon(Icons.receipt_long_rounded),
              label: 'Track',
            ),
            NavigationDestination(
              icon: Icon(Icons.account_balance_wallet_outlined),
              selectedIcon: Icon(Icons.account_balance_wallet_rounded),
              label: 'Manage',
            ),
            NavigationDestination(
              icon: Icon(Icons.insights_outlined),
              selectedIcon: Icon(Icons.insights_rounded),
              label: 'Understand',
            ),
            NavigationDestination(
              icon: Icon(Icons.autorenew_outlined),
              selectedIcon: Icon(Icons.autorenew_rounded),
              label: 'Automate',
            ),
          ],
        ),
      ),
    );
  }
}
