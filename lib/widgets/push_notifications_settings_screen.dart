import 'package:material_ui/material_ui.dart';

import '../storage/preferences_service.dart';
import '../xmpp/xmpp_service.dart';

/// Settings screen for XEP-0357 push notifications.
///
/// There is no push token backend (e.g. Firebase Cloud Messaging) bundled
/// with the app by default, so this toggle is off unless a real
/// `PushTokenProvider` has been wired into [XmppService] separately (see
/// `lib/xmpp/push_notifications.dart`). Even with the toggle on, enabling
/// push is a no-op until such a provider is configured. The setting is
/// persisted via [PreferencesService] so it survives app restarts.
class PushNotificationsSettingsScreen extends StatefulWidget {
  const PushNotificationsSettingsScreen({
    super.key,
    required this.service,
    required this.preferences,
  });

  final XmppService service;
  final PreferencesService preferences;

  @override
  State<PushNotificationsSettingsScreen> createState() =>
      _PushNotificationsSettingsScreenState();
}

class _PushNotificationsSettingsScreenState
    extends State<PushNotificationsSettingsScreen> {
  late bool _enabled;

  @override
  void initState() {
    super.initState();
    _enabled = widget.preferences.pushNotificationsEnabled;
  }

  Future<void> _setEnabled(bool enabled) async {
    setState(() => _enabled = enabled);
    await widget.preferences.setPushNotificationsEnabled(enabled);
    widget.service.setPushNotificationsEnabled(enabled);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Push notifications')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          SwitchListTile(
            key: const ValueKey('pushNotificationsEnabledSwitch'),
            title: const Text('Enable push notifications'),
            subtitle: const Text(
              'Lets the server wake up this device for new messages while '
              "it's backgrounded, via XEP-0357. Requires a push backend "
              '(e.g. Firebase Cloud Messaging) to be configured; without '
              'one this has no effect.',
            ),
            value: _enabled,
            onChanged: _setEnabled,
          ),
        ],
      ),
    );
  }
}
