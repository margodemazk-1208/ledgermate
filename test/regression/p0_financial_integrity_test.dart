// v1.5 P0 regression suite: each test reproduces a financial-integrity bug
// found in the v1.4.0 audit against the real Isar engine and asserts the
// corrected number. The "was" figures in comments are what v1.4.0 produced
// for the same inputs (measured with a throwaway probe before the fix).
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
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
import 'package:ledgermate/core/time/current_day_provider.dart';
import 'package:ledgermate/features/analytics/domain/analytics_models.dart';
import 'package:ledgermate/features/budget_engine/application/budget_providers.dart';
import 'package:ledgermate/features/notifications/application/pay_cycle_notification_hook.dart';
import 'package:ledgermate/features/onboarding/application/onboarding_providers.dart';
import 'package:ledgermate/features/onboarding/data/onboarding_repository.dart';
import 'package:ledgermate/features/pay_cycle/application/pay_cycle_providers.dart';
import 'package:ledgermate/features/pay_cycle/data/pay_cycle_repository.dart';
import 'package:ledgermate/features/settings/data/settings_repository.dart';
import 'package:ledgermate/features/transactions/data/transaction_repository.dart';
import 'package:ledgermate/features/wallets/data/wallet_repository.dart';

import '../features/onboarding/fake_onboarding_repository.dart';

MandatoryExpenseItem _expense(String name, int amount) => MandatoryExpenseItem()
  ..name = name
  ..amount = amount;

