// Daily accrual/catch-up job (BR-03 goal auto-accrual; BR-01 Mode B
// carry-over advancement) — D18/M16 bug #1 & #4c, hardened in v1.5 P0.
//
// Before M16, `DailySavingsReserve` was subtracted from the displayed daily
// budget every day, but no code ever credited it to any goal's
// `currentAmount` (bug #1). Separately, Mode B's carry-over only ever
// advanced by a single day when the user manually visited the Pay Cycle
// Transition screen, silently dropping any day(s) the app wasn't opened
// (bug #4c).
//
// `runCatchUp()` is the single automatic engine for both, with two
// independent cursors because the two jobs close days at different times:
// - Goal accrual (`LocalProfile.lastAccrualDate`) runs THROUGH today: a
//   day's allocation is fixed the moment the day starts.
// - Mode B carry-over (`LocalProfile.carryOverClosedThrough`) only closes
//   days STRICTLY BEFORE today. Closing today early froze the carry-over
//   with whatever had been logged by the first app open, so later bekel and
//   expenses never reached it, and Home then subtracted today's spending a
//   second time on top of the already-closed balance.
//
// Concurrency: app resume used to start this job twice at once (the direct
// resume call plus the `currentDayProvider` listener). Both read the same
// stale cursor before either wrote, so every goal was credited twice. Runs
// are now serialized per Isar instance, and every write re-checks its
// cursor inside the write transaction, so even a racing caller that slips
// past the queue cannot apply the same day twice.
//
// Wired to run on every Isar open (`core/database/isar_provider.dart`) and
// on day rollover via `app.dart`.
import 'package:isar_community/isar.dart';

import '../budget_scope/budget_scope.dart';
import '../database/financial_goal.dart';
import '../database/isar_provider.dart'
    show pickCycleIdForDate, sortCyclesNewestFirst;
import '../database/local_profile.dart';
import '../database/pay_cycle.dart';
import '../database/transaction.dart';
import '../database/wallet.dart';
import '../formulas/daily_budget_formulas.dart';

class DailyAccrualService {
  DailyAccrualService(this._isar);

  final Isar _isar;

  /// Tail of the in-flight run per Isar instance name. Static because
  /// callers construct a fresh service per call (`runDailyAccrualCatchUp`).
  static final Map<String, Future<void>> _queueTails = {};

  /// Runs the catch-up for every day since the last processed day, up to
  /// and including [referenceNow]'s calendar day for goals (and up to the
  /// day before for Mode B carry-over). Idempotent and safe to call
  /// concurrently — overlapping calls are queued, never interleaved.
  ///
  /// Returns the number of calendar days of goal accrual actually applied
  /// (0 if already up to date, no profile, or onboarding incomplete).
  Future<int> runCatchUp({DateTime? referenceNow}) {
    final now = referenceNow ?? DateTime.now();
    final key = _isar.name;
    final previous = _queueTails[key] ?? Future<void>.value();

    final run = previous.then((_) => _runCatchUpExclusive(now));

    // The queue tail must never complete with an error, or one failed run
    // would poison every later run queued behind it.
    final tail = run.then<void>((_) {}, onError: (Object _) {});
    _queueTails[key] = tail;
    tail.whenComplete(() {
      if (identical(_queueTails[key], tail)) _queueTails.remove(key);
    });

    return run;
  }

  Future<int> _runCatchUpExclusive(DateTime now) async {
    final today = normalizeDate(now);
    final yesterday = addCalendarDays(today, -1);

    final profile = await _isar.localProfiles.where().findFirst();
    if (profile == null || !profile.onboardingComplete) return 0;

    final isModeB = profile.incomeFrequency == IncomeFrequency.daily;

    if (profile.lastAccrualDate == null) {
      // Pre-M16 upgrade: seed to today WITHOUT retroactively accruing for an
      // unknown historical gap. Fresh onboarding never reaches this branch —
      // `completeOnboarding()` seeds lastAccrualDate to yesterday.
      await _isar.writeTxn(() async {
        final p = await _isar.localProfiles.where().findFirst();
        if (p == null || p.lastAccrualDate != null) return;
        p.lastAccrualDate = today;
        if (isModeB) {
          p.carryOverClosedThrough ??= _legacyCarrySeed(p, yesterday);
        }
        await _isar.localProfiles.put(p);
      });
      return 0;
    }

    final goalCursor = normalizeDate(profile.lastAccrualDate!);
    DateTime? carryCursor;
    if (isModeB) {
      carryCursor = profile.carryOverClosedThrough != null
          ? normalizeDate(profile.carryOverClosedThrough!)
          : _upgradeCarrySeed(profile);
    }

    var cursor = addCalendarDays(goalCursor, 1);
    if (carryCursor != null) {
      final carryStart = addCalendarDays(carryCursor, 1);
      if (carryStart.isBefore(cursor)) cursor = carryStart;
    }

    var goalDaysProcessed = 0;
    while (!cursor.isAfter(today)) {
      final accruedGoals = await _processDay(
        day: cursor,
        today: today,
        carrySeed: carryCursor,
      );
      if (accruedGoals) goalDaysProcessed++;
      cursor = addCalendarDays(cursor, 1);
    }

    // Nothing to close, but a Mode B profile still needs its cursor
    // persisted so the transition screen stops falling back to the legacy
    // lastRolloverDate heuristic.
    if (isModeB && profile.carryOverClosedThrough == null) {
      await _isar.writeTxn(() async {
        final p = await _isar.localProfiles.where().findFirst();
        if (p == null || p.carryOverClosedThrough != null) return;
        p.carryOverClosedThrough = carryCursor;
        await _isar.localProfiles.put(p);
      });
    }

    return goalDaysProcessed;
  }

