import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_services.dart';
import '../../core/domain/money.dart';
import '../../core/import/csv_import.dart';
import '../../core/import/extraction.dart';
import '../../core/import/import_platform.dart';
import '../../core/security/masking.dart';
import '../../core/utils/formatting.dart';
import '../../data/database/v2/app_database_v2.dart';
import '../../data/repositories/credit_card_repository.dart';
import '../../data/repositories/import_repository.dart';
import '../common/ui.dart';

const Map<String, String> documentKindLabels = {
  'receipt': 'Receipt / payment',
  'bank_statement': 'Bank statement',
  'card_statement': 'Card statement',
  'other': 'Other document',
};

const Map<String, String> _batchStateLabels = {
  'in_progress': 'Reading',
  'review': 'Waiting for review',
  'completed': 'Done',
  'partially_failed': 'Done, some files failed',
  'discarded': 'Deleted',
};

const Map<String, IconData> _sourceIcons = {
  'camera': Icons.photo_camera_rounded,
  'gallery': Icons.photo_library_rounded,
  'pdf': Icons.picture_as_pdf_rounded,
  'csv': Icons.table_chart_rounded,
  'share': Icons.share_rounded,
  'text': Icons.notes_rounded,
};

/// Stages, reads and opens the review for files or text. Used by the
/// Import Center and for shares from other apps. The review opens on
/// [navigator].
Future<void> startImport(
  AppServices services,
  NavigatorState navigator, {
  required String sourceKind,
  List<IncomingFile> files = const [],
  List<String> texts = const [],
}) async {
  if (files.isEmpty && texts.every((t) => t.trim().isEmpty)) {
    return;
  }
  final messenger = ScaffoldMessenger.maybeOf(navigator.context);
  unawaited(
    showDialog<void>(
      context: navigator.context,
      // Shown on [navigator] itself, so the pop below closes this dialog
      // and not a page (tabs have their own navigators).
      useRootNavigator: false,
      barrierDismissible: false,
      builder: (_) => const PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            children: [
              CircularProgressIndicator(),
              SizedBox(width: 20),
              Expanded(child: Text('Reading on your phone…')),
            ],
          ),
        ),
      ),
    ),
  );
  String? batchUuid;
  try {
    batchUuid = await services.imports.createBatch(
      sourceKind: sourceKind,
      files: files,
      texts: texts,
    );
    await services.imports.processBatch(batchUuid);
  } catch (error) {
    messenger?.showSnackBar(SnackBar(content: Text(friendlyError(error))));
  } finally {
    navigator.pop();
  }
  final created = batchUuid;
  if (created != null) {
    await navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => BatchReviewPage(batchUuid: created),
      ),
    );
  }
}

/// Track → Import & Scan.
class ImportCenterPage extends StatefulWidget {
  const ImportCenterPage({super.key});

  @override
  State<ImportCenterPage> createState() => _ImportCenterPageState();
}

