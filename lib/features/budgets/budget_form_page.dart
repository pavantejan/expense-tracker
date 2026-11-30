import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_services.dart';
import '../../core/domain/money.dart';
import '../../core/utils/formatting.dart';
import '../../data/database/v2/app_database_v2.dart';
import '../../data/repositories/budget_repository.dart';
import '../common/ui.dart';

class BudgetFormPage extends StatefulWidget {
  const BudgetFormPage({super.key, this.budgetUuid});

  final String? budgetUuid;

  @override
  State<BudgetFormPage> createState() => _BudgetFormPageState();
}

class _LineInput {
  _LineInput(this.categoryId, String amount)
    : controller = TextEditingController(text: amount);

  String? categoryId;
  final TextEditingController controller;
}

class _BudgetFormPageState extends State<BudgetFormPage> {
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController(text: 'Monthly budget');
  final _total = TextEditingController();
  final List<_LineInput> _lines = [];
  String _periodKind = 'monthly';
  DateTime _start = DateTime.now();
  DateTime _end = DateTime.now().add(const Duration(days: 6));
  int _alertAt = 80;
  List<Category> _categories = const [];
  bool _loading = true;
  bool _saving = false;
  AppServices? _services;

  bool get _isEdit => widget.budgetUuid != null;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      _services = AppScope.of(context);
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final services = _services!;
    final categories = await services.categories.listCategories(
      includeArchived: false,
    );
    _categories = categories
        .where((c) => c.kind == 'expense' || c.kind == 'both')
        .toList();
    final uuid = widget.budgetUuid;
    if (uuid != null) {
      final budget = await services.budgets.budgetByUuid(uuid);
      if (budget != null) {
        _name.text = budget.name;
        _periodKind = budget.periodKind;
        _start = budget.startDate;
        _end = budget.endDate ?? _end;
        _alertAt = budget.alertAtPercent;
        final total = budget.totalLimitMinorUnits;
        _total.text = total == null
            ? ''
            : Money(total, 'INR').toDecimalString();
        for (final line in await services.budgets.linesFor(uuid)) {
          _lines.add(
            _LineInput(
              line.categoryId,
              Money(line.limitMinorUnits, 'INR').toDecimalString(),
            ),
          );
        }
      }
    }
    if (mounted) {
      setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _total.dispose();
    for (final line in _lines) {
      line.controller.dispose();
    }
    super.dispose();
  }

  String? _amountValidator(String? value, {required bool optional}) {
    final text = value?.trim() ?? '';
    if (text.isEmpty) {
      return optional ? null : 'Enter a limit';
    }
    final money = Money.tryParse(text);
    if (money == null) {
      return text.contains('.') && text.split('.').last.length > 2
          ? 'Amounts support up to 2 decimal places'
          : 'Enter a valid amount';
    }
    return money.isPositive ? null : 'Must be greater than zero';
  }

