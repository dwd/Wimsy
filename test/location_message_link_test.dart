import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/models/chat_message.dart';
import 'package:wimsy/widgets/message_bubble.dart';
import 'package:wimsy/xmpp/xmpp_service.dart';

void main() {
  testWidgets('location fallback opens its geo URI', (tester) async {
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
    expect(launch?.arguments['url'], 'geo:-12.5,0.0');
  });
}
