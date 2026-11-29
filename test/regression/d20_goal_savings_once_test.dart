// v1.5 D20 regression suite: goal savings must leave the budget exactly
// once. Each scenario runs the real accrual job + real budget formula
// against real Isar, day by day.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:ledgermate/core/accrual/daily_accrual_service.dart';
import 'package:ledgermate/core/database/financial_goal.dart';
import 'package:ledgermate/core/database/isar_provider.dart';
import 'package:ledgermate/core/database/local_profile.dart';
import 'package:ledgermate/core/database/pay_cycle.dart';
import 'package:ledgermate/core/database/transaction.dart' as db;
import 'package:ledgermate/core/database/wallet.dart';
import 'package:ledgermate/core/formulas/daily_budget_formulas.dart';
import 'package:ledgermate/features/budget_engine/application/budget_providers.dart';
import 'package:ledgermate/features/notifications/application/pay_cycle_notification_hook.dart';
import 'package:ledgermate/features/pay_cycle/data/pay_cycle_repository.dart';

void main() {
  late Directory tempDir;
  late Isar isar;
  late int walletId;
  var instance = 0;

  setUpAll(() async {
    await Isar.initializeIsarCore(download: true);
  });

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('d20_regression_');
    instance++;
    isar = await openLedgerMateIsar(
      directory: tempDir.path,
      name: 'd20_regression_$instance',
    );
    await isar.writeTxn(() async {
      walletId = await isar.wallets.put(
        Wallet()
          ..name = 'Tunai'
          ..icon = 'wallet'
          ..includeInDailyBudget = true
          ..createdAt = DateTime(2026, 1, 1),
      );
    });
  });

  tearDown(() async {
    await isar.close(deleteFromDisk: true);
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<LocalProfile> profile() async =>
      (await isar.localProfiles.where().findFirst())!;

  Future<DailyBudgetSummary> summaryAt(DateTime now) async {
    final cycles = await isar.payCycles.where().findAll();
    return computeDailyBudgetSummary(
      profile: await profile(),
      latestCycle: cycles.isEmpty ? null : sortCyclesNewestFirst(cycles).first,
      transactions: await isar.transactions.where().findAll(),
      goals: await isar.financialGoals.where().findAll(),
      includedWalletIds: {walletId},
      referenceNow: now,
    );
  }

  Future<void> spend(int amount, DateTime at) async {
    final cycles = sortCyclesNewestFirst(
      await isar.payCycles.where().findAll(),
    );
    await isar.writeTxn(() async {
      await isar.transactions.put(
        db.Transaction()
          ..type = db.TransactionType.expense
          ..amount = amount
          ..categoryId = 1
          ..walletId = walletId
          ..date = at
          ..createdAt = at
          ..payCycleId = pickCycleIdForDate(cycles, at),
      );
    });
  }

  Future<int> totalSpent() async {
    final txs = await isar.transactions.where().findAll();
    return txs
        .where((t) => t.type == db.TransactionType.expense)
        .fold<int>(0, (s, t) => s + t.amount);
  }

  Future<int> totalInGoals() async {
    final goals = await isar.financialGoals.where().findAll();
    return goals.fold<int>(0, (s, g) => s + g.currentAmount);
  }

  Future<void> seedModeA({
    required int salary,
    required DateTime start,
    required DateTime payday,
  }) async {
    await isar.writeTxn(() async {
      await isar.localProfiles.put(
        LocalProfile()
          ..incomeFrequency = IncomeFrequency.periodic
          ..onboardingComplete = true
          ..fixedSalary = salary
          ..nextPaydayDate = payday
          ..lastAccrualDate = addCalendarDays(start, -1),
      );
      await isar.payCycles.put(
        PayCycle()
          ..startDate = start
          ..paydayDate = payday
          ..fixedSalary = salary,
      );
    });
  }

  group('Mode A: a full cycle never hands out more than the income', () {
    Future<void> runCycleSpendingFullAllowance(DateTime start, int days) async {
      for (var i = 0; i < days; i++) {
        final day = addCalendarDays(start, i);
        final noon = DateTime(day.year, day.month, day.day, 12);
        await runDailyAccrualCatchUp(isar, referenceNow: noon);
        final allowance = (await summaryAt(noon)).uangJajanAmanHariIni;
        if (allowance > 0) await spend(allowance, noon);
      }
    }

    test('manual allocation: spending + goal savings == salary '
        '(was 3,290,000 of 3,000,000)', () async {
      final start = DateTime(2026, 10, 1);
      await seedModeA(
        salary: 3000000,
        start: start,
        payday: DateTime(2026, 10, 31),
      );
      await isar.writeTxn(() async {
        await isar.financialGoals.put(
          FinancialGoal()
            ..goalName = 'Laptop'
            ..targetAmount = 20000000
            ..targetDate = DateTime(2027, 12, 1)
            ..manualDailyAllocation = 10000,
        );
      });

      await runCycleSpendingFullAllowance(start, 30);

      expect(await totalInGoals(), 300000);
      expect(await totalSpent() + await totalInGoals(), 3000000);
    });

    test('auto allocation + a goal completing mid-cycle still balances to '
        'the salary', () async {
      final start = DateTime(2026, 10, 1);
      await seedModeA(
        salary: 2500000,
        start: start,
        payday: DateTime(2026, 10, 31),
      );
      await isar.writeTxn(() async {
        await isar.financialGoals.putAll([
          FinancialGoal()
            ..goalName = 'Sepatu'
            ..targetAmount = 333333
            ..targetDate = DateTime(2026, 10, 12), // completes mid-cycle
          FinancialGoal()
            ..goalName = 'Dana Darurat'
            ..targetAmount = 5000000
            ..currentAmount = 1000000
            ..targetDate = DateTime(2027, 3, 1),
        ]);
      });

      await runCycleSpendingFullAllowance(start, 30);

      final goals = await isar.financialGoals.where().findAll();
      final credited =
          goals.fold<int>(0, (s, g) => s + g.currentAmount) -
          1000000; // pre-existing balance is not cycle money
      expect(
        goals.firstWhere((g) => g.goalName == 'Sepatu').currentAmount,
        333333,
      );
      expect(await totalSpent() + credited, 2500000);
    });

    test('the cycle tracks what accrual moved, and Home shows that amount '
        'as today\'s reserve', () async {
      final start = DateTime(2026, 10, 1);
      await seedModeA(
        salary: 3000000,
        start: start,
        payday: DateTime(2026, 10, 31),
      );
      await isar.writeTxn(() async {
        await isar.financialGoals.put(
          FinancialGoal()
            ..goalName = 'Motor'
            ..targetAmount = 1000000
            ..targetDate = DateTime(2026, 10, 11), // 10 days from Oct 1
        );
      });

      final day1 = DateTime(2026, 10, 1, 9);
      await runDailyAccrualCatchUp(isar, referenceNow: day1);
      final s1 = await summaryAt(day1);
      // ceil(1,000,000 / 10) credited; recomputing from the new balance
      // would say ceil(900,000 / 10) = 90,000.
      expect(s1.dailySavingsReserve, 100000);
      expect(s1.modeA!.remainingBalance, 3000000);

      final day2 = DateTime(2026, 10, 2, 9);
      await runDailyAccrualCatchUp(isar, referenceNow: day2);
      final s2 = await summaryAt(day2);
      final cycle = (await isar.payCycles.where().findFirst())!;
      expect(cycle.goalAccrualTotal, 100000 + 100000);
      // Yesterday's credit is out of the pool; today's is the reserve.
      expect(s2.modeA!.remainingBalance, 3000000 - 100000);
      expect(s2.dailySavingsReserve, 100000);
    });

    test('a transition after today\'s accrual does not charge that credit to '
        'the new cycle', () async {
      final start = DateTime(2026, 10, 1);
      await seedModeA(
        salary: 3000000,
        start: start,
        payday: DateTime(2026, 10, 31),
      );
      await isar.writeTxn(() async {
        await isar.financialGoals.put(
          FinancialGoal()
            ..goalName = 'Laptop'
            ..targetAmount = 20000000
            ..targetDate = DateTime(2027, 12, 1)
            ..manualDailyAllocation = 10000,
        );
        final p = (await isar.localProfiles.where().findFirst())!
          ..lastAccrualDate = DateTime(2026, 10, 30);
        await isar.localProfiles.put(p);
      });

      final paydayMorning = DateTime(2026, 10, 31, 8);
      await runDailyAccrualCatchUp(isar, referenceNow: paydayMorning);
      await PayCycleRepository(
        isar,
        const NoOpPayCycleNotificationHook(),
      ).completeModeATransition(
        fixedSalary: 3100000,
        nextPaydayDate: DateTime(2026, 11, 30),
        mandatoryExpenses: const [],
        referenceNow: DateTime(2026, 10, 31, 10),
      );

      final s = await summaryAt(DateTime(2026, 10, 31, 11));
      expect(s.modeA!.remainingBalance, 3100000);
      expect(s.dailySavingsReserve, 0);

      final next = DateTime(2026, 11, 1, 9);
      await runDailyAccrualCatchUp(isar, referenceNow: next);
      final s2 = await summaryAt(next);
      expect(s2.modeA!.remainingBalance, 3100000);
      expect(s2.dailySavingsReserve, 10000);
    });
  });

  group('Mode B: carry-over drops by what goals actually received', () {
    test('closing a day subtracts the credited amount, not a recomputed '
        'one', () async {
      await isar.writeTxn(() async {
        await isar.localProfiles.put(
          LocalProfile()
            ..incomeFrequency = IncomeFrequency.daily
            ..onboardingComplete = true
            ..carryOverBalance = 500000
            ..lastAccrualDate = DateTime(2026, 10, 27)
            ..carryOverClosedThrough = DateTime(2026, 10, 27),
        );
        await isar.financialGoals.put(
          FinancialGoal()
            ..goalName = 'Motor'
            ..targetAmount = 1000000
            ..targetDate = DateTime(2026, 11, 7), // 10 days from Oct 28
        );
      });

      final oct28 = DateTime(2026, 10, 28, 9);
      await runDailyAccrualCatchUp(isar, referenceNow: oct28);
      expect((await summaryAt(oct28)).dailySavingsReserve, 100000);

      await runDailyAccrualCatchUp(isar, referenceNow: DateTime(2026, 10, 29));
      // 500,000 - 100,000 credited on Oct 28 (a recompute would take 90,000).
      expect((await profile()).carryOverBalance, 400000);
    });
  });
}