  Future<void> _pickDate({required bool start}) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: start ? _start : _end,
      firstDate: DateTime(2000),
      lastDate: DateTime(DateTime.now().year + 5),
    );
    if (picked != null) {
      setState(() => start ? _start = picked : _end = picked);
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }
    if (_lines.any((l) => l.categoryId == null)) {
      showMessage(context, 'Choose a category for every limit.');
      return;
    }
    setState(() => _saving = true);
    try {
      final total = _total.text.trim();
      await _services!.budgets.saveBudget(
        BudgetDraft(
          name: _name.text,
          periodKind: _periodKind,
          startDate: _start,
          endDate: _periodKind == 'custom' ? _end : null,
          totalLimit: total.isEmpty ? null : Money.parse(total),
          lines: [
            for (final line in _lines)
              BudgetLineDraft(
                categoryId: line.categoryId!,
                limit: Money.parse(line.controller.text),
              ),
          ],
          alertAtPercent: _alertAt,
        ),
        uuid: widget.budgetUuid,
      );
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
    final used = _lines.map((l) => l.categoryId).toSet();
    return Scaffold(
      appBar: AppBar(title: Text(_isEdit ? 'Edit budget' : 'New budget')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Form(
              key: _formKey,
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  TextFormField(
                    key: const Key('budget-name'),
                    controller: _name,
                    decoration: const InputDecoration(
                      labelText: 'Name',
                      border: OutlineInputBorder(),
                    ),
                    validator: (v) =>
                        (v ?? '').trim().isEmpty ? 'Enter a name' : null,
                  ),
                  const SizedBox(height: 16),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(
                        value: 'monthly',
                        label: Text('Every month'),
                      ),
                      ButtonSegment(
                        value: 'custom',
                        label: Text('Custom dates'),
                      ),
                    ],
                    selected: {_periodKind},
                    onSelectionChanged: (s) =>
                        setState(() => _periodKind = s.first),
                  ),
                  const SizedBox(height: 8),
                  if (_periodKind == 'monthly')
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.event_repeat_rounded),
                      title: const Text('Starting from'),
                      subtitle: Text(formatMonth(_start)),
                      onTap: () => _pickDate(start: true),
                    )
                  else ...[
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.event_rounded),
                      title: const Text('From'),
                      subtitle: Text(formatDate(_start)),
                      onTap: () => _pickDate(start: true),
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.event_available_rounded),
                      title: const Text('To'),
                      subtitle: Text(formatDate(_end)),
                      onTap: () => _pickDate(start: false),
                    ),
                  ],
                  const SizedBox(height: 8),
                  TextFormField(
                    key: const Key('budget-total'),
                    controller: _total,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'Overall limit (optional)',
                      helperText: 'Covers all expense categories',
                      prefixText: '₹ ',
                      border: OutlineInputBorder(),
                    ),
                    validator: (v) => _amountValidator(v, optional: true),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    'Category limits',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  for (var i = 0; i < _lines.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            flex: 3,
                            child: DropdownButtonFormField<String>(
                              key: ValueKey('line-category-$i'),
                              initialValue: _lines[i].categoryId,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                labelText: 'Category',
                                border: OutlineInputBorder(),
                              ),
                              items: [
                                for (final c in _categories)
                                  if (!used.contains(c.categoryId) ||
                                      c.categoryId == _lines[i].categoryId)
                                    DropdownMenuItem(
                                      value: c.categoryId,
                                      child: Text(c.name),
                                    ),
                              ],
                              onChanged: (v) =>
                                  setState(() => _lines[i].categoryId = v),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 2,
                            child: TextFormField(
                              key: ValueKey('line-limit-$i'),
                              controller: _lines[i].controller,
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                    decimal: true,
                                  ),
                              decoration: const InputDecoration(
                                labelText: 'Limit',
                                prefixText: '₹ ',
                                border: OutlineInputBorder(),
                              ),
                              validator: (v) =>
                                  _amountValidator(v, optional: false),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Remove',
                            onPressed: () => setState(() {
                              _lines.removeAt(i).controller.dispose();
                            }),
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
                    ),
                  OutlinedButton.icon(
                    key: const Key('add-line'),
                    onPressed: _lines.length >= _categories.length
                        ? null
                        : () => setState(() {
                            final free = _categories
                                .where((c) => !used.contains(c.categoryId))
                                .firstOrNull;
                            _lines.add(_LineInput(free?.categoryId, ''));
                          }),
                    icon: const Icon(Icons.add_rounded),
                    label: const Text('Add category limit'),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    'Early warning at $_alertAt%',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  Slider(
                    value: _alertAt.toDouble(),
                    min: 50,
                    max: 95,
                    divisions: 9,
                    label: '$_alertAt%',
                    onChanged: (v) => setState(() => _alertAt = v.round()),
                  ),
                  const Text(
                    'You will also be alerted when a limit is exceeded.',
                  ),
                  const SizedBox(height: 24),
                  FilledButton.icon(
                    key: const Key('save-budget'),
                    onPressed: _saving ? null : _save,
                    icon: const Icon(Icons.check_rounded),
                    label: Text(_isEdit ? 'Save changes' : 'Create budget'),
                  ),
                ],
              ),
            ),
    );
  }
}
