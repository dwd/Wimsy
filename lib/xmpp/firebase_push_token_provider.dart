import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:logging/logging.dart';

import 'push_notifications.dart';

final Logger _log = Logger('FirebasePushTokenProvider');

/// A [PushTokenProvider] backed by Firebase Cloud Messaging.
///
/// Unlike a typical FCM integration, this app bundles **no** Firebase
/// project of its own (no `google-services.json`/`GoogleService-Info.plist`
/// baked in, no default [FirebaseOptions]). Firebase is only ever
/// initialized lazily, using the *server-supplied* [FirebaseClientConfig]
/// fetched from the discovered push component (see
/// `doc/openfire-fcm-push-plugin.md` and
/// [PushNotificationManager.fetchFirebaseConfig]). If no such config is
/// available -- e.g. the user's server doesn't run a push component that
/// implements the optional Ad-Hoc Command -- [getToken] returns `null`
/// without ever touching the Firebase SDK, so there is no bundled project
/// for this provider to "leak" and nothing is initialized until a server
/// actually offers credentials to register against.
class FirebasePushTokenProvider implements PushTokenProvider {
  FirebasePushTokenProvider();

  FirebaseApp? _app;
  FirebaseMessaging? _messaging;

  // The config we last initialized [_app] with, so a later call with a
  // *different* server-supplied config (e.g. after switching accounts/
  // servers) re-initializes against the new project instead of silently
  // keeping the old one.
  FirebaseClientConfig? _initializedWith;

  final StreamController<String> _tokenRefreshController =
      StreamController<String>.broadcast();
  StreamSubscription<String>? _onTokenRefreshSubscription;

  @override
  Future<String?> getToken([FirebaseClientConfig? firebaseConfig]) async {
    if (firebaseConfig == null) {
      // No server-supplied credentials: do not touch the Firebase SDK at
      // all, intentionally, since this provider has no project of its own
      // to fall back to.
      return null;
    }
    try {
      final messaging = await _ensureInitialized(firebaseConfig);
      return await messaging.getToken(vapidKey: firebaseConfig.webApiKey);
    } catch (e, stackTrace) {
      _log.warning('Failed to obtain an FCM token', e, stackTrace);
      return null;
    }
  }

  @override
  Stream<String> get tokenRefreshStream => _tokenRefreshController.stream;

  Future<FirebaseMessaging> _ensureInitialized(
    FirebaseClientConfig config,
  ) async {
    if (_messaging != null && _initializedWith == config) {
      return _messaging!;
    }
    await _onTokenRefreshSubscription?.cancel();
    final existing = _app;
    if (existing != null) {
      await existing.delete();
      _app = null;
      _messaging = null;
    }

    final options = FirebaseOptions(
      apiKey: config.webApiKey,
      appId: config.appId ?? config.senderId,
      messagingSenderId: config.senderId,
      projectId: config.projectId ?? config.senderId,
    );
    // firebase_messaging only exposes [FirebaseMessaging.instance] for
    // the *default* Firebase app (there is no public multi-app
    // equivalent), so we initialize the default app lazily here, rather
    // than a separately named one -- still only once a server-supplied
    // config is available, never eagerly/with bundled defaults.
    final app = await Firebase.initializeApp(options: options);
    final messaging = FirebaseMessaging.instance;
    _onTokenRefreshSubscription = messaging.onTokenRefresh.listen(
      _tokenRefreshController.add,
      onError: (Object e, StackTrace stackTrace) {
        _log.warning('FCM token refresh stream error', e, stackTrace);
      },
    );
    _app = app;
    _messaging = messaging;
    _initializedWith = config;
    return messaging;
  }

  /// Releases the underlying Firebase app (if any was initialized). Safe
  /// to call even if [getToken] was never called with a non-null config.
  Future<void> dispose() async {
    await _onTokenRefreshSubscription?.cancel();
    await _tokenRefreshController.close();
    final app = _app;
    if (app != null) {
      await app.delete();
    }
    _app = null;
    _messaging = null;
    _initializedWith = null;
  }
}
