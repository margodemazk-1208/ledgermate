import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:isar_community/isar.dart';

import 'core/accrual/daily_accrual_service.dart';
import 'core/database/isar_provider.dart';
import 'core/l10n/app_localizations.dart';
import 'core/presentation/navigation/app_shell.dart';
import 'core/theme/theme_provider.dart';
import 'core/time/current_day_provider.dart';
import 'features/onboarding/application/onboarding_providers.dart';
import 'features/onboarding/presentation/onboarding_screen.dart';
import 'features/settings/application/settings_providers.dart';

/// Root widget: MaterialApp + theme wiring. M2 adds the boot-time
/// Onboarding/Home gate (FR-01: "Wajib selesai sebelum masuk Home") —
/// `main.dart` opens Isar before `runApp`, so `isarProvider` is always
/// available once this widget builds.
class LedgerMateApp extends ConsumerWidget {
  const LedgerMateApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeProvider);
    final appLocale = ref.watch(appLocaleProvider);
    return MaterialApp(
      title: 'LedgerMate',
      debugShowCheckedModeBanner: false,
      themeMode: themeMode,
      theme: ref.watch(lightThemeProvider),
      darkTheme: ref.watch(darkThemeProvider),
      locale: appLocale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const _DayRolloverObserver(child: _OnboardingGate()),
    );
  }
}

/// D18/M17 bug #4: "Today" never advanced if the app was resumed from the
/// background on a later calendar day — nothing previously re-checked the
/// wall-clock date on resume, only on a full cold restart. Wraps the whole
/// app body and forwards every `AppLifecycleState.resumed` event into
/// `currentDayProvider`'s notifier, which every date-dependent provider
/// (daily budget summary, cycle-transition-due check, etc) watches instead
/// of calling `DateTime.now()` inline — see `core/time/current_day_provider.dart`.
class _DayRolloverObserver extends ConsumerStatefulWidget {
  const _DayRolloverObserver({required this.child});

  final Widget child;

  @override
  ConsumerState<_DayRolloverObserver> createState() =>
      _DayRolloverObserverState();
}

class _DayRolloverObserverState extends ConsumerState<_DayRolloverObserver>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Accrual is NOT started here: if the day changed while backgrounded,
      // refresh() emits a new day and the listener in build() starts it.
      // Starting it here as well ran two catch-ups concurrently, which
      // credited every goal twice.
      ref.read(currentDayProvider.notifier).refresh();
    }
  }

  Future<void> _runAccrual() async {
    final Isar isar;
    try {
      isar = ref.read(isarProvider);
    } catch (_) {
      // isarProvider only throws when it was never overridden, i.e. widget
      // tests that don't wire a database — there is nothing to accrue.
      // (Riverpod 3 may wrap the UnimplementedError, so match broadly.)
      return;
    }
    try {
      final clock = ref.read(systemClockProvider);
      await runDailyAccrualCatchUp(isar, referenceNow: clock());
    } catch (error, stack) {
      // Surfaced through the global handler instead of swallowed: a failed
      // catch-up leaves goals and carry-over stale, which must be visible
      // in logs. The next rollover or cold start retries idempotently.
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'ledgermate accrual',
          context: ErrorDescription('while running the daily accrual catch-up'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<DateTime>(currentDayProvider, (previous, next) {
      if (previous != null && next != previous) {
        _runAccrual();
      }
    });
    return widget.child;
  }
}

/// Routes to Onboarding while incomplete, BudgetHomeScreen once done.
/// Also covers the loading/error states around the first Isar read
/// (antislop R-27 — every data-backed screen needs these, including the
/// very first one at boot).
class _OnboardingGate extends ConsumerWidget {
  const _OnboardingGate();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final onboardingComplete = ref.watch(onboardingCompleteProvider);
    return onboardingComplete.when(
      data: (isComplete) =>
          isComplete ? const AppShell() : const OnboardingScreen(),
      loading: () =>
          const Scaffold(body: Center(child: CircularProgressIndicator())),
      error: (error, stackTrace) => Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Builder(
              builder: (context) => Text(
                AppLocalizations.of(context)!
                    .appRootDataLoadErrorMessage(error),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
