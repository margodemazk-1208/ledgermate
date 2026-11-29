// v1.5 P0 regression tests for TransactionFormScreen: the transfer target
// picker, system-category visibility, and FR-03 delete-button eligibility.
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ledgermate/core/database/isar_provider.dart';
import 'package:ledgermate/core/database/transaction.dart' as db;
import 'package:ledgermate/core/database/wallet.dart';
import 'package:ledgermate/core/l10n/app_localizations.dart';
import 'package:ledgermate/features/transactions/application/transaction_providers.dart';
import 'package:ledgermate/features/transactions/presentation/transaction_form_screen.dart';
import 'package:ledgermate/features/wallets/application/wallet_providers.dart';

import '../wallets/fake_wallet_repository.dart';
import 'fake_transaction_repository.dart';

Widget _app({
  required FakeTransactionRepository txRepo,
  required FakeWalletRepository walletRepo,
  db.Transaction? transaction,
}) {
  return ProviderScope(
    overrides: [
      transactionRepositoryProvider.overrideWithValue(txRepo),
      walletRepositoryProvider.overrideWithValue(walletRepo),
    ],
    child: MaterialApp(
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('id')],
      home: TransactionFormScreen(transaction: transaction),
    ),
  );
}

void main() {
  late FakeTransactionRepository txRepo;
  late FakeWalletRepository walletRepo;

  setUp(() {
    txRepo = FakeTransactionRepository();
    walletRepo = FakeWalletRepository(
      initialWallets: [
        Wallet()
          ..id = 1
          ..name = 'Tunai'
          ..includeInDailyBudget = true,
        Wallet()
          ..id = 2
          ..name = 'Bank'
          ..includeInDailyBudget = true,
      ],
    );
  });

  tearDown(() => txRepo.dispose());

  testWidgets('a transfer saves with the target the picker shows, without '
      'touching it (was rejected as "invalid transfer")', (tester) async {
    await tester.pumpWidget(_app(txRepo: txRepo, walletRepo: walletRepo));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Transfer'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('transaction_amount_field')),
      '25000',
    );
    await tester.pumpAndSettle();

    await tester.ensureVisible(
      find.byKey(const ValueKey('transaction_save_button')),
    );
    await tester.tap(find.byKey(const ValueKey('transaction_save_button')));
    await tester.pumpAndSettle();

    expect(txRepo.savedCalls, hasLength(1));
    final saved = txRepo.savedCalls.single;
    expect(saved.type, db.TransactionType.transfer);
    expect(saved.walletId, 1);
    expect(saved.transferPeerWalletId, 2);
  });

  testWidgets('the expense category picker hides system categories', (
    tester,
  ) async {
    await tester.pumpWidget(_app(txRepo: txRepo, walletRepo: walletRepo));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('transaction_category_picker')));
    await tester.pumpAndSettle();

    // Scoped to menu items: "Pemasukan" is also the income type toggle label.
    Finder menuItem(String label) => find.descendant(
      of: find.byType(DropdownMenuItem<int>),
      matching: find.text(label),
    );
    expect(menuItem('Makan'), findsWidgets);
    expect(menuItem(systemIncomeCategoryName), findsNothing);
  });

  group('delete button follows createdAt, not the editable date', () {
    final today = DateTime.now();
    final yesterday = today.subtract(const Duration(days: 1));

    db.Transaction tx({required DateTime date, required DateTime createdAt}) {
      return db.Transaction()
        ..id = 77
        ..type = db.TransactionType.expense
        ..amount = 10000
        ..categoryId = 1
        ..walletId = 1
        ..date = date
        ..createdAt = createdAt;
    }

    testWidgets('an old row re-dated to today shows no delete button', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          txRepo: txRepo,
          walletRepo: walletRepo,
          transaction: tx(date: today, createdAt: yesterday),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('transaction_delete_button')),
        findsNothing,
      );
    });

    testWidgets('a row created today but back-dated shows the delete button', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          txRepo: txRepo,
          walletRepo: walletRepo,
          transaction: tx(date: yesterday, createdAt: today),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('transaction_delete_button')),
        findsOneWidget,
      );
    });
  });
}
