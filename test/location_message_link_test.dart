import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' as flutter_material;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wimsy/models/chat_message.dart';
import 'package:wimsy/widgets/message_bubble.dart';
import 'package:wimsy/xmpp/xmpp_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('tapping a plain geo: link opens the internal offline map', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final service = XmppService();
    addTearDown(service.dispose);
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    MethodCall? launch;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          launch = call;
          return true;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    await tester.pumpWidget(
      MaterialApp(
        // The pushed internal map screen's AppBar is built with plain
        // flutter/material widgets (see map_widget.dart), which resolves
        // its own, distinct MaterialLocalizations type rather than
        // material_ui's; both delegate sets are supplied so the whole
        // widget tree (chat bubble + pushed map) can render.
        localizationsDelegates: [flutter_material.DefaultMaterialLocalizations.delegate],
        home: Scaffold(
          body: MessageBubble(
            message: ChatMessage(
              from: 'alice@example.com',
              to: 'bob@example.com',
              body: 'Shared location: geo:-12.5,0.0',
              timestamp: DateTime(2026),
              outgoing: false,
            ),
            senderName: 'Alice',
            timestamp: '12:00',
            avatarBytes: null,
            chatBareJid: 'alice@example.com',
            isRoom: false,
            service: service,
            replySenderName: null,
            replyBody: null,
            onReplyTargetTap: null,
            inviteRoomJid: null,
            inviteRoomName: null,
            inviteAvatarBytes: null,
            inviteReason: null,
            onJoinInvite: null,
            selfReactionSenderId: 'bob@example.com',
            recentReactionOptions: const [],
            onReact: null,
            onEdit: null,
            onReply: null,
            onAcceptFile: null,
            onDeclineFile: null,
            onFallbackUpload: null,
          ),
        ),
      ),
    );

    final body = tester
        .widgetList<SelectableText>(find.byType(SelectableText))
        .singleWhere(
          (widget) =>
              widget.textSpan?.toPlainText() ==
              'Shared location: geo:-12.5,0.0',
        );
    final spans = body.textSpan!.children!.cast<TextSpan>();
    final link = spans.singleWhere((span) => span.text == 'geo:-12.5,0.0');
    expect(link.recognizer, isA<TapGestureRecognizer>());
    final editable = tester
        .state<EditableTextState>(
          find.descendant(
            of: find.byWidget(body),
            matching: find.byType(EditableText),
          ),
        )
        .renderEditable;
    final caret = editable.getLocalRectForCaret(const TextPosition(offset: 23));
    await tester.tapAt(editable.localToGlobal(caret.center));
    await tester.pumpAndSettle();

    // The internal offline map opens instead of handing off to an external
    // app, so url_launcher must never be invoked for a plain geo: link.
    expect(launch, isNull);
    expect(find.text('Alice location'), findsOneWidget);
  });
}
