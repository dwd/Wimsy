// Regression test: the message list only builds its id->message lookup map
// from the currently rendered "window" of messages (see `messageWindow` in
// `main.dart`), which is a performance optimisation for chats with a huge
// cached history. A reply whose target is older than that window (but
// already fetched and cached, e.g. via a prior MAM catch-up) must still be
// able to resolve and display the quoted message - the user can already see
// it by scrolling up, so the UI should not claim it can't find it.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:wimsy/main.dart';
import 'package:wimsy/models/chat_message.dart';
import 'package:wimsy/notifications/notification_service.dart';
import 'package:wimsy/storage/preferences_service.dart';
import 'package:wimsy/storage/storage_service.dart';
import 'package:wimsy/xmpp/xmpp_service.dart';

import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'a reply still shows its quoted message when the target is older than '
    'the rendered message window',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await PreferencesService.load();
      final service = XmppService();
      addTearDown(service.dispose);
      const jid = 'alice@example.com';

      await tester.pumpWidget(
        MaterialApp(
          home: WimsyHome(
            service: service,
            storage: StorageService(),
            notifications: NotificationService(),
            preferences: prefs,
          ),
        ),
      );
      await tester.pump();

      // The initial render window is 60 messages. Seed one original message
      // plus 60 filler messages plus a reply, so the original message
      // (being seeded first/oldest) falls outside the window, exactly like
      // a message a MAM catch-up fetched long before the reply arrived.
      final messages = <ChatMessage>[
        ChatMessage(
          from: jid,
          to: 'tester@example.com',
          body: 'The original message, fetched via MAM a while ago',
          outgoing: false,
          timestamp: DateTime.utc(2026, 1, 1),
          messageId: 'orig-1',
        ),
        for (var i = 0; i < 60; i += 1)
          ChatMessage(
            from: jid,
            to: 'tester@example.com',
            body: 'Filler message $i',
            outgoing: false,
            timestamp: DateTime.utc(2026, 1, 1, 0, i + 1),
            messageId: 'filler-$i',
          ),
        ChatMessage(
          from: jid,
          to: 'tester@example.com',
          body: 'Replying to you, also via MAM',
          outgoing: false,
          timestamp: DateTime.utc(2026, 1, 2),
          messageId: 'reply-1',
          replyToId: 'orig-1',
        ),
      ];
      service.seedConnectedChatForTesting(jid);
      service.seedMessages({jid: messages});
      await tester.pump();

      await tester.tap(find.text(jid));
      await tester.pumpAndSettle();

      expect(
        find.text('The original message, fetched via MAM a while ago'),
        findsOneWidget,
        reason:
            'The reply must resolve its quoted message even though that '
            'message is older than the currently rendered message window.',
      );
      expect(tester.takeException(), isNull);
    },
  );
}
