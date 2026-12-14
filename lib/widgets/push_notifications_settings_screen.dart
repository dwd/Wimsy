import 'package:material_ui/material_ui.dart';

import '../storage/preferences_service.dart';
import '../xmpp/xmpp_service.dart';

/// Settings screen for XEP-0357 push notifications.
///
/// This app bundles no Firebase project of its own; by default
/// [XmppService] uses `FirebasePushTokenProvider`, which only talks to
/// Firebase once the user's own server hands us its own public Firebase
/// project config over the wire (see `lib/xmpp/push_notifications.dart`
/// and `lib/xmpp/firebase_push_token_provider.dart`). So even with this
/// toggle on, enabling push remains a no-op against servers that don't
/// offer that config. The setting is persisted via [PreferencesService]
/// so it survives app restarts.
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
              "it's backgrounded, via XEP-0357. Requires the server's push "
              'component to supply its own Firebase project details; '
              'without that, this has no effect.',
            ),
            value: _enabled,
            onChanged: _setEnabled,
          ),
        ],
      ),
    );
  }
}
