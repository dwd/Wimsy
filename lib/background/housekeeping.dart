import 'dart:async';

import 'package:flutter/widgets.dart';

import '../location/device_location.dart';
import '../notifications/notification_service.dart';
import '../storage/preferences_service.dart';
import '../storage/storage_service.dart';
import '../xmpp/xmpp_service.dart';

/// The roster group used for continuous XEP-0080 location sharing. Kept in
/// sync with the hardcoded `group` constant in `_locationSharingDialog`
/// (`main.dart`); both must agree so a background refresh publishes to the
/// same PEP access group the user configured in the UI.
const String continuousLocationGroup = 'Location';

/// How long we're willing to wait for a connection to come up before giving
/// up and disconnecting, so a single run stays well inside the OS's
/// background execution budget (Android expedited work / iOS
/// `BGAppRefreshTask`, which typically allows well under a minute).
const Duration housekeepingConnectTimeout = Duration(seconds: 25);

/// How long to let a freshly-connected session sit idle so MAM catch-up and
/// any queued stanzas have a chance to arrive before we disconnect again.
const Duration housekeepingSettleDuration = Duration(seconds: 5);

/// The default [HousekeepingRunner] (see `periodic_wakeup.dart`), wired up
/// in `main()`.
///
/// Only attempts real work when the stored credential box can be unlocked
/// headlessly, which is only possible when the user chose to skip setting a
/// real PIN -- see `_PinUnlockScreen`/`_loadPinState` in `main.dart`, which
/// uses a fixed placeholder PIN (`'0000'`) in that case. If a real PIN is
/// set, we deliberately treat this as a no-op success rather than guessing
/// it: there is no way to access the account/FAST-token store without it.
Future<bool> runHousekeeping() async {
  WidgetsFlutterBinding.ensureInitialized();

  final preferences = await PreferencesService.load();
  final lastJid = preferences.lastJid;
  if (lastJid == null || lastJid.isEmpty || !preferences.pinIgnored) {
    return true;
  }

  final storage = StorageService();
  await storage.initialize();
  try {
    await storage.unlock('0000');
  } catch (_) {
    return true;
  }
  if (!storage.isUnlocked) {
    return true;
  }

  try {
    final account = storage.loadAccount();
    if (account == null) {
      return true;
    }
    return await _connectAndRefresh(account, storage, preferences);
  } finally {
    await storage.lock();
  }
}

Future<bool> _connectAndRefresh(
  Map<String, dynamic> account,
  StorageService storage,
  PreferencesService preferences,
) async {
  final notifications = NotificationService();
  await notifications.initialize();

  final service = XmppService();
  service.attachStorage(storage);
  var notificationId = 0;
  service.setIncomingMessageHandler((bareJid, message) {
    unawaited(
      notifications.showMessage(
        id: notificationId++,
        title: bareJid,
        body: message.body,
        chatJid: bareJid,
        tag: bareJid,
      ),
    );
  });

  final connected = Completer<bool>();
  void onStatusChanged() {
    if (connected.isCompleted) return;
    if (service.status == XmppStatus.connected) {
      connected.complete(true);
    } else if (service.status == XmppStatus.error) {
      connected.complete(false);
    }
  }

  service.addListener(onStatusChanged);
  try {
    unawaited(
      service.connect(
        jid: account['jid'] as String? ?? '',
        // Password-less: a valid, non-expired XEP-0484 FAST token seeded
        // via `attachStorage` is required to authenticate here.
        password: '',
        resource: account['resource'] as String? ?? 'wimsy',
        host: (account['host'] as String?)?.isNotEmpty == true
            ? account['host'] as String?
            : null,
        port: account['port'] as int? ?? 5222,
        useWebSocket: account['useWebSocket'] as bool? ?? false,
        directTls: account['directTls'] as bool? ?? false,
        connectionUrl: account['connectionUrl'] as String?,
        serverCertificateHash: account['serverCertificateHash'] as String?,
        useQuic: account['useQuic'] as bool? ?? true,
        useTcp: account['useTcp'] as bool? ?? true,
      ),
    );
    final ok = await connected.future.timeout(
      housekeepingConnectTimeout,
      onTimeout: () => false,
    );
    if (ok) {
      // Give MAM catch-up / roster pushes a short window to arrive so the
      // incoming-message handler above has a chance to fire.
      await Future<void>.delayed(housekeepingSettleDuration);
      await _refreshSharedLocation(service, preferences);
    }
    return true;
  } finally {
    service.removeListener(onStatusChanged);
    await service.disconnect();
    service.dispose();
  }
}

Future<void> _refreshSharedLocation(
  XmppService service,
  PreferencesService preferences,
) async {
  if (!preferences.locationSharingActive) return;
  final device = DeviceLocation();
  final result = await device.acquire();
  final fix = result.location;
  if (fix == null) return;
  await service.publishLocation(fix, groups: const [continuousLocationGroup]);
}
