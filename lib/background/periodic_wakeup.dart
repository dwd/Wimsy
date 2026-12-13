import 'package:flutter/foundation.dart';
import 'package:workmanager/workmanager.dart';

/// System-level wake-up timer for housekeeping.
///
/// This is distinct from the `flutter_foreground_task`-based keepalive
/// service wired up in `main.dart` (`_startAndroidForegroundService`): that
/// service's `allowAutoRestart` watchdog can only restart the *service* of
/// an Android process that's still alive. It cannot resurrect Wimsy once
/// the OS has fully killed the app (e.g. the user swiped it away, or the
/// OS reclaimed memory). To cover that case we additionally register a
/// genuine OS-level periodic timer -- Android `WorkManager`, iOS
/// `BGTaskScheduler` -- via the `workmanager` plugin. The OS runs the
/// registered Dart callback in its own background isolate, starting the
/// Dart VM (and hence "the app", from the OS's point of view) if it isn't
/// already running, so it can check for new messages, refresh any actively
/// shared location, and perform other periodic upkeep.
///
/// Unique identifiers used to register/cancel the task with the native
/// scheduler. iOS additionally requires this exact string to be registered
/// as a `BGTaskSchedulerPermittedIdentifiers` entry in `Info.plist` and in
/// `AppDelegate.swift` (see ios/Runner/AppDelegate.swift).
const String housekeepingTaskName = 'im.wimsy.housekeeping';

/// The unique work name Android's WorkManager uses to deduplicate
/// registrations across app restarts.
const String housekeepingUniqueName = 'wimsy-periodic-housekeeping';

/// Minimum interval the underlying platforms accept for periodic tasks.
/// Android enforces 15 minutes as a hard floor. iOS treats this as a hint
/// only: `BGTaskScheduler` decides the actual run time based on the user's
/// app-usage pattern and may run much less often.
const Duration housekeepingFrequency = Duration(minutes: 15);

/// Performs the actual housekeeping work (checking messages, refreshing
/// location, etc.) and reports whether it succeeded. Overwritten by
/// `main()` with the real implementation in `housekeeping.dart`; the
/// default is a safe no-op so tests and platforms without background-task
/// support never crash.
typedef HousekeepingRunner = Future<bool> Function();

HousekeepingRunner housekeepingRunner = () async => true;

/// Entry point the OS invokes in a fresh background isolate. Must be a
/// top-level or static function so it survives the app process being
/// killed between registration and execution.
@pragma('vm:entry-point')
void backgroundWakeupCallbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    try {
      return await housekeepingRunner();
    } catch (error, stackTrace) {
      if (kDebugMode) {
        debugPrint('Housekeeping task failed: $error\n$stackTrace');
      }
      // Returning false asks WorkManager to retry with backoff; on iOS it
      // has no effect beyond being logged, since BGTaskScheduler manages
      // its own retry/backoff policy.
      return false;
    }
  });
}

/// Initializes the plugin and schedules the periodic housekeeping task.
/// Idempotent: registering again (e.g. on every app start) keeps the
/// existing schedule rather than restarting it.
Future<void> registerPeriodicWakeup() async {
  if (kIsWeb) return;
  final workmanager = Workmanager();
  await workmanager.initialize(backgroundWakeupCallbackDispatcher);
  await workmanager.registerPeriodicTask(
    housekeepingUniqueName,
    housekeepingTaskName,
    frequency: housekeepingFrequency,
    existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
    constraints: Constraints(networkType: NetworkType.connected),
  );
}

/// Cancels the periodic housekeeping task, e.g. after the user logs out so
/// a wake-up doesn't find (and have to discard) a credential-less account.
Future<void> cancelPeriodicWakeup() async {
  if (kIsWeb) return;
  await Workmanager().cancelByUniqueName(housekeepingUniqueName);
}