class _ImportCenterPageState extends State<ImportCenterPage> {
  AppServices? _services;
  Stream<List<ImportBatch>>? _batches;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      final s = _services = AppScope.of(context);
      _batches = s.imports.watch(s.imports.listBatches);
    }
  }

  Future<void> _run(
    String sourceKind,
    Future<List<IncomingFile>> Function() pick,
  ) async {
    List<IncomingFile> files;
    try {
      files = await pick();
    } catch (_) {
      if (mounted) {
        showMessage(context, 'Could not open the picker.');
      }
      return;
    }
    if (!mounted || files.isEmpty) {
      return;
    }
    await startImport(
      _services!,
      Navigator.of(context),
      sourceKind: sourceKind,
      files: files,
    );
  }

  Future<void> _pasteText() async {
    final text = await showDialog<String>(
      context: context,
      builder: (_) => const _PasteTextDialog(),
    );
    if (!mounted || text == null || text.trim().isEmpty) {
      return;
    }
    await startImport(
      _services!,
      Navigator.of(context),
      sourceKind: 'text',
      texts: [text],
    );
  }

  Future<void> _retention() async {
    final s = _services!;
    final current = await s.imports.retentionDays();
    if (!mounted) {
      return;
    }
    final chosen = await showDialog<int>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('Keep original files'),
        children: [
          for (final entry in const {
            7: '7 days',
            30: '30 days (recommended)',
            90: '90 days',
            0: 'Until I delete the import',
          }.entries)
            ListTile(
              key: Key('retention-${entry.key}'),
              leading: Icon(
                entry.key == current
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_unchecked_rounded,
              ),
              title: Text(entry.value),
              onTap: () => Navigator.of(dialogContext).pop(entry.key),
            ),
          const Padding(
            padding: EdgeInsets.fromLTRB(24, 8, 24, 0),
            child: Text(
              'Photos, PDFs and CSV files stay only inside the app and are '
              'deleted after this time. Imported transactions are kept.',
            ),
          ),
        ],
      ),
    );
    if (chosen != null) {
      await s.imports.setRetentionDays(chosen);
      await s.imports.cleanup();
    }
  }

  @override
  Widget build(BuildContext context) {
    final picker = _services!.importPicker;
    final actions = [
      (
        key: 'import-camera',
        icon: Icons.photo_camera_rounded,
        title: 'Scan a receipt',
        subtitle: 'Take a photo of a bill or receipt',
        onTap: () => _run('camera', picker.takePhoto),
      ),
      (
        key: 'import-gallery',
        icon: Icons.photo_library_rounded,
        title: 'Photos & screenshots',
        subtitle: 'UPI payment screenshots, receipts',
        onTap: () => _run('gallery', picker.pickImages),
      ),
      (
        key: 'import-pdf',
        icon: Icons.picture_as_pdf_rounded,
        title: 'PDF statement',
        subtitle: 'Bank or credit card statement (password supported)',
        onTap: () => _run('pdf', picker.pickPdfs),
      ),
      (
        key: 'import-csv',
        icon: Icons.table_chart_rounded,
        title: 'CSV file',
        subtitle: 'Exported from your bank or another app',
        onTap: () => _run('csv', picker.pickCsv),
      ),
      (
        key: 'import-text',
        icon: Icons.notes_rounded,
        title: 'Paste text',
        subtitle: 'An SMS or payment message',
        onTap: _pasteText,
      ),
    ];
    return Scaffold(
      appBar: AppBar(
        title: const Text('Import & Scan'),
        actions: [
          IconButton(
            key: const Key('import-retention'),
            tooltip: 'Keep original files',
            icon: const Icon(Icons.auto_delete_outlined),
            onPressed: _retention,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
        children: [
          const Card(
            child: ListTile(
              leading: Icon(Icons.lock_outline_rounded),
              title: Text('Private and reviewed'),
              subtitle: Text(
                'Everything is read on your phone and never uploaded. You '
                'check every line before it is saved. You can also share '
                'files to Expense Tracker from other apps.',
              ),
            ),
          ),
          const SizedBox(height: 8),
          for (final a in actions)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                key: Key(a.key),
                leading: CircleAvatar(child: Icon(a.icon)),
                title: Text(a.title),
                subtitle: Text(a.subtitle),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: a.onTap,
              ),
            ),
          const SizedBox(height: 16),
          Text(
            'Import history',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          StreamBuilder<List<ImportBatch>>(
            stream: _batches,
            builder: (context, snapshot) {
              final batches = snapshot.data;
              if (batches == null) {
                return const Center(child: CircularProgressIndicator());
              }
              if (batches.isEmpty) {
                return const Card(
                  child: ListTile(title: Text('Nothing imported yet')),
                );
              }
              return Column(
                children: [
                  for (final b in batches)
                    Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: ListTile(
                        leading: Icon(
                          _sourceIcons[b.sourceKind] ?? Icons.file_present,
                        ),
                        title: Text(
                          '${formatDate(b.createdAt)} • ${b.fileCount} '
                          '${b.fileCount == 1 ? 'item' : 'items'}',
                        ),
                        subtitle: Text(
                          [
                            _batchStateLabels[b.state] ?? b.state,
                            '${b.confirmedCount} imported',
                            if (b.duplicateCount > 0)
                              '${b.duplicateCount} possible duplicates',
                          ].join(' • '),
                        ),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => BatchReviewPage(batchUuid: b.uuid),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _PasteTextDialog extends StatefulWidget {
  const _PasteTextDialog();

  @override
  State<_PasteTextDialog> createState() => _PasteTextDialogState();
}

class _PasteTextDialogState extends State<_PasteTextDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Paste text'),
      content: TextField(
        key: const Key('paste-text-field'),
        controller: _controller,
        autofocus: true,
        minLines: 4,
        maxLines: 10,
        decoration: const InputDecoration(
          hintText: 'e.g. Rs.250.00 debited from A/c XX1234 to SWIGGY …',
          border: OutlineInputBorder(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('paste-text-ok'),
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const Text('Read'),
        ),
      ],
    );
  }
}

// -----------------------------------------------------------------
// Review.
// -----------------------------------------------------------------

class _Lookups {
  const _Lookups(this.accounts, this.categories, this.cards);

  final List<Account> accounts;
  final List<Category> categories;
  final List<CardView> cards;

  String accountName(String? uuid) =>
      accounts.where((a) => a.uuid == uuid).firstOrNull?.name ?? 'No account';

  String categoryName(String? id) =>
      categories.where((c) => c.categoryId == id).firstOrNull?.name ?? '';
}

typedef _Guard = Future<void> Function(
  Future<void> Function() action, {
  String? done,
});

/// Review one import: documents, statement totals and lines.
class BatchReviewPage extends StatefulWidget {
  const BatchReviewPage({super.key, required this.batchUuid});

  final String batchUuid;

  @override
  State<BatchReviewPage> createState() => _BatchReviewPageState();
}

class _BatchReviewPageState extends State<BatchReviewPage> {
  AppServices? _services;
  Stream<(BatchView, _Lookups)>? _data;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      final s = _services = AppScope.of(context);
      _data = s.imports.watch(() async {
        final view = await s.imports.batchView(widget.batchUuid);
        final lookups = _Lookups(
          await s.accounts.listAccounts(),
          await s.categories.listCategories(),
          await s.cards.listCards(),
        );
        return (view, lookups);
      });
    }
  }

  Future<void> _guard(Future<void> Function() action, {String? done}) async {
    try {
      await action();
      if (done != null && mounted) {
        showMessage(context, done);
      }
    } catch (error) {
      if (mounted) {
        showMessage(context, friendlyError(error));
      }
    }
  }

  Future<void> _confirmReady() async {
    final s = _services!;
    await _guard(() async {
      final result = await s.imports.confirmReady(widget.batchUuid);
      unawaited(s.sync.requestSync());
      if (mounted) {
        showMessage(
          context,
          result.failed == 0
              ? '${result.confirmed} transactions imported.'
              : '${result.confirmed} imported, ${result.failed} need a look.',
        );
      }
    });
  }

  Future<void> _undo() async {
    final s = _services!;
    final confirmed = await _ask(
      'Undo this import?',
      'Every transaction created by this import is deleted. Lines stay here '
          'for reference.',
      'Undo',
    );
    if (confirmed) {
      await _guard(() async {
        final undone = await s.imports.undoBatch(widget.batchUuid);
        unawaited(s.sync.requestSync());
        if (mounted) {
          showMessage(context, '$undone transactions removed.');
        }
      });
    }
  }

  Future<void> _delete() async {
    final s = _services!;
    final confirmed = await _ask(
      'Delete this import?',
      'Original files and lines not yet imported are removed. Transactions '
          'already imported stay (use Undo first to remove them).',
      'Delete',
    );
    if (confirmed) {
      await _guard(() => s.imports.deleteBatch(widget.batchUuid));
      if (mounted) {
        Navigator.of(context).pop();
      }
    }
  }

  Future<bool> _ask(String title, String message, String action) async {
    return await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(title),
            content: Text(message),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text(action),
              ),
            ],
          ),
        ) ??
        false;
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<(BatchView, _Lookups)>(
      stream: _data,
      builder: (context, snapshot) {
        final data = snapshot.data;
        final view = data?.$1;
        final lookups = data?.$2;
        final now = DateTime.now();
        final ready = view == null
            ? 0
            : view.candidates
                  .where((c) => _services!.imports.isReady(c, now: now))
                  .length;
        final attention = view == null ? 0 : view.pendingCount - ready;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Review import'),
            actions: [
              if (view != null)
                PopupMenuButton<String>(
                  key: const Key('batch-menu'),
                  onSelected: (value) => value == 'undo' ? _undo() : _delete(),
                  itemBuilder: (_) => [
                    if (view.batch.confirmedCount > 0)
                      const PopupMenuItem(
                        value: 'undo',
                        child: Text('Undo import'),
                      ),
                    const PopupMenuItem(
                      value: 'delete',
                      child: Text('Delete import'),
                    ),
                  ],
                ),
            ],
          ),
          bottomNavigationBar: view == null || view.pendingCount == 0
              ? null
              : SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (attention > 0)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Text(
                              '$attention '
                              '${attention == 1 ? 'line needs' : 'lines need'} '
                              'a look: tap to check.',
                            ),
                          ),
                        if (ready > 0)
                          SizedBox(
                            width: double.infinity,
                            child: FilledButton.icon(
                              key: const Key('confirm-ready'),
                              onPressed: _confirmReady,
                              icon: const Icon(Icons.done_all_rounded),
                              label: Text('Import $ready ready'),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
          body: view == null || lookups == null
              ? const Center(child: CircularProgressIndicator())
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
                  children: [
                    for (final doc in view.documents) ...[
                      _DocumentCard(view: doc, lookups: lookups, guard: _guard),
                      for (final c in doc.candidates)
                        _CandidateTile(
                          candidate: c,
                          lookups: lookups,
                          ready: _services!.imports.isReady(c, now: now),
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) =>
                                  CandidatePage(candidateUuid: c.uuid),
                            ),
                          ),
                        ),
                      if (doc.document.state == 'extracted' &&
                          doc.candidates.isEmpty)
                        const Card(
                          child: ListTile(
                            title: Text('No transactions found here'),
                            subtitle: Text(
                              'Try another photo, or change the document '
                              'type above.',
                            ),
                          ),
                        ),
                      const SizedBox(height: 16),
                    ],
                  ],
                ),
        );
      },
    );
  }
}

