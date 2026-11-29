import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/database/category.dart';
import '../../../core/database/transaction.dart' as db;
import '../../../core/l10n/app_localizations.dart';
import '../../../core/presentation/widgets/press_scale.dart';
import '../../../core/presentation/widgets/success_toast.dart';
import '../../../core/presentation/widgets/unsaved_changes_guard.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_typography.dart';
import '../../../core/utils/rupiah_formatter.dart';
import '../../wallets/application/wallet_providers.dart';
import '../../wallets/utils/wallet_icons.dart';
import '../application/transaction_providers.dart';

/// Categories a user may pick for an expense. System categories
/// ("Pemasukan", "Penyesuaian Sistem") belong to app-generated rows and are
/// hidden — except the one already on the row being edited, so opening an
/// old system-categorized row doesn't silently re-file it under the first
/// visible category on save.
List<Category> _selectableExpenseCategories(
  List<Category> categories,
  int? currentCategoryId,
) {
  return categories
      .where((c) => !c.isSystemGenerated || c.id == currentCategoryId)
      .toList();
}

/// Screen for adding a new transaction or editing an existing one (FR-02, FR-03).
class TransactionFormScreen extends ConsumerStatefulWidget {
  const TransactionFormScreen({super.key, this.transaction, this.initialType});

  final db.Transaction? transaction;

  /// Pre-selects the Pengeluaran/Pemasukan toggle for a brand-new transaction
  /// (e.g. opened from the Home FAB speed-dial's "Catat Pemasukan" option).
  /// Ignored when editing an existing [transaction].
  final db.TransactionType? initialType;

  @override
  ConsumerState<TransactionFormScreen> createState() =>
      _TransactionFormScreenState();
}

class _TransactionFormScreenState extends ConsumerState<TransactionFormScreen> {
  late final TextEditingController _amountController;
  late final TextEditingController _notesController;
  String? _amountError;

  // M19/D18: unsaved-changes guard — any field edit marks the form dirty
  // so back-navigation confirms before discarding (see
  // UnsavedChangesGuard doc comment). Needs `setState` because
  // `UnsavedChangesGuard`'s `PopScope.canPop` only re-evaluates on rebuild.
  bool _dirty = false;
  void _markDirty() {
    if (!_dirty) setState(() => _dirty = true);
  }