  /// Applies whichever of the two jobs is still pending for [day], inside a
  /// single write transaction. Returns whether goal accrual was applied.
  Future<bool> _processDay({
    required DateTime day,
    required DateTime today,
    required DateTime? carrySeed,
  }) {
    return _isar.writeTxn(() async {
      final profile = await _isar.localProfiles.where().findFirst();
      if (profile == null) return false;

      final goals = await _isar.financialGoals.where().findAll();

      // --- BR-03: Goal auto-accrual (through today) ---
      // Re-checked here, not trusted from the caller's earlier read: a
      // concurrent run may have already applied this day.
      final goalsDoneThrough = profile.lastAccrualDate == null
          ? null
          : normalizeDate(profile.lastAccrualDate!);
      final goalsPending =
          goalsDoneThrough == null || day.isAfter(goalsDoneThrough);

      if (goalsPending) {
        var credited = 0;
        for (final goal in goals) {
          final allocation = calculateGoalDailyAllocation(
            targetAmount: goal.targetAmount,
            currentAmount: goal.currentAmount,
            targetDate: goal.targetDate,
            today: day,
            manualDailyAllocation: goal.manualDailyAllocation,
          );
          if (allocation <= 0) continue;
          // The formula already caps at the missing amount; capping again
          // here keeps a goal from overshooting even if that rule regresses.
          final missing = goal.targetAmount - goal.currentAmount;
          final applied = allocation > missing ? missing : allocation;
          goal.currentAmount += applied;
          credited += applied;
          await _isar.financialGoals.put(goal);
        }
        profile.lastAccrualDate = day;

        // D20: record what actually moved, so Home and the Mode B close
        // deduct exactly this amount, and Mode A can take it out of the
        // cycle's remaining balance on the following days.
        profile.goalCreditDate = day;
        profile.goalCreditAmount = credited;
        profile.goalCreditCycleId = null;
        if (profile.incomeFrequency == IncomeFrequency.periodic) {
          final cycles = sortCyclesNewestFirst(
            await _isar.payCycles.where().findAll(),
          );
          final cycleId = pickCycleIdForDate(cycles, day);
          profile.goalCreditCycleId = cycleId;
          if (cycleId != null && credited > 0) {
            final cycle = cycles.firstWhere((c) => c.id == cycleId);
            cycle.goalAccrualTotal += credited;
            await _isar.payCycles.put(cycle);
          }
        }
      }

      // --- BR-01 Mode B: close the day's leftover into carry-over ---
      if (profile.incomeFrequency == IncomeFrequency.daily &&
          day.isBefore(today)) {
        final closedThrough = profile.carryOverClosedThrough != null
            ? normalizeDate(profile.carryOverClosedThrough!)
            : carrySeed;
        if (closedThrough == null || day.isAfter(closedThrough)) {
          // Goal state here is post-accrual for [day] — the same state Home
          // used for that day's reserve, so the closed amount matches what
          // the user was shown.
          final goalInputs = [
            for (final g in goals)
              GoalAllocationInput(
                targetAmount: g.targetAmount,
                currentAmount: g.currentAmount,
                targetDate: g.targetDate,
                manualDailyAllocation: g.manualDailyAllocation,
              ),
          ];
          final wallets = await _isar.wallets.where().findAll();
          final transactions = await _isar.transactions.where().findAll();
          final creditDate = profile.goalCreditDate;
          final creditedReserve =
              creditDate != null && isSameCalendarDay(creditDate, day)
              ? profile.goalCreditAmount
              : null;

          profile.carryOverBalance = advanceModeBCarryOverOneDay(
            startingCarryOver: profile.carryOverBalance,
            day: day,
            transactions: transactions,
            includedWalletIds: includedWalletIdsFrom(wallets),
            mandatoryExpensesForDay: profile.mandatoryExpenses,
            goals: goalInputs,
            creditedReserve: creditedReserve,
          );
          profile.carryOverClosedThrough = day;
        }
      }

      await _isar.localProfiles.put(profile);
      return goalsPending;
    });
  }

  /// Seed for a Mode B profile that already ran the M16 job but predates
  /// [LocalProfile.carryOverClosedThrough]. The old job closed days
  /// INCLUSIVE of `lastAccrualDate`, so that day is already in the balance;
  /// re-closing it would double-count it. If that day is today, the old
  /// job's partial close of today cannot be unwound — the upgrade day alone
  /// may be off, and every day after it is closed correctly.
  static DateTime _upgradeCarrySeed(LocalProfile p) {
    return normalizeDate(p.lastAccrualDate!);
  }

  /// Seed for a pre-M16 Mode B profile whose carry-over was only ever
  /// advanced by the transition screen: a transition on day D stored the
  /// balance as of the START of D, so days are closed through D-1.
  static DateTime _legacyCarrySeed(LocalProfile p, DateTime yesterday) {
    if (p.lastRolloverDate == null) return yesterday;
    return addCalendarDays(p.lastRolloverDate!, -1);
  }
}

/// Convenience entrypoint used by `openLedgerMateIsar`, `app.dart` and tests.
Future<int> runDailyAccrualCatchUp(Isar isar, {DateTime? referenceNow}) {
  return DailyAccrualService(isar).runCatchUp(referenceNow: referenceNow);
}