class _DocumentCard extends StatelessWidget {
  const _DocumentCard({
    required this.view,
    required this.lookups,
    required this.guard,
  });

  final DocumentView view;
  final _Lookups lookups;
  final _Guard guard;

  Future<void> _password(BuildContext context) async {
    final s = AppScope.of(context);
    final password = await showDialog<String>(
      context: context,
      builder: (_) => const _PasswordDialog(),
    );
    if (password == null || password.isEmpty) {
      return;
    }
    await guard(
      () => s.imports.processBatch(
        view.document.batchId,
        passwords: {view.document.uuid: password},
      ),
    );
  }

  Future<void> _classify(BuildContext context) async {
    final s = AppScope.of(context);
    final result =
        await showDialog<({String kind, String? account, String? card})>(
          context: context,
          builder: (_) => _ClassifyDialog(view: view, lookups: lookups),
        );
    if (result == null) {
      return;
    }
    await guard(
      () => s.imports.classifyDocument(
        view.document.uuid,
        kind: result.kind,
        accountUuid: result.account,
        creditCardUuid: result.card,
      ),
    );
  }

  void _openMapping(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CsvMappingPage(documentUuid: view.document.uuid),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final doc = view.document;
    final s = AppScope.of(context);
    final linked = doc.creditCardId != null
        ? lookups.cards
                  .where((c) => c.card.uuid == doc.creditCardId)
                  .map((c) => '${c.account.name} ${c.masked}'.trim())
                  .firstOrNull ??
              'Card'
        : doc.accountId != null
        ? lookups.accountName(doc.accountId)
        : 'Not linked';
    final sure = doc.state == 'extracted' && doc.classificationConfidence < 100
        ? ' (${doc.classificationConfidence}% sure)'
        : '';
    final children = <Widget>[
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(switch (doc.format) {
          'pdf' => Icons.picture_as_pdf_rounded,
          'csv' => Icons.table_chart_rounded,
          'image' => Icons.image_rounded,
          _ => Icons.notes_rounded,
        }),
        title: Text(
          doc.originalFileName ?? 'Document',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          [
            '${documentKindLabels[doc.documentKind] ?? doc.documentKind}$sure',
            if (doc.issuer != null) doc.issuer!,
            if (doc.pageCount != null && doc.pageCount! > 1)
              '${doc.pageCount} pages',
          ].join(' • '),
        ),
      ),
    ];
    if (view.importedBefore != null) {
      children.add(
        Text(
          'This file was already imported on '
          '${formatDate(view.importedBefore!)}.',
          style: TextStyle(color: theme.colorScheme.error),
        ),
      );
    }
    switch (doc.state) {
      case 'needs_password':
        children.add(
          Row(
            children: [
              Expanded(child: Text(doc.failureReason ?? 'Password needed.')),
              FilledButton(
                key: Key('password-${doc.uuid}'),
                onPressed: () => _password(context),
                child: const Text('Enter password'),
              ),
            ],
          ),
        );
      case 'needs_mapping':
        children.add(
          Row(
            children: [
              Expanded(child: Text(doc.failureReason ?? '')),
              FilledButton(
                key: Key('mapping-${doc.uuid}'),
                onPressed: () => _openMapping(context),
                child: const Text('Choose columns'),
              ),
            ],
          ),
        );
      case 'failed':
        children.add(
          Row(
            children: [
              Expanded(
                child: Text(
                  doc.failureReason ?? 'This file could not be read.',
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
              TextButton(
                onPressed: () =>
                    guard(() => s.imports.processBatch(doc.batchId)),
                child: const Text('Try again'),
              ),
            ],
          ),
        );
      case 'extracted':
        final isStatement =
            doc.documentKind == 'card_statement' ||
            doc.documentKind == 'bank_statement';
        children.add(
          ListTile(
            key: Key('classify-${doc.uuid}'),
            contentPadding: EdgeInsets.zero,
            dense: true,
            leading: const Icon(Icons.link_rounded),
            title: Text(
              isStatement
                  ? 'Statement of: $linked'
                  : 'Type: ${documentKindLabels[doc.documentKind]}',
            ),
            subtitle: const Text('Tap to change the type or account'),
            onTap: () => _classify(context),
          ),
        );
        if (doc.format == 'csv') {
          children.add(
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => _openMapping(context),
                child: const Text('Change columns'),
              ),
            ),
          );
        }
    }
    final bank = view.bankSummary;
    if (bank != null) {
      String m(int? v) => v == null ? '—' : formatMinor(v);
      children.add(
        _SummaryBox(
          lines: [
            'Opening ${m(bank.openingBalanceMinorUnits)} • closing '
                '${m(bank.closingBalanceMinorUnits)}',
            if (bank.maskedAccountIdentity != null)
              'Account ${maskedCardNumber(bank.maskedAccountIdentity)}',
            switch (bank.reconciliationStatus) {
              'reconciled' => 'Imported lines match the statement balance.',
              'discrepancy' => bank.reconciliationNote ?? 'Does not match yet.',
              _ => bank.reconciliationNote ?? 'Not checked yet.',
            },
          ],
          good: bank.reconciliationStatus == 'reconciled',
        ),
      );
    }
    final statement = view.cardStatement;
    if (statement != null) {
      children.add(
        _SummaryBox(
          lines: [
            'Saved to the card: total '
                '${formatMinor(statement.totalDueMinorUnits)}, minimum '
                '${formatMinor(statement.minimumDueMinorUnits)}, due '
                '${formatDate(statement.dueDate)}.',
            'Statement totals are never imported as transactions.',
          ],
          good: true,
        ),
      );
    }
    final pending = view.pendingCardTotals;
    if (pending != null && statement == null) {
      children.add(
        _SummaryBox(
          lines: [
            [
              if (pending.totalDue != null)
                'Total due ${formatMinor(pending.totalDue!)}',
              if (pending.minimumDue != null)
                'minimum ${formatMinor(pending.minimumDue!)}',
              if (pending.dueDate != null)
                'due ${formatDate(pending.dueDate!)}',
              if (pending.lastFour != null) maskedCardNumber(pending.lastFour),
            ].join(', '),
            'Link this statement to your card to save these totals.',
          ],
          good: false,
        ),
      );
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: theme.colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      ),
    );
  }
}