/// Keeps [provider] listened (Riverpod 3 pauses unlistened providers, so a
/// bare `.future` read never resolves) and waits for its first value. Isar
/// watch events arrive over a native port, hence real delays, not
/// pumpEventQueue.
Future<void> _waitForValue<T>(
  ProviderContainer container,
  ProviderListenable<AsyncValue<T>> provider,
) async {
  container.listen(provider, (_, _) {});
  for (var i = 0; i < 200 && !container.read(provider).hasValue; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(container.read(provider).hasValue, isTrue);
}

void main() {
  late Directory tempDir;
  late Isar isar;
  var instance = 0;

  setUpAll(() async {
    await Isar.initializeIsarCore(download: true);
  });

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('p0_regression_');
    instance++;
    isar = await openLedgerMateIsar(
      directory: tempDir.path,
      name: 'p0_regression_$instance',
    );
  });

  tearDown(() async {
    await isar.close(deleteFromDisk: true);
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<int> seedWallet({bool included = true, String name = 'Tunai'}) async {
    late int id;
    await isar.writeTxn(() async {
      id = await isar.wallets.put(
        Wallet()
          ..name = name
          ..icon = 'wallet'
          ..includeInDailyBudget = included
          ..createdAt = DateTime(2026, 1, instance % 28 + 1),
      );
    });
    return id;
  }

  Future<void> putTx({
    required db.TransactionType type,
    required int amount,
    required int walletId,
    required DateTime date,
  }) async {
    await isar.writeTxn(() async {
      await isar.transactions.put(
        db.Transaction()
          ..type = type
          ..amount = amount
          ..categoryId = 1
          ..walletId = walletId
          ..date = date
          ..createdAt = date,
      );
    });
  }

  Future<LocalProfile> profile() async =>
      (await isar.localProfiles.where().findFirst())!;

  group('P0-1 resume double-accrual race', () {
    Future<void> seedGoalProfile() async {
      await isar.writeTxn(() async {
        await isar.localProfiles.put(
          LocalProfile()
            ..incomeFrequency = IncomeFrequency.periodic
            ..onboardingComplete = true
            ..lastAccrualDate = DateTime(2026, 10, 27),
        );
        await isar.financialGoals.put(
          FinancialGoal()
            ..goalName = 'Laptop'
            ..targetAmount = 10000000
            ..currentAmount = 0
            ..targetDate = DateTime(2027, 6, 1)
            ..manualDailyAllocation = 20000,
        );
      });
    }

    test('two concurrent catch-ups for the same day credit a goal once '
        '(was 40,000)', () async {
      await seedGoalProfile();
      final now = DateTime(2026, 10, 28, 8);

      final results = await Future.wait([
        runDailyAccrualCatchUp(isar, referenceNow: now),
        runDailyAccrualCatchUp(isar, referenceNow: now),
      ]);

      final goal = await isar.financialGoals.where().findFirst();
      expect(goal!.currentAmount, 20000);
      expect(results.reduce((a, b) => a + b), 1);
    });

    test('the exact resume path (day rollover + listener-triggered run + a '
        'second caller) still credits each day once', () async {
      await seedGoalProfile();
      var fakeNow = DateTime(2026, 10, 27, 23);
      final container = ProviderContainer(
        overrides: [
          isarProvider.overrideWithValue(isar),
          systemClockProvider.overrideWithValue(() => fakeNow),
        ],
      );
      addTearDown(container.dispose);

      final runs = <Future<int>>[];
      container.listen<DateTime>(currentDayProvider, (prev, next) {
        if (prev != null && next != prev) {
          runs.add(runDailyAccrualCatchUp(isar, referenceNow: fakeNow));
        }
      });

      fakeNow = DateTime(2026, 10, 29, 8); // resumed two days later
      container.read(currentDayProvider.notifier).refresh();
      runs.add(runDailyAccrualCatchUp(isar, referenceNow: fakeNow));
      await Future.wait(runs);

      final goal = await isar.financialGoals.where().findFirst();
      expect(goal!.currentAmount, 40000); // Oct 28 + Oct 29, once each
      expect((await profile()).lastAccrualDate, DateTime(2026, 10, 29));
    });
  });

  group('P0-2 Mode B: days close only once they are over', () {
    late int walletId;

    Future<void> seedModeB({int carry = 100000}) async {
      walletId = await seedWallet();
      await isar.writeTxn(() async {
        await isar.localProfiles.put(
          LocalProfile()
            ..incomeFrequency = IncomeFrequency.daily
            ..onboardingComplete = true
            ..carryOverBalance = carry
            ..lastAccrualDate = DateTime(2026, 10, 27)
            ..carryOverClosedThrough = DateTime(2026, 10, 27)
            ..lastRolloverDate = DateTime(2026, 10, 27),
        );
      });
    }

    Future<int> homeSafeToday(DateTime now) async {
      final wallets = await isar.wallets.where().findAll();
      return computeDailyBudgetSummary(
        profile: await profile(),
        transactions: await isar.transactions.where().findAll(),
        goals: await isar.financialGoals.where().findAll(),
        includedWalletIds: wallets
            .where((w) => w.includeInDailyBudget)
            .map((w) => w.id)
            .toSet(),
        referenceNow: now,
      ).uangJajanAmanHariIni;
    }

    test('same-day catch-up leaves carry-over alone and Home counts today '
        'once (was carry 70,000 / Home 40,000)', () async {
      await seedModeB();
      await putTx(
        type: db.TransactionType.expense,
        amount: 30000,
        walletId: walletId,
        date: DateTime(2026, 10, 28, 9),
      );

      final now = DateTime(2026, 10, 28, 12);
      await runDailyAccrualCatchUp(isar, referenceNow: now);

      final p = await profile();
      expect(p.carryOverBalance, 100000);
      expect(p.carryOverClosedThrough, DateTime(2026, 10, 27));
      expect(await homeSafeToday(now), 70000);
    });

    test('bekel and expenses logged after the first run of the day reach '
        'tomorrow\'s carry-over', () async {
      await seedModeB();
      await putTx(
        type: db.TransactionType.expense,
        amount: 30000,
        walletId: walletId,
        date: DateTime(2026, 10, 28, 9),
      );
      await runDailyAccrualCatchUp(isar, referenceNow: DateTime(2026, 10, 28));

      // Logged later the same day — v1.4.0 never folded these in.
      await putTx(
        type: db.TransactionType.income,
        amount: 50000,
        walletId: walletId,
        date: DateTime(2026, 10, 28, 17),
      );
      await putTx(
        type: db.TransactionType.expense,
        amount: 20000,
        walletId: walletId,
        date: DateTime(2026, 10, 28, 19),
      );

      await runDailyAccrualCatchUp(isar, referenceNow: DateTime(2026, 10, 29));

      final p = await profile();
      expect(p.carryOverBalance, 100000 - 30000 + 50000 - 20000);
      expect(p.carryOverClosedThrough, DateTime(2026, 10, 28));
    });

    test('the transition preview does not replay days the job already '
        'closed, even with a stale lastRolloverDate', () async {
      final wallet = Wallet()
        ..id = 1
        ..name = 'Tunai'
        ..includeInDailyBudget = true
        ..createdAt = DateTime(2026, 1, 1);
      final p = LocalProfile()
        ..incomeFrequency = IncomeFrequency.daily
        ..carryOverBalance = 70000
        ..carryOverClosedThrough = DateTime(2026, 10, 28)
        ..lastRolloverDate = DateTime(2026, 10, 25);

      final carry = computeModeBYesterdayCarryOver(
        profile: p,
        transactions: [
          db.Transaction()
            ..type = db.TransactionType.expense
            ..amount = 30000
            ..walletId = 1
            ..date = DateTime(2026, 10, 27, 9),
        ],
        wallets: [wallet],
        goals: const [],
        referenceNow: DateTime(2026, 10, 29),
      );

      expect(carry, 70000);
    });

    test('after a transition, the next day closes only that day', () async {
      await seedModeB(carry: 0);
      final repo = PayCycleRepository(
        isar,
        const NoOpPayCycleNotificationHook(),
      );
      await repo.completeModeBTransition(
        carryOverBalance: 100000,
        todayMandatoryExpenses: [_expense('Ojek', 10000)],
        referenceNow: DateTime(2026, 10, 28, 7),
      );
      expect((await profile()).carryOverClosedThrough, DateTime(2026, 10, 27));

      await putTx(
        type: db.TransactionType.expense,
        amount: 25000,
        walletId: walletId,
        date: DateTime(2026, 10, 28, 12),
      );
      await runDailyAccrualCatchUp(isar, referenceNow: DateTime(2026, 10, 29));

      expect((await profile()).carryOverBalance, 100000 - 10000 - 25000);
    });

    test('upgrade from v1.4 (no cursor yet) resumes after lastAccrualDate '
        'without re-closing it', () async {
      walletId = await seedWallet();
      await isar.writeTxn(() async {
        await isar.localProfiles.put(
          LocalProfile()
            ..incomeFrequency = IncomeFrequency.daily
            ..onboardingComplete = true
            ..carryOverBalance =
                80000 // v1.4 already closed Oct 27 into this
            ..lastAccrualDate = DateTime(2026, 10, 27),
        );
      });
      await putTx(
        type: db.TransactionType.expense,
        amount: 5000,
        walletId: walletId,
        date: DateTime(2026, 10, 27, 10),
      );

      await runDailyAccrualCatchUp(isar, referenceNow: DateTime(2026, 10, 28));

      final p = await profile();
      expect(p.carryOverBalance, 80000); // Oct 27 not subtracted again
      expect(p.carryOverClosedThrough, DateTime(2026, 10, 27));
    });
  });

  group('P0-3 M22 mandatory expenses follow the active mode', () {
    Future<void> seedModeA() async {
      await isar.writeTxn(() async {
        await isar.localProfiles.put(
          LocalProfile()
            ..incomeFrequency = IncomeFrequency.periodic
            ..onboardingComplete = true
            ..fixedSalary = 3000000,
        );
        await isar.payCycles.put(
          PayCycle()
            ..startDate = DateTime(2026, 9, 1)
            ..paydayDate = DateTime(2026, 10, 1)
            ..fixedSalary = 3000000,
        );
        await isar.payCycles.put(
          PayCycle()
            ..startDate = DateTime(2026, 10, 1)
            ..paydayDate = DateTime(2026, 10, 31)
            ..fixedSalary = 3000000,
        );
      });
    }

    Future<int> modeAHome(DateTime now) async {
      final cycles = await isar.payCycles.where().findAll();
      return computeDailyBudgetSummary(
        profile: await profile(),
        latestCycle: sortCyclesNewestFirst(cycles).first,
        transactions: const [],
        goals: const [],
        referenceNow: now,
      ).uangJajanAmanHariIni;
    }

    test('a Settings edit in Mode A lands on the active cycle and lowers the '
        'budget (was unchanged at 103,448)', () async {
      await seedModeA();
      final now = DateTime(2026, 10, 2);
      expect(await modeAHome(now), 103448); // 3,000,000 / 29

      await SettingsRepository(isar).addMandatoryExpense('Kos', 1500000);

      expect(await modeAHome(now), 51724); // 1,500,000 / 29
      final cycles = sortCyclesNewestFirst(
        await isar.payCycles.where().findAll(),
      );
      expect(cycles.first.mandatoryExpenses.single.amount, 1500000);
      expect(cycles.last.mandatoryExpenses, isEmpty); // history untouched
      expect((await profile()).mandatoryExpenses, isEmpty);
    });

    test('update and delete in Mode A edit the active cycle', () async {
      await seedModeA();
      final repo = SettingsRepository(isar);
      await repo.addMandatoryExpense('Kos', 1500000);
      await repo.addMandatoryExpense('Internet', 300000);
      await repo.updateMandatoryExpense(0, 'Kos', 1400000);
      await repo.deleteMandatoryExpense(1);

      final active = sortCyclesNewestFirst(
        await isar.payCycles.where().findAll(),
      ).first;
      expect(active.mandatoryExpenses.single.name, 'Kos');
      expect(active.mandatoryExpenses.single.amount, 1400000);
    });

    test('Mode B still edits the profile list', () async {
      await isar.writeTxn(() async {
        await isar.localProfiles.put(
          LocalProfile()
            ..incomeFrequency = IncomeFrequency.daily
            ..onboardingComplete = true,
        );
      });
      await SettingsRepository(isar).addMandatoryExpense('Ojek', 15000);
      expect((await profile()).mandatoryExpenses.single.amount, 15000);
    });

    test('watchMandatoryExpenses shows the list the budget reads', () async {
      await seedModeA();
      final repo = SettingsRepository(isar);
      final emissions = <List<int>>[];
      final sub = repo.watchMandatoryExpenses().listen(
        (list) => emissions.add(list.map((e) => e.amount).toList()),
      );
      addTearDown(sub.cancel);
      await pumpEventQueue();

      await repo.addMandatoryExpense('Kos', 1500000);
      await pumpEventQueue();

      expect(emissions.first, isEmpty);
      expect(emissions.last, [1500000]);
    });

    test(
      'the transition form starts pre-filled instead of wiping the list',
      () async {
        await seedModeA();
        await SettingsRepository(isar).addMandatoryExpense('Kos', 1500000);

        final container = ProviderContainer(
          overrides: [
            isarProvider.overrideWithValue(isar),
            systemClockProvider.overrideWithValue(() => DateTime(2026, 10, 31)),
          ],
        );
        addTearDown(container.dispose);
        await _waitForValue(container, budgetProfileStreamProvider);
        await _waitForValue(container, budgetLatestPayCycleStreamProvider);
        container.listen(payCycleTransitionNotifierProvider, (_, _) {});

        final state = container.read(payCycleTransitionNotifierProvider);
        expect(state.mandatoryExpenses.single.name, 'Kos');
        expect(state.mandatoryExpenses.single.amount, 1500000);
      },
    );

    test('Mode B transition form starts with today\'s list', () async {
      await isar.writeTxn(() async {
        await isar.localProfiles.put(
          LocalProfile()
            ..incomeFrequency = IncomeFrequency.daily
            ..onboardingComplete = true
            ..mandatoryExpenses = [_expense('Ojek', 15000)],
        );
      });

      final container = ProviderContainer(
        overrides: [isarProvider.overrideWithValue(isar)],
      );
      addTearDown(container.dispose);
      await _waitForValue(container, budgetProfileStreamProvider);
      container.listen(payCycleTransitionNotifierProvider, (_, _) {});

      final state = container.read(payCycleTransitionNotifierProvider);
      expect(state.todayMandatoryExpenses.single.amount, 15000);
    });
  });

  group('P0-4 completed goals and clamping', () {
    test('a fulfilled goal with a manual allocation reserves nothing '
        '(was 20,000/day)', () {
      expect(
        calculateGoalDailyAllocation(
          targetAmount: 100000,
          currentAmount: 100000,
          targetDate: DateTime(2027, 1, 1),
          today: DateTime(2026, 10, 28),
          manualDailyAllocation: 20000,
        ),
        0,
      );
    });

    test('a manual allocation larger than what is missing reserves only the '
        'missing amount', () {
      expect(
        calculateGoalDailyAllocation(
          targetAmount: 100000,
          currentAmount: 95000,
          targetDate: DateTime(2027, 1, 1),
          today: DateTime(2026, 10, 28),
          manualDailyAllocation: 20000,
        ),
        5000,
      );
    });

    test(
      'accrual stops exactly at the target (was 115,000 of 100,000)',
      () async {
        await isar.writeTxn(() async {
          await isar.localProfiles.put(
            LocalProfile()
              ..incomeFrequency = IncomeFrequency.periodic
              ..onboardingComplete = true
              ..lastAccrualDate = DateTime(2026, 10, 27),
          );
          await isar.financialGoals.put(
            FinancialGoal()
              ..goalName = 'Sepatu'
              ..targetAmount = 100000
              ..currentAmount = 95000
              ..targetDate = DateTime(2027, 1, 1)
              ..manualDailyAllocation = 20000,
          );
        });

        await runDailyAccrualCatchUp(
          isar,
          referenceNow: DateTime(2026, 10, 30),
        );

        final goal = await isar.financialGoals.where().findFirst();
        expect(goal!.currentAmount, 100000);
      },
    );
  });

  group('P0-5 cycle dates and calendar math', () {
    test('onboarding and transitions store cycle starts at midnight', () async {
      await OnboardingRepository(isar).completeOnboarding(
        incomeFrequency: IncomeFrequency.periodic,
        incomeIntervalType: IncomeIntervalType.monthly,
        nextPaydayDate: DateTime(2026, 11, 1),
        initialIncomeAmount: 3000000,
        mandatoryExpenses: const [],
        referenceNow: DateTime(2026, 10, 1, 14, 30),
      );
      await PayCycleRepository(
        isar,
        const NoOpPayCycleNotificationHook(),
      ).completeModeATransition(
        fixedSalary: 3000000,
        nextPaydayDate: DateTime(2026, 12, 1),
        mandatoryExpenses: const [],
        referenceNow: DateTime(2026, 11, 1, 16, 45),
      );

      final starts = (await isar.payCycles.where().findAll())
          .map((c) => c.startDate)
          .toSet();
      expect(starts, {DateTime(2026, 10, 1), DateTime(2026, 11, 1)});
    });

    test('an expense dated (midnight) on a cycle\'s first day is filed under '
        'that cycle (was the previous one)', () async {
      await OnboardingRepository(isar).completeOnboarding(
        incomeFrequency: IncomeFrequency.periodic,
        incomeIntervalType: IncomeIntervalType.monthly,
        nextPaydayDate: DateTime(2026, 11, 1),
        initialIncomeAmount: 3000000,
        mandatoryExpenses: const [],
        referenceNow: DateTime(2026, 10, 1, 9),
      );
      await PayCycleRepository(
        isar,
        const NoOpPayCycleNotificationHook(),
      ).completeModeATransition(
        fixedSalary: 3000000,
        nextPaydayDate: DateTime(2026, 12, 1),
        mandatoryExpenses: const [],
        referenceNow: DateTime(2026, 11, 1, 14, 30),
      );
      final newCycleId = sortCyclesNewestFirst(
        await isar.payCycles.where().findAll(),
      ).first.id;

      final tx = await TransactionRepository(isar).saveTransaction(
        type: db.TransactionType.expense,
        amount: 5000,
        categoryId: 1,
        date: DateTime(2026, 11, 1),
      );

      expect(tx.payCycleId, newCycleId);
    });

    test('repairPayCycleAssignments normalizes legacy starts and re-files '
        'mis-attributed transactions, once', () async {
      late int oldId;
      late int newId;
      late int misfiledId;
      late int correctId;
      await isar.writeTxn(() async {
        await isar.localProfiles.put(
          LocalProfile()
            ..incomeFrequency = IncomeFrequency.periodic
            ..onboardingComplete = true,
        );
        oldId = await isar.payCycles.put(
          PayCycle()
            ..startDate = DateTime(2026, 9, 1, 10, 15)
            ..paydayDate = DateTime(2026, 10, 1),
        );
        newId = await isar.payCycles.put(
          PayCycle()
            ..startDate = DateTime(2026, 10, 1, 14, 30)
            ..paydayDate = DateTime(2026, 11, 1),
        );
        misfiledId = await isar.transactions.put(
          db.Transaction()
            ..type = db.TransactionType.expense
            ..amount = 5000
            ..categoryId = 1
            ..walletId = 1
            ..date = DateTime(2026, 10, 1)
            ..payCycleId = oldId, // what v1.4 wrote
        );
        correctId = await isar.transactions.put(
          db.Transaction()
            ..type = db.TransactionType.expense
            ..amount = 7000
            ..categoryId = 1
            ..walletId = 1
            ..date = DateTime(2026, 9, 20)
            ..payCycleId = oldId,
        );
      });

      await repairPayCycleAssignments(isar);

      final cycles = await isar.payCycles.where().findAll();
      expect(
        cycles.every((c) => c.startDate == normalizeDate(c.startDate)),
        isTrue,
      );
      expect((await isar.transactions.get(misfiledId))!.payCycleId, newId);
      expect((await isar.transactions.get(correctId))!.payCycleId, oldId);

      // Gate closed: a later manual reassignment is not overwritten.
      await isar.writeTxn(() async {
        final tx = (await isar.transactions.get(correctId))!..payCycleId = 999;
        await isar.transactions.put(tx);
      });
      await repairPayCycleAssignments(isar);
      expect((await isar.transactions.get(correctId))!.payCycleId, 999);
    });

    test('calendar helpers count calendar days and roll over months/years', () {
      expect(
        calendarDaysBetween(DateTime(2026, 10, 28, 23), DateTime(2026, 10, 29)),
        1,
      );
      expect(
        calendarDaysBetween(DateTime(2026, 12, 31), DateTime(2027, 1, 1)),
        1,
      );
      expect(
        calendarDaysBetween(DateTime(2026, 3, 1), DateTime(2026, 2, 1)),
        -28,
      );
      expect(
        addCalendarDays(DateTime(2026, 1, 31, 15), 1),
        DateTime(2026, 2, 1),
      );
      expect(addCalendarDays(DateTime(2026, 3, 1), -1), DateTime(2026, 2, 28));
    });

    test('analytics ranges include the final instant of the last day', () {
      final range = AnalyticsCalculationEngine.getDateRange(
        PeriodFilter.daily,
        DateTime(2026, 10, 28, 12),
      );
      expect(
        range.contains(DateTime(2026, 10, 28, 23, 59, 59, 999, 500)),
        isTrue,
      );
      expect(range.contains(DateTime(2026, 10, 29)), isFalse);
    });
  });

  group('P0-6 transfers, createdAt and re-entrancy', () {
    Future<(int, int)> seedTwoWallets() async {
      await isar.writeTxn(() async {
        await isar.localProfiles.put(
          LocalProfile()
            ..incomeFrequency = IncomeFrequency.periodic
            ..onboardingComplete = true,
        );
        await isar.payCycles.put(
          PayCycle()
            ..startDate = DateTime(2026, 10, 1)
            ..paydayDate = DateTime(2026, 11, 1),
        );
      });
      final a = await seedWallet(name: 'A');
      final b = await seedWallet(name: 'B');
      return (a, b);
    }

    test('a transfer is stamped with createdAt and its pay cycle '
        '(was null/null)', () async {
      final (a, b) = await seedTwoWallets();
      final cycleId = (await isar.payCycles.where().findFirst())!.id;

      final tx = await WalletRepository(isar).transfer(
        sourceWalletId: a,
        targetWalletId: b,
        amount: 1000,
        date: DateTime(2026, 10, 5),
      );

      expect(tx.createdAt, isNotNull);
      expect(tx.payCycleId, cycleId);
    });

    test('editing a legacy transfer (no createdAt) keeps it non-deletable '
        'instead of stamping "now"', () async {
      final (a, b) = await seedTwoWallets();
      late int legacyId;
      await isar.writeTxn(() async {
        legacyId = await isar.transactions.put(
          db.Transaction()
            ..type = db.TransactionType.transfer
            ..amount = 1000
            ..categoryId = 0
            ..walletId = a
            ..transferPeerWalletId = b
            ..date = DateTime(2026, 10, 5),
        );
      });

      final repo = TransactionRepository(isar);
      final now = DateTime.now();
      await repo.saveTransaction(
        id: legacyId,
        type: db.TransactionType.transfer,
        amount: 2000,
        categoryId: 0,
        date: DateTime(now.year, now.month, now.day), // re-dated to today
        walletId: a,
        transferPeerWalletId: b,
      );

      final edited = (await isar.transactions.get(legacyId))!;
      expect(edited.createdAt, DateTime(2026, 10, 5));
      await expectLater(
        repo.deleteTransaction(legacyId),
        throwsA(isA<TransactionDeleteRestrictedException>()),
      );
    });

    test(
      'double-tapping onboarding Finish completes onboarding once',
      () async {
        final fake = FakeOnboardingRepository();
        final container = ProviderContainer(
          overrides: [onboardingRepositoryProvider.overrideWithValue(fake)],
        );
        addTearDown(container.dispose);
        final notifier = container.read(onboardingWizardProvider.notifier)
          ..selectFrequency(IncomeFrequency.daily)
          ..setInitialIncomeAmount(50000);

        final results = await Future.wait([
          notifier.submit(),
          notifier.submit(),
        ]);

        expect(fake.completedCalls.length, 1);
        expect(results.where((r) => r).length, 1);
      },
    );
  });
}