  @override
  void initState() {
    super.initState();
    final tx = widget.transaction;
    // Initialize notifier state for edit or add
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(transactionFormProvider.notifier).init(tx);
      if (tx == null && widget.initialType != null) {
        ref.read(transactionFormProvider.notifier).setType(widget.initialType!);
      }
    });

    _amountController = TextEditingController(
      text: tx == null ? '' : formatRupiah(tx.amount).replaceAll('Rp ', ''),
    );
    _notesController = TextEditingController(text: tx?.notes ?? '');
    _amountController.addListener(_markDirty);
    _notesController.addListener(_markDirty);
  }

  @override
  void dispose() {
    _amountController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  void _onAmountChanged(String value) {
    final l10n = AppLocalizations.of(context)!;
    final parsed = parseRupiah(value);
    ref.read(transactionFormProvider.notifier).setAmount(parsed);
    setState(() {
      _amountError = validateRupiahAmount(
        value,
        emptyMessage: l10n.transactionFormScreenAmountEmptyError,
        invalidMessage: l10n.transactionFormScreenAmountInvalidError,
      );
    });
  }

  Future<void> _pickDate(BuildContext context, DateTime currentDate) async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: currentDate,
      firstDate: DateTime(2020),
      lastDate: DateTime(now.year + 5),
    );
    if (picked != null) {
      ref.read(transactionFormProvider.notifier).setDate(picked);
      _markDirty();
    }
  }

  Future<void> _onSave() async {
    final l10n = AppLocalizations.of(context)!;
    final formNotifier = ref.read(transactionFormProvider.notifier);
    final amountText = _amountController.text;
    final err = validateRupiahAmount(
      amountText,
      emptyMessage: l10n.transactionFormScreenAmountEmptyError,
      invalidMessage: l10n.transactionFormScreenAmountInvalidError,
    );
    if (err != null) {
      setState(() => _amountError = err);
      return;
    }

    final success = await formNotifier.save();
    if (success && mounted) {
      showSuccessToast(context, l10n.transactionFormScreenSaveSuccessToast);
      _dirty = false;
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _onDelete() async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.transactionFormScreenDeleteDialogTitle),
        content: Text(l10n.transactionFormScreenDeleteDialogMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(l10n.transactionFormScreenCancelButton),
          ),
          PressScale(
            child: FilledButton(
              key: const ValueKey('transaction_delete_confirm_button'),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.expenseRed,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(l10n.transactionFormScreenDeleteButton),
            ),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      final success = await ref.read(transactionFormProvider.notifier).delete();
      if (success && mounted) {
        _dirty = false;
        Navigator.of(context).pop(true);
      }
    }
  }

  /// Maps a [TransactionFormState.submitError] sentinel code (set by the
  /// application-layer `save()` validation, which has no `BuildContext`)
  /// to a localized message. Any other value is an arbitrary repository
  /// exception's `toString()`, shown as-is (out of scope for M20).
  String _resolveSubmitError(AppLocalizations l10n, String code) {
    switch (code) {
      case transactionInvalidTransferErrorCode:
        return l10n.transactionFormScreenInvalidTransferError;
      case transactionInvalidRegularErrorCode:
        return l10n.transactionFormScreenInvalidRegularError;
      default:
        return code;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final formState = ref.watch(transactionFormProvider);
    final categoriesAsync = ref.watch(categoriesStreamProvider);
    final walletsAsync = ref.watch(walletsStreamProvider);
    final isEdit = widget.transaction != null;

    // Auto-select first wallet if none is selected yet and wallets are ready
    walletsAsync.whenData((wallets) {
      if (formState.walletId == null && wallets.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          ref
              .read(transactionFormProvider.notifier)
              .setWallet(wallets.first.id);
        });
      }

      // Transfer target: the dropdown falls back to the first other wallet
      // when the state has none, so the state must hold that same value.
      // Otherwise the picker LOOKS filled while the state is null, and save
      // fails validation with "invalid transfer".
      if (formState.type == db.TransactionType.transfer) {
        final targets = wallets.where((w) => w.id != formState.walletId);
        final peer = formState.transferPeerWalletId;
        final peerValid = peer != null && targets.any((w) => w.id == peer);
        if (!peerValid && targets.isNotEmpty) {
          final fallback = targets.first.id;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            ref
                .read(transactionFormProvider.notifier)
                .setTransferPeerWallet(fallback);
          });
        }
      }
    });

    // Auto-select first category if none is selected yet and categories are ready
    categoriesAsync.whenData((categories) {
      final selectable = _selectableExpenseCategories(
        categories,
        formState.categoryId,
      );
      if (formState.categoryId == null && selectable.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          ref
              .read(transactionFormProvider.notifier)
              .setCategory(selectable.first.id);
        });
      }
    });

    final dateFormatted = DateFormat('d MMMM yyyy').format(formState.date);
    // FR-03 eligibility comes from createdAt (formState.canDelete), not the
    // editable date: checking the date showed a delete button on old rows
    // re-dated to today (which the repository then rejected) and hid it on
    // rows created today but back-dated.
    final canDelete = formState.canDelete;

    return UnsavedChangesGuard(
      isDirty: () => _dirty,
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            isEdit
                ? l10n.transactionFormScreenEditTitle
                : l10n.transactionFormScreenAddTitle,
            style: AppTypography.script(fontSize: 20),
          ),
        ),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 1. Transaction Type Toggle (Pengeluaran vs Pemasukan vs Transfer)
              // Custom toggle-group per style.css `.toggle-group`/`.toggle-option`
              // (the mockup shows a 2-way toggle; this app also supports Transfer
              // per FR-13/D16, so a 3-way segment keeps the same visual language).
              _TypeToggleGroup(
                selected: formState.type,
                onChanged: (type) {
                  ref.read(transactionFormProvider.notifier).setType(type);
                  _markDirty();
                },
              ),
              const SizedBox(height: 28),

              // 2. Amount field — large centered display per 03_tambah_transaksi.html
              Column(
                children: [
                  Text(
                    formState.type == db.TransactionType.transfer
                        ? l10n.transactionFormScreenTransferAmountLabel
                        : l10n.transactionFormScreenAmountLabel,
                    style: AppTypography.mono(
                      fontSize: 11,
                      letterSpacing: 0.8,
                      color: Theme.of(context).textTheme.bodySmall?.color,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    key: const ValueKey('transaction_amount_field'),
                    controller: _amountController,
                    keyboardType: TextInputType.number,
                    inputFormatters: [RupiahInputFormatter()],
                    onChanged: _onAmountChanged,
                    textAlign: TextAlign.center,
                    style: AppTypography.mono(
                      fontSize: 36,
                      fontWeight: FontWeight.w700,
                    ),
                    decoration: InputDecoration(
                      filled: false,
                      prefixText: 'Rp ',
                      prefixStyle: AppTypography.mono(
                        fontSize: 36,
                        fontWeight: FontWeight.w700,
                      ),
                      errorText: _amountError,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),

              // 3. Wallet and Category pickers
              if (formState.type == db.TransactionType.transfer) ...[
                // Source Wallet
                walletsAsync.when(
                  data: (wallets) {
                    final selectedValue =
                        wallets.any((w) => w.id == formState.walletId)
                        ? formState.walletId
                        : (wallets.isNotEmpty ? wallets.first.id : null);

                    return DropdownButtonFormField<int>(
                      key: const ValueKey('transaction_wallet_picker'),
                      initialValue: selectedValue,
                      decoration: InputDecoration(
                        labelText: l10n.transactionFormScreenSourceWalletLabel,
                        border: const OutlineInputBorder(),
                      ),
                      items: wallets.map((w) {
                        return DropdownMenuItem<int>(
                          value: w.id,
                          child: Row(
                            children: [
                              Icon(getWalletIcon(w.icon), size: 18),
                              const SizedBox(width: 8),
                              Text(w.name),
                            ],
                          ),
                        );
                      }).toList(),
                      onChanged: (wid) {
                        if (wid != null) {
                          ref
                              .read(transactionFormProvider.notifier)
                              .setWallet(wid);
                          _markDirty();
                        }
                      },
                    );
                  },
                  loading: () => const LinearProgressIndicator(),
                  error: (err, _) => Text(
                    l10n.transactionFormScreenSourceWalletLoadError(err),
                    style: const TextStyle(color: AppColors.expenseRed),
                  ),
                ),
                const SizedBox(height: 20),

                // Target Wallet
                walletsAsync.when(
                  data: (wallets) {
                    final targetWallets = wallets
                        .where((w) => w.id != formState.walletId)
                        .toList();
                    final selectedTarget =
                        targetWallets.any(
                          (w) => w.id == formState.transferPeerWalletId,
                        )
                        ? formState.transferPeerWalletId
                        : (targetWallets.isNotEmpty
                              ? targetWallets.first.id
                              : null);

                    return DropdownButtonFormField<int>(
                      key: const ValueKey('transaction_target_wallet_picker'),
                      initialValue: selectedTarget,
                      decoration: InputDecoration(
                        labelText: l10n.transactionFormScreenTargetWalletLabel,
                        border: const OutlineInputBorder(),
                      ),
                      items: targetWallets.map((w) {
                        return DropdownMenuItem<int>(
                          value: w.id,
                          child: Row(
                            children: [
                              Icon(getWalletIcon(w.icon), size: 18),
                              const SizedBox(width: 8),
                              Text(w.name),
                            ],
                          ),
                        );
                      }).toList(),
                      onChanged: (wid) {
                        if (wid != null) {
                          ref
                              .read(transactionFormProvider.notifier)
                              .setTransferPeerWallet(wid);
                          _markDirty();
                        }
                      },
                    );
                  },
                  loading: () => const LinearProgressIndicator(),
                  error: (err, _) => Text(
                    l10n.transactionFormScreenTargetWalletLoadError(err),
                    style: const TextStyle(color: AppColors.expenseRed),
                  ),
                ),
                const SizedBox(height: 20),
              ] else ...[
                // Regular Wallet picker
                walletsAsync.when(
                  data: (wallets) {
                    final selectedValue =
                        wallets.any((w) => w.id == formState.walletId)
                        ? formState.walletId
                        : (wallets.isNotEmpty ? wallets.first.id : null);

                    return DropdownButtonFormField<int>(
                      key: const ValueKey('transaction_wallet_picker'),
                      initialValue: selectedValue,
                      decoration: InputDecoration(
                        labelText: l10n.transactionFormScreenWalletLabel,
                        border: const OutlineInputBorder(),
                      ),
                      items: wallets.map((w) {
                        return DropdownMenuItem<int>(
                          value: w.id,
                          child: Row(
                            children: [
                              Icon(getWalletIcon(w.icon), size: 18),
                              const SizedBox(width: 8),
                              Text(w.name),
                            ],
                          ),
                        );
                      }).toList(),
                      onChanged: (wid) {
                        if (wid != null) {
                          ref
                              .read(transactionFormProvider.notifier)
                              .setWallet(wid);
                          _markDirty();
                        }
                      },
                    );
                  },
                  loading: () => const LinearProgressIndicator(),
                  error: (err, _) => Text(
                    l10n.transactionFormScreenSourceWalletLoadError(err),
                    style: const TextStyle(color: AppColors.expenseRed),
                  ),
                ),
                if (formState.type != db.TransactionType.income) ...[
                  const SizedBox(height: 20),

                  // Category Dropdown
                  categoriesAsync.when(
                    data: (allCategories) {
                      final categories = _selectableExpenseCategories(
                        allCategories,
                        formState.categoryId,
                      );
                      final selectedValue =
                          categories.any((c) => c.id == formState.categoryId)
                          ? formState.categoryId
                          : (categories.isNotEmpty
                                ? categories.first.id
                                : null);

                      return DropdownButtonFormField<int>(
                        key: const ValueKey('transaction_category_picker'),
                        initialValue: selectedValue,
                        decoration: InputDecoration(
                          labelText: l10n.transactionFormScreenCategoryLabel,
                          border: const OutlineInputBorder(),
                        ),
                        items: categories.map((cat) {
                          return DropdownMenuItem<int>(
                            value: cat.id,
                            child: Text(cat.name),
                          );
                        }).toList(),
                        onChanged: (catId) {
                          if (catId != null) {
                            ref
                                .read(transactionFormProvider.notifier)
                                .setCategory(catId);
                            _markDirty();
                          }
                        },
                      );
                    },
                    loading: () => const LinearProgressIndicator(),
                    error: (err, _) => Text(
                      l10n.transactionFormScreenCategoryLoadError(err),
                      style: const TextStyle(color: AppColors.expenseRed),
                    ),
                  ),
                ],
                const SizedBox(height: 20),
              ],

              // 4. Date Picker
              InkWell(
                key: const ValueKey('transaction_date_picker'),
                onTap: () => _pickDate(context, formState.date),
                borderRadius: BorderRadius.circular(4),
                child: InputDecorator(
                  decoration: InputDecoration(
                    labelText: l10n.transactionFormScreenDateLabel,
                    border: const OutlineInputBorder(),
                    suffixIcon: const Icon(Icons.calendar_today),
                  ),
                  child: Text(
                    dateFormatted,
                    style: Theme.of(context).textTheme.bodyLarge,
                  ),
                ),
              ),
              const SizedBox(height: 20),

              // 5. Notes (optional)
              TextField(
                key: const ValueKey('transaction_notes_field'),
                controller: _notesController,
                onChanged: (val) {
                  ref.read(transactionFormProvider.notifier).setNotes(val);
                },
                decoration: InputDecoration(
                  labelText: l10n.transactionFormScreenNotesLabel,
                  border: const OutlineInputBorder(),
                ),
                maxLines: 2,
              ),
              const SizedBox(height: 24),

              // Error banner if submit failed
              if (formState.submitError != null) ...[
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.expenseRed.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: AppColors.expenseRed),
                  ),
                  child: Text(
                    _resolveSubmitError(l10n, formState.submitError!),
                    style: const TextStyle(color: AppColors.expenseRed),
                  ),
                ),
                const SizedBox(height: 16),
              ],

              // 6. Save Button (disabled while submitting or if amount invalid)
              PressScale(
                enabled: !formState.isSubmitting,
                child: FilledButton(
                  key: const ValueKey('transaction_save_button'),
                  onPressed: formState.isSubmitting ? null : _onSave,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: formState.isSubmitting
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : Text(
                            isEdit
                                ? l10n.transactionFormScreenSaveChangesButton
                                : l10n.transactionFormScreenSaveNewButton,
                            style: const TextStyle(fontSize: 16),
                          ),
                  ),
                ),
              ),

              // 7. Edit mode delete section
              if (isEdit) ...[
                const SizedBox(height: 24),
                const Divider(),
                const SizedBox(height: 12),
                if (canDelete) ...[
                  // Today transaction: delete is allowed
                  PressScale(
                    enabled: !formState.isSubmitting,
                    child: OutlinedButton.icon(
                      key: const ValueKey('transaction_delete_button'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.expenseRed,
                        side: const BorderSide(color: AppColors.expenseRed),
                      ),
                      onPressed: formState.isSubmitting ? null : _onDelete,
                      icon: const Icon(Icons.delete_outline),
                      label: Text(
                        l10n.transactionFormScreenDeleteTransactionButton,
                      ),
                    ),
                  ),
                ] else ...[
                  // Older transaction: delete is blocked in UI (FR-03)
                  OutlinedButton.icon(
                    key: const ValueKey('transaction_delete_button_disabled'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Theme.of(context).disabledColor,
                    ),
                    onPressed: null,
                    icon: const Icon(Icons.lock_outline),
                    label: Text(l10n.transactionFormScreenDeleteLockedButton),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      const Icon(
                        Icons.info_outline,
                        size: 16,
                        color: AppColors.warningAmber,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          l10n.transactionFormScreenDeleteLockedNotice,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: AppColors.warningAmber),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// `.toggle-group`/`.toggle-option` pattern per style.css: equal-flex
/// segments, selected = burgundy fill. Mirrors SegmentedButton's selection
/// behavior/text so existing `find.text('Pemasukan')`-style test taps work.
class _TypeToggleGroup extends StatelessWidget {
  const _TypeToggleGroup({required this.selected, required this.onChanged});

  final db.TransactionType selected;
  final ValueChanged<db.TransactionType> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context)!;
    final options = [
      (
        db.TransactionType.expense,
        l10n.transactionFormScreenTypeExpenseLabel,
        Icons.arrow_upward,
      ),
      (
        db.TransactionType.income,
        l10n.transactionFormScreenTypeIncomeLabel,
        Icons.arrow_downward,
      ),
      (
        db.TransactionType.transfer,
        l10n.transactionFormScreenTypeTransferLabel,
        Icons.swap_horiz,
      ),
    ];
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: theme.brightness == Brightness.dark
            ? AppColors.darkSurface2
            : AppColors.lightSurface2,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          for (final (type, label, icon) in options)
            Expanded(
              child: InkWell(
                onTap: () => onChanged(type),
                borderRadius: BorderRadius.circular(10),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  decoration: BoxDecoration(
                    color: selected == type
                        ? AppColors.burgundy
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        icon,
                        size: 16,
                        color: selected == type
                            ? Colors.white
                            : theme.textTheme.bodySmall?.color,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        label,
                        style: AppTypography.mono(
                          fontSize: 12,
                          fontWeight: selected == type
                              ? FontWeight.w700
                              : FontWeight.w400,
                          color: selected == type
                              ? Colors.white
                              : theme.textTheme.bodySmall?.color,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