class _SummaryBox extends StatelessWidget {
  const _SummaryBox({required this.lines, required this.good});

  final List<String> lines;
  final bool good;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: good ? Colors.green.shade600 : theme.colorScheme.outline,
        ),
      ),
      child: Text(lines.join('\n')),
    );
  }
}

class _CandidateTile extends StatelessWidget {
  const _CandidateTile({
    required this.candidate,
    required this.lookups,
    required this.ready,
    required this.onTap,
  });

  final ExtractionCandidate candidate;
  final _Lookups lookups;
  final bool ready;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = candidate;
    final credit = c.direction == 'credit';
    final amount = c.amountMinorUnits == null
        ? 'No amount'
        : '${credit ? '+' : '−'}${formatMinor(c.amountMinorUnits!)}';
    final notes = <String>[];
    final score = c.duplicateScore ?? 0;
    if (c.state == 'pending') {
      if (score >= duplicateWeak) {
        notes.add(
          score >= duplicateStrong
              ? 'Likely duplicate: ${c.duplicateReason}'
              : 'Possible duplicate: ${c.duplicateReason}',
        );
      }
      final problem = candidateProblem(c, now: DateTime.now());
      if (problem != null) {
        notes.add(problem);
      } else if (candidateConfidence(c) < confirmAllThreshold) {
        final meta = decodeFieldMeta(c.fieldMeta);
        final unsure = keyFields
            .where((f) => (meta[f]?.confidence ?? 0) < confirmAllThreshold)
            .join(', ');
        notes.add('Please check: $unsure');
      }
    }
    final stateIcon = switch (c.state) {
      'confirmed' => const Icon(
        Icons.check_circle_rounded,
        color: Colors.green,
      ),
      'duplicate_skipped' => const Icon(Icons.copy_all_rounded),
      'discarded' => const Icon(Icons.remove_circle_outline_rounded),
      'undone' => const Icon(Icons.undo_rounded),
      _ =>
        ready
            ? const Icon(Icons.radio_button_unchecked_rounded)
            : Icon(Icons.error_outline_rounded, color: theme.colorScheme.error),
    };
    final subtitle = [
      c.occurredAt == null ? 'No date' : formatDate(c.occurredAt!),
      if (c.entryKind == 'transfer')
        'Transfer'
      else
        lookups.categoryName(c.categoryId),
      lookups.accountName(c.accountId),
      if (c.state == 'duplicate_skipped') 'skipped as duplicate',
      if (c.state == 'discarded') 'discarded',
      if (c.state == 'undone') 'undone',
    ].where((t) => t.isNotEmpty).join(' • ');
    return Card(
      margin: const EdgeInsets.only(bottom: 6),
      child: ListTile(
        key: Key('candidate-${c.uuid}'),
        leading: stateIcon,
        title: Text(
          c.description ?? c.merchant ?? 'No description',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text([subtitle, ...notes].join('\n')),
        isThreeLine: notes.isNotEmpty,
        trailing: Text(
          amount,
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.bold,
            color: credit ? Colors.green.shade700 : null,
          ),
        ),
        onTap: onTap,
      ),
    );
  }
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog();

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('PDF password'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            key: const Key('pdf-password'),
            controller: _controller,
            autofocus: true,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'Password',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (v) => Navigator.of(context).pop(v),
          ),
          const SizedBox(height: 8),
          const Text('Used only to open this file now. It is never saved.'),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('pdf-password-ok'),
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const Text('Open'),
        ),
      ],
    );
  }
}

class _ClassifyDialog extends StatefulWidget {
  const _ClassifyDialog({required this.view, required this.lookups});

  final DocumentView view;
  final _Lookups lookups;

  @override
  State<_ClassifyDialog> createState() => _ClassifyDialogState();
}

class _ClassifyDialogState extends State<_ClassifyDialog> {
  late String _kind = widget.view.document.documentKind;
  late String? _account = widget.view.document.accountId;
  late String? _card = widget.view.document.creditCardId;

  @override
  Widget build(BuildContext context) {
    final accounts = widget.lookups.accounts
        .where((a) => !a.isArchived && !isLiabilityKind(a.kind))
        .toList();
    final cards = widget.lookups.cards;
    return AlertDialog(
      title: const Text('Document type'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DropdownButtonFormField<String>(
              initialValue: _kind,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Type',
                border: OutlineInputBorder(),
              ),
              items: [
                for (final e in documentKindLabels.entries)
                  DropdownMenuItem(value: e.key, child: Text(e.value)),
              ],
              onChanged: (v) => setState(() => _kind = v ?? _kind),
            ),
            const SizedBox(height: 12),
            if (_kind == 'card_statement')
              cards.isEmpty
                  ? const Text(
                      'Add the card under Manage → Credit cards & EMI first.',
                    )
                  : DropdownButtonFormField<String>(
                      initialValue: cards.any((c) => c.card.uuid == _card)
                          ? _card
                          : null,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'Card',
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        for (final c in cards)
                          DropdownMenuItem(
                            value: c.card.uuid,
                            child: Text('${c.account.name} ${c.masked}'.trim()),
                          ),
                      ],
                      onChanged: (v) => setState(() => _card = v),
                    )
            else
              DropdownButtonFormField<String>(
                initialValue: accounts.any((a) => a.uuid == _account)
                    ? _account
                    : null,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: _kind == 'bank_statement'
                      ? 'Bank account'
                      : 'Account for all lines (optional)',
                  border: const OutlineInputBorder(),
                ),
                items: [
                  for (final a in accounts)
                    DropdownMenuItem(value: a.uuid, child: Text(a.name)),
                ],
                onChanged: (v) => setState(() => _account = v),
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
          onPressed: () => Navigator.of(context).pop((
            kind: _kind,
            account: _kind == 'card_statement' ? null : _account,
            card: _kind == 'card_statement' ? _card : null,
          )),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

// -----------------------------------------------------------------
// One line.
// -----------------------------------------------------------------

/// Check, correct and confirm one imported line.
class CandidatePage extends StatefulWidget {
  const CandidatePage({super.key, required this.candidateUuid});

  final String candidateUuid;

  @override
  State<CandidatePage> createState() => _CandidatePageState();
}

class _CandidatePageState extends State<CandidatePage> {
  final _formKey = GlobalKey<FormState>();
  final _amount = TextEditingController();
  final _description = TextEditingController();
  final _merchant = TextEditingController();
  ExtractionCandidate? _c;
  FinancialTransaction? _match;
  List<Account> _accounts = const [];
  List<Category> _categories = const [];
  String _kind = 'expense';
  String _direction = 'debit';
  DateTime? _date;
  String? _account;
  String? _counter;
  String? _category;
  bool _busy = false;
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
    final candidate = await (s.database.select(
      s.database.extractionCandidates,
    )..where((t) => t.uuid.equals(widget.candidateUuid))).getSingle();
    _accounts = await s.accounts.listAccounts(includeArchived: false);
    _categories = await s.categories.listCategories(includeArchived: false);
    _match = candidate.matchedTransactionId == null
        ? null
        : await s.transactions.getTransactionByUuid(
            candidate.matchedTransactionId!,
          );
    _c = candidate;
    _amount.text = candidate.amountMinorUnits == null
        ? ''
        : Money(candidate.amountMinorUnits!, 'INR').toDecimalString();
    _description.text = candidate.description ?? '';
    _merchant.text = candidate.merchant ?? '';
    _kind = candidate.entryKind;
    _direction = candidate.direction;
    _date = candidate.occurredAt;
    _account = candidate.accountId;
    _counter = candidate.counterAccountId;
    _category = candidate.categoryId;
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _amount.dispose();
    _description.dispose();
    _merchant.dispose();
    super.dispose();
  }

  bool get _editable => _c?.state == 'pending';

  Future<void> _save({required bool confirm}) async {
    if (!_formKey.currentState!.validate()) {
      return;
    }
    setState(() => _busy = true);
    final s = _services!;
    try {
      await s.imports.updateCandidate(
        widget.candidateUuid,
        CandidateEdit(
          occurredAt: _date,
          amount: Money.tryParse(_amount.text.trim()),
          description: _description.text,
          merchant: _merchant.text,
          direction: _kind == 'transfer'
              ? _direction
              : (_kind == 'income' ? 'credit' : 'debit'),
          entryKind: _kind,
          accountUuid: _account,
          counterAccountUuid: _counter,
          categoryId: _category,
        ),
      );
      if (confirm) {
        await s.imports.confirmCandidate(widget.candidateUuid);
        unawaited(s.sync.requestSync());
      }
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (error) {
      if (mounted) {
        showMessage(context, friendlyError(error));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _action(Future<void> Function() action) async {
    try {
      await action();
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (error) {
      if (mounted) {
        showMessage(context, friendlyError(error));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    if (c == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Imported line')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    final s = _services!;
    final meta = decodeFieldMeta(c.fieldMeta);
    String? unsure(String field) {
      final m = meta[field];
      if (m == null || m.source == 'corrected') {
        return null;
      }
      return m.confidence < confirmAllThreshold ? 'Please check' : null;
    }

    final accountItems = {for (final a in _accounts) a.uuid: a.name};
    final side = _kind == 'income' ? 'income' : 'expense';
    final categories = categoriesForSide(_categories, side);
    final match = _match;
    return Scaffold(
      appBar: AppBar(title: const Text('Imported line')),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (c.state != 'pending')
              Card(
                child: ListTile(
                  leading: const Icon(Icons.info_outline_rounded),
                  title: Text(switch (c.state) {
                    'confirmed' => 'Imported as a transaction.',
                    'duplicate_skipped' => 'Skipped as a duplicate.',
                    'undone' => 'Imported, then undone.',
                    _ => 'Discarded.',
                  }),
                  trailing:
                      c.state == 'duplicate_skipped' || c.state == 'discarded'
                      ? TextButton(
                          key: const Key('candidate-restore'),
                          onPressed: () =>
                              _action(() => s.imports.restoreCandidate(c.uuid)),
                          child: const Text('Restore'),
                        )
                      : null,
                ),
              ),
            if (c.state == 'pending' && match != null)
              Card(
                color: Theme.of(context).colorScheme.errorContainer,
                child: ListTile(
                  leading: const Icon(Icons.copy_all_rounded),
                  title: Text(
                    (c.duplicateScore ?? 0) >= duplicateStrong
                        ? 'Likely already recorded'
                        : 'Possibly already recorded',
                  ),
                  subtitle: Text(
                    '${match.description ?? 'Transaction'} • '
                    '${formatMinor(match.amountMinorUnits)} • '
                    '${formatDate(match.occurredAt)}\n'
                    '${c.duplicateReason ?? ''}',
                  ),
                  isThreeLine: true,
                  trailing: TextButton(
                    key: const Key('skip-duplicate'),
                    onPressed: () =>
                        _action(() => s.imports.skipAsDuplicate(c.uuid)),
                    child: const Text('Skip'),
                  ),
                ),
              ),
            const SizedBox(height: 8),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'expense', label: Text('Expense')),
                ButtonSegment(value: 'income', label: Text('Income')),
                ButtonSegment(value: 'transfer', label: Text('Transfer')),
              ],
              selected: {_kind},
              onSelectionChanged: _editable
                  ? (v) => setState(() {
                      _kind = v.first;
                      if (_kind != 'transfer') {
                        _direction = _kind == 'income' ? 'credit' : 'debit';
                      }
                    })
                  : null,
            ),
            const SizedBox(height: 16),
            TextFormField(
              key: const Key('candidate-amount'),
              controller: _amount,
              enabled: _editable,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: InputDecoration(
                labelText: 'Amount',
                prefixText: '₹ ',
                helperText: [
                  ?unsure('amount'),
                  if (c.rawAmountText != null) 'Found: ${c.rawAmountText}',
                ].join(' • '),
                border: const OutlineInputBorder(),
              ),
              validator: (v) {
                final m = Money.tryParse((v ?? '').trim());
                return m == null || !m.isPositive
                    ? 'Enter an amount (up to 2 decimals)'
                    : null;
              },
            ),
            ListTile(
              key: const Key('candidate-date'),
              contentPadding: EdgeInsets.zero,
              enabled: _editable,
              leading: const Icon(Icons.event_rounded),
              title: Text(
                _date == null ? 'Choose the date' : formatDate(_date!),
              ),
              subtitle: unsure('date') == null ? null : Text(unsure('date')!),
              onTap: () async {
                final picked = await showDatePicker(
                  context: context,
                  initialDate: _date ?? DateTime.now(),
                  firstDate: DateTime(2000),
                  lastDate: DateTime.now(),
                );
                if (picked != null) {
                  setState(() => _date = picked);
                }
              },
            ),
            TextFormField(
              key: const Key('candidate-description'),
              controller: _description,
              enabled: _editable,
              decoration: InputDecoration(
                labelText: 'Description',
                helperText: unsure('description'),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            if (_kind != 'transfer') ...[
              TextFormField(
                controller: _merchant,
                enabled: _editable,
                decoration: const InputDecoration(
                  labelText: 'Merchant (optional)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
            ] else ...[
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'debit', label: Text('Money out')),
                  ButtonSegment(value: 'credit', label: Text('Money in')),
                ],
                selected: {_direction},
                onSelectionChanged: _editable
                    ? (v) => setState(() => _direction = v.first)
                    : null,
              ),
              const SizedBox(height: 16),
            ],
            DropdownButtonFormField<String>(
              key: const Key('candidate-account'),
              initialValue: accountItems.containsKey(_account)
                  ? _account
                  : null,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Account',
                border: OutlineInputBorder(),
              ),
              items: [
                for (final e in accountItems.entries)
                  DropdownMenuItem(value: e.key, child: Text(e.value)),
              ],
              onChanged: _editable ? (v) => setState(() => _account = v) : null,
            ),
            const SizedBox(height: 16),
            if (_kind == 'transfer')
              DropdownButtonFormField<String>(
                key: const Key('candidate-counter'),
                initialValue: accountItems.containsKey(_counter)
                    ? _counter
                    : null,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: _direction == 'debit'
                      ? 'Money went to'
                      : 'Money came from',
                  border: const OutlineInputBorder(),
                ),
                items: [
                  for (final e in accountItems.entries)
                    if (e.key != _account)
                      DropdownMenuItem(value: e.key, child: Text(e.value)),
                ],
                onChanged: _editable
                    ? (v) => setState(() => _counter = v)
                    : null,
              )
            else
              DropdownButtonFormField<String>(
                key: const Key('candidate-category'),
                initialValue: categories.any((x) => x.categoryId == _category)
                    ? _category
                    : null,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Category',
                  border: OutlineInputBorder(),
                ),
                items: [
                  for (final x in categories)
                    DropdownMenuItem(value: x.categoryId, child: Text(x.name)),
                ],
                onChanged: _editable
                    ? (v) => setState(() => _category = v)
                    : null,
              ),
            if (c.reference != null) ...[
              const SizedBox(height: 12),
              Text('Reference: ${c.reference}'),
            ],
            const SizedBox(height: 24),
            if (_editable) ...[
              FilledButton.icon(
                key: const Key('candidate-confirm'),
                onPressed: _busy ? null : () => _save(confirm: true),
                icon: const Icon(Icons.check_rounded),
                label: const Text('Import this'),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _busy ? null : () => _save(confirm: false),
                      child: const Text('Save for later'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextButton(
                      key: const Key('candidate-discard'),
                      onPressed: _busy
                          ? null
                          : () => _action(
                              () => s.imports.discardCandidate(c.uuid),
                            ),
                      child: const Text('Discard'),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------
// CSV columns.
// -----------------------------------------------------------------

/// Choose which CSV columns hold the date, amounts and description.
class CsvMappingPage extends StatefulWidget {
  const CsvMappingPage({super.key, required this.documentUuid});

  final String documentUuid;

  @override
  State<CsvMappingPage> createState() => _CsvMappingPageState();
}

class _CsvMappingPageState extends State<CsvMappingPage> {
  List<List<String>> _rows = const [];
  int _headerRow = 0;
  Map<String, int> _columns = {};
  bool _loading = true;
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
    _rows = await s.imports.csvPreview(widget.documentUuid);
    final doc = await (s.database.select(
      s.database.importDocuments,
    )..where((t) => t.uuid.equals(widget.documentUuid))).getSingle();
    final mapping =
        CsvMapping.fromJson(doc.csvMapping) ?? detectCsvMapping(_rows);
    if (mapping != null && _rows.isNotEmpty) {
      _headerRow = mapping.headerRow.clamp(0, _rows.length - 1);
      _columns = Map.of(mapping.columns);
    }
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  int get _columnCount =>
      _rows.fold(0, (max, r) => r.length > max ? r.length : max);

  String _cell(int row, int column) =>
      row < _rows.length && column < _rows[row].length
      ? _rows[row][column].trim()
      : '';

  String _columnLabel(int i) {
    final header = _cell(_headerRow, i);
    final sample = _cell(_headerRow + 1, i);
    final name = header.isEmpty ? 'Column ${i + 1}' : header;
    return sample.isEmpty ? name : '$name (e.g. $sample)';
  }

  Future<void> _save() async {
    final mapping = CsvMapping(headerRow: _headerRow, columns: _columns);
    if (!mapping.isUsable) {
      showMessage(context, 'Choose the date and at least one amount column.');
      return;
    }
    try {
      await _services!.imports.processDocument(
        widget.documentUuid,
        csvMapping: mapping,
      );
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (error) {
      if (mounted) {
        showMessage(context, friendlyError(error));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Choose columns')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _rows.isEmpty
          ? const Center(child: Text('This file has no rows.'))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                DropdownButtonFormField<int>(
                  initialValue: _headerRow,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Row with the column names',
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    for (var r = 0; r < _rows.length && r < 10; r++)
                      DropdownMenuItem(
                        value: r,
                        child: Text(
                          'Row ${r + 1}: ${_rows[r].take(4).join(' | ')}',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (v) => setState(() => _headerRow = v ?? 0),
                ),
                const SizedBox(height: 16),
                for (final field in csvFields) ...[
                  DropdownButtonFormField<int>(
                    key: Key('csv-$field'),
                    initialValue:
                        _columns[field] != null &&
                            _columns[field]! < _columnCount
                        ? _columns[field]
                        : -1,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: csvFieldLabels[field],
                      border: const OutlineInputBorder(),
                    ),
                    items: [
                      const DropdownMenuItem(
                        value: -1,
                        child: Text('Not in this file'),
                      ),
                      for (var i = 0; i < _columnCount; i++)
                        DropdownMenuItem(
                          value: i,
                          child: Text(
                            _columnLabel(i),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) => setState(() {
                      if (v == null || v < 0) {
                        _columns.remove(field);
                      } else {
                        _columns[field] = v;
                      }
                    }),
                  ),
                  const SizedBox(height: 12),
                ],
                const Text(
                  'Use either one Amount column, or separate Money out / '
                  'Money in columns.',
                ),
                const SizedBox(height: 16),
                FilledButton(
                  key: const Key('csv-mapping-save'),
                  onPressed: _save,
                  child: const Text('Read the file'),
                ),
              ],
            ),
    );
  }
}
