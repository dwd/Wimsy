// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'package:file_picker/file_picker.dart';
import 'package:file_picker_platform_interface/file_picker_platform_interface.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xmpp_stone/xmpp_stone.dart';

import 'package:wimsy/login_screen.dart';
import 'package:wimsy/login_link.dart';
import 'package:wimsy/main.dart';
import 'package:wimsy/models/chat_message.dart';
import 'package:wimsy/models/contact_entry.dart';
import 'package:wimsy/models/room_entry.dart';
import 'package:wimsy/notifications/notification_service.dart';
import 'package:wimsy/storage/preferences_service.dart';
import 'package:wimsy/storage/storage_service.dart';
import 'package:wimsy/widgets/avatar_with_presence.dart';
import 'package:wimsy/widgets/message_action_card.dart';
import 'package:wimsy/widgets/message_bubble.dart';
import 'package:wimsy/xmpp/jid_discovery.dart';
import 'package:wimsy/xmpp/xmpp_service.dart';

// `flutter test` doesn't register a real platform plugin, so the default
// FilePickerPlatform throws UnimplementedError on any call. Tests that
// exercise attachment-picking UI install this fake, which behaves like the
// user cancelling the picker (an empty selection), matching real behavior.
class _FakeFilePickerPlatform extends FilePickerPlatform {
  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    return [];
  }

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    return null;
  }
}

class _SuggestionXmppService extends XmppService {
  _SuggestionXmppService({
    this.unknownFallback = false,
    this.suggestions,
    this.contactsOverride,
  });

  final bool unknownFallback;
  final List<JidSuggestion>? suggestions;
  final List<ContactEntry>? contactsOverride;
  bool? lastExcludeRosterContacts;
  int suggestionCalls = 0;
  int discoveryCalls = 0;

  @override
  String? get currentUserBareJid => 'me@example.com';

  @override
  List<ContactEntry> get contacts => contactsOverride ?? super.contacts;

  @override
  Future<List<JidSuggestion>> suggestLocalJids(
    String input, {
    Duration timeout = const Duration(seconds: 5),
    bool excludeRosterContacts = false,
  }) async {
    suggestionCalls++;
    lastExcludeRosterContacts = excludeRosterContacts;
    if (suggestions != null) {
      return suggestions!;
    }
    if (unknownFallback) {
      return const [
        JidSuggestion(
          jid: 'ali@example.com',
          kind: DiscoveredJidKind.person,
          isUnverified: true,
        ),
      ];
    }
    return const [
      JidSuggestion(
        jid: 'alice@example.com',
        kind: DiscoveredJidKind.person,
        name: 'Alice Example',
      ),
    ];
  }

  @override
  Future<JidDiscoveryResult> discoverJidKind(
    String jid, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    discoveryCalls++;
    return const JidDiscoveryResult(kind: DiscoveredJidKind.unknown);
  }
}

class _OlderMessagesTrackingXmppService extends XmppService {
  int requestOlderMessagesCalls = 0;
  final List<String> requestedBareJids = [];

  @override
  void requestOlderMessages(String bareJid) {
    requestOlderMessagesCalls++;
    requestedBareJids.add(bareJid);
    // No live connection in tests; skip the super call, which would early
    // return anyway (see `XmppService.requestOlderMessages`).
  }
}

class _ConnectingXmppService extends XmppService {
  bool _connecting = true;
  bool disconnectCalled = false;

  @override
  bool get isConnecting => _connecting;

  @override
  Future<void> disconnect() async {
    disconnectCalled = true;
    _connecting = false;
    notifyListeners();
  }
}

class _CacheRetryXmppService extends XmppService {
  final events = <String>[];

  @override
  Future<void> emptyCache() async {
    events.add('empty');
  }

  @override
  Future<void> connect({
    required String jid,
    required String password,
    String displayName = '',
    required String resource,
    String? host,
    required int port,
    bool useWebSocket = false,
    bool directTls = false,
    String? connectionUrl,
    String? serverCertificateHash,
    bool useQuic = true,
    bool useTcp = true,
  }) async {
    events.add('connect:$jid');
  }
}

void main() {
  testWidgets('Empty Cache & Retry clears before connecting with form values', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final service = _CacheRetryXmppService();
    await tester.pumpWidget(
      MaterialApp(
        home: LoginScreen(
          service: service,
          storage: StorageService(),
          preferences: prefs,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'JID'),
      'alice@example.com',
    );
    await tester.ensureVisible(find.text('Connection recovery'));
    await tester.tap(find.text('Connection recovery'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Empty Cache & Retry'));
    await tester.tap(find.text('Empty Cache & Retry'));
    await tester.pumpAndSettle();
    expect(service.events, ['empty', 'connect:alice@example.com']);
  });

  test('low bandwidth mode and CSI override remain synchronized', () {
    final service = XmppService();

    service.setLowBandwidthMode(true);
    expect(service.lowBandwidthMode, isTrue);
    expect(service.csiOverrideMode, CsiOverrideMode.inactive);

    service.setCsiOverrideMode(CsiOverrideMode.active);
    expect(service.lowBandwidthMode, isFalse);
  });

  testWidgets('low bandwidth mode defers OOB photos behind a button', (
    WidgetTester tester,
  ) async {
    final message = ChatMessage(
      from: 'bob@example.com',
      to: 'alice@example.com',
      body: 'https://example.com/photo.jpg',
      timestamp: DateTime.utc(2026),
      outgoing: false,
      messageId: 'deferred-photo-test',
      oobUrl: 'https://example.com/photo.jpg',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageBubble(
            message: message,
            senderName: 'Bob',
            timestamp: '12:00',
            avatarBytes: null,
            deferOobImages: true,
            chatBareJid: 'bob@example.com',
            isRoom: false,
            service: XmppService(),
            replySenderName: null,
            replyBody: null,
            onReplyTargetTap: null,
            inviteRoomJid: null,
            inviteRoomName: null,
            inviteAvatarBytes: null,
            inviteReason: null,
            onJoinInvite: null,
            selfReactionSenderId: 'alice@example.com',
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

    expect(find.text('View photo'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('elideHeader hides the avatar and name row', (
    WidgetTester tester,
  ) async {
    final message = ChatMessage(
      from: 'bob@example.com',
      to: 'alice@example.com',
      body: 'Second message, sent right after the first',
      timestamp: DateTime.utc(2026),
      outgoing: false,
      messageId: 'elide-header-test',
    );

    Widget buildBubble({required bool elideHeader}) => MaterialApp(
      home: Scaffold(
        body: MessageBubble(
          message: message,
          senderName: 'Bob',
          timestamp: '12:00',
          avatarBytes: null,
          elideHeader: elideHeader,
          chatBareJid: 'bob@example.com',
          isRoom: false,
          service: XmppService(),
          replySenderName: null,
          replyBody: null,
          onReplyTargetTap: null,
          inviteRoomJid: null,
          inviteRoomName: null,
          inviteAvatarBytes: null,
          inviteReason: null,
          onJoinInvite: null,
          selfReactionSenderId: 'alice@example.com',
          recentReactionOptions: const [],
          onReact: null,
          onEdit: null,
          onReply: null,
          onAcceptFile: null,
          onDeclineFile: null,
          onFallbackUpload: null,
        ),
      ),
    );

    await tester.pumpWidget(buildBubble(elideHeader: false));
    expect(find.text('Bob'), findsOneWidget);
    expect(find.byType(AvatarWithPresence), findsOneWidget);
    expect(find.text(message.body), findsOneWidget);

    await tester.pumpWidget(buildBubble(elideHeader: true));
    expect(find.text('Bob'), findsNothing);
    expect(find.byType(AvatarWithPresence), findsNothing);
    expect(find.text(message.body), findsOneWidget);
  });

  testWidgets(
    'elideHeader does not pad a short single-line follow-on message out to '
    "the avatar's height",
    (WidgetTester tester) async {
      final message = ChatMessage(
        from: 'bob@example.com',
        to: 'alice@example.com',
        body: 'Hi',
        timestamp: DateTime.utc(2026),
        outgoing: false,
        messageId: 'elide-header-height-test',
      );

      Widget buildBubble({required bool elideHeader}) => MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            // IntrinsicHeight forces the bubble to report its true natural
            // height, rather than being stretched to fill the Scaffold's
            // available height (which would mask the bug being tested for).
            child: IntrinsicHeight(
              child: MessageBubble(
                message: message,
                senderName: 'Bob',
                timestamp: '12:00',
                avatarBytes: null,
                elideHeader: elideHeader,
                chatBareJid: 'bob@example.com',
                isRoom: false,
                service: XmppService(),
                replySenderName: null,
                replyBody: null,
                onReplyTargetTap: null,
                inviteRoomJid: null,
                inviteRoomName: null,
                inviteAvatarBytes: null,
                inviteReason: null,
                onJoinInvite: null,
                selfReactionSenderId: 'alice@example.com',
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
        ),
      );

      await tester.pumpWidget(buildBubble(elideHeader: false));
      final fullHeaderHeight = tester
          .getSize(find.byType(MessageBubble))
          .height;

      await tester.pumpWidget(buildBubble(elideHeader: true));
      final elidedHeight = tester.getSize(find.byType(MessageBubble)).height;

      // The elided (follow-on) bubble must be noticeably shorter than the
      // one with the full avatar + name header, not merely padded out to
      // the avatar's own height by its invisible placeholder.
      expect(elidedHeight, lessThan(fullHeaderHeight - 10));
    },
  );

  test('window title includes the active bare JID', () {
    expect(windowTitleFor(null), 'Wimsy');
    expect(windowTitleFor(''), 'Wimsy');
    expect(
      windowTitleFor('dave.cridland@example.com'),
      'Wimsy - dave.cridland@example.com',
    );
  });

  testWidgets('App launches smoke test', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    await tester.pumpWidget(WimsyApp(preferences: prefs));

    expect(find.byType(WimsyApp), findsOneWidget);
  });

  testWidgets('PIN setup scrolls on a small portrait display', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    await tester.pumpWidget(MaterialApp(home: pinSetupScreenForTesting(prefs)));
    await tester.pump();

    expect(find.text('Set a PIN'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('Set a PIN'),
        matching: find.byType(SingleChildScrollView),
      ),
      findsOneWidget,
    );
    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(0, -200),
    );
    await tester.pump();
    expect(find.text('Continue without PIN'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('New Chat uses a full-screen dialog on compact displays', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => FilledButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => addByJidDialogForTesting(XmppService()),
            ),
            child: const Text('Open dialog'),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Open dialog'));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('add-by-jid-fullscreen-dialog')),
      findsOneWidget,
    );
    expect(find.text('New Chat'), findsOneWidget);
    final dialogSize = tester.getSize(
      find.byKey(const Key('add-by-jid-fullscreen-dialog')),
    );
    expect(dialogSize, const Size(360, 640));
    expect(tester.takeException(), isNull);
  });

  testWidgets('New Chat uses a full-screen dialog on landscape phones', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(915, 412);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(home: addByJidDialogForTesting(XmppService())),
    );

    expect(
      find.byKey(const Key('add-by-jid-fullscreen-dialog')),
      findsOneWidget,
    );
    expect(
      tester.getSize(find.byKey(const Key('add-by-jid-fullscreen-dialog'))),
      const Size(915, 412),
    );
    expect(
      find.byKey(const Key('add-by-jid-landscape-columns')),
      findsOneWidget,
    );
    final addressTopLeft = tester.getTopLeft(
      find.byKey(const Key('add-by-jid-address-fields')),
    );
    final detailTopLeft = tester.getTopLeft(
      find.byKey(const Key('add-by-jid-detail-fields')),
    );
    expect(addressTopLeft.dx, lessThan(detailTopLeft.dx));
    expect(addressTopLeft.dy, detailTopLeft.dy);
    expect(tester.takeException(), isNull);
  });

  testWidgets('room invitation offers person search suggestions', (
    WidgetTester tester,
  ) async {
    final service = _SuggestionXmppService();
    await tester.pumpWidget(
      MaterialApp(home: roomInviteDialogForTesting(service)),
    );

    await tester.enterText(find.byType(TextField).first, 'ali');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(find.text('Alice Example'), findsOneWidget);
    expect(find.text('alice@example.com'), findsOneWidget);
    expect(service.lastExcludeRosterContacts, isFalse);
  });

  testWidgets('New Chat explicitly excludes roster contacts', (
    WidgetTester tester,
  ) async {
    final service = _SuggestionXmppService();
    await tester.pumpWidget(
      MaterialApp(home: addByJidDialogForTesting(service)),
    );

    await tester.enterText(find.byType(TextField).first, 'ali');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(service.lastExcludeRosterContacts, isTrue);
  });

  testWidgets('New Chat surfaces matching existing chats to reopen them', (
    WidgetTester tester,
  ) async {
    final service = _SuggestionXmppService(
      contactsOverride: [
        ContactEntry(jid: 'alice@example.com', name: 'Alice Example'),
        ContactEntry(
          jid: 'room@conference.example.com',
          name: 'Team Room',
          isBookmark: true,
        ),
        ContactEntry(jid: 'bob@example.com', name: 'Bob Example'),
      ],
    );
    dynamic result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await showDialog<dynamic>(
                context: context,
                builder: (_) => addByJidDialogForTesting(service),
              );
            },
            child: const Text('Open dialog'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open dialog'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, 'alice');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(find.text('Existing chats'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('add-by-jid-existing-alice@example.com')),
        matching: find.text('Alice Example'),
      ),
      findsOneWidget,
    );
    expect(find.text('Bob Example'), findsNothing);
    expect(find.text('Team Room'), findsNothing);

    await tester.tap(
      find.byKey(const Key('add-by-jid-existing-alice@example.com')),
    );
    await tester.pumpAndSettle();

    expect(result, isNotNull);
    expect(result.openExisting, isTrue);
    expect(result.jid, 'alice@example.com');
    expect(result.isRoom, isFalse);
  });

  testWidgets('New Chat type filter starts empty and prioritizes matches', (
    WidgetTester tester,
  ) async {
    final service = _SuggestionXmppService(
      suggestions: const [
        JidSuggestion(
          jid: 'unknown@example.com',
          kind: DiscoveredJidKind.unknown,
          name: 'Unknown Result',
        ),
        JidSuggestion(
          jid: 'room@example.com',
          kind: DiscoveredJidKind.room,
          name: 'Room Result',
        ),
        JidSuggestion(
          jid: 'person@example.com',
          kind: DiscoveredJidKind.person,
          name: 'Person Result',
        ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(home: addByJidDialogForTesting(service)),
    );

    final dynamic toggle = tester.widget(
      find.byKey(const Key('add-by-jid-type-toggle')),
    );
    expect(toggle.selected, isEmpty);

    await tester.enterText(find.byType(TextField).first, 'result');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(find.text('Unknown Result'), findsOneWidget);
    expect(find.text('Room Result'), findsOneWidget);
    expect(find.text('Person Result'), findsOneWidget);

    await tester.tap(find.text('Room'));
    await tester.pump();

    expect(find.text('Person Result'), findsNothing);
    expect(find.text('Room Result'), findsOneWidget);
    expect(find.text('Unknown Result'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Room Result')).dy,
      lessThan(tester.getTopLeft(find.text('Unknown Result')).dy),
    );

    await tester.tap(find.text('Person'));
    await tester.pump();

    expect(find.text('Room Result'), findsNothing);
    expect(find.text('Person Result'), findsOneWidget);
    expect(find.text('Unknown Result'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Person Result')).dy,
      lessThan(tester.getTopLeft(find.text('Unknown Result')).dy),
    );
  });

  testWidgets('full addresses are probed without running a search', (
    WidgetTester tester,
  ) async {
    final service = _SuggestionXmppService();
    await tester.pumpWidget(
      MaterialApp(home: addByJidDialogForTesting(service)),
    );

    await tester.enterText(find.byType(TextField).first, 'alice@example.com');
    await tester.pump(const Duration(milliseconds: 550));
    await tester.pump();

    expect(service.suggestionCalls, 0);
    expect(service.discoveryCalls, 1);
  });

  testWidgets('Inviter probes full addresses without running a search', (
    WidgetTester tester,
  ) async {
    final service = _SuggestionXmppService();
    await tester.pumpWidget(
      MaterialApp(home: roomInviteDialogForTesting(service)),
    );

    await tester.enterText(find.byType(TextField).first, 'alice@example.com');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(service.suggestionCalls, 0);
    expect(service.discoveryCalls, 1);
    expect(find.byIcon(Icons.help_outline), findsOneWidget);
  });

  testWidgets('unknown fallback suggestions use a question-mark icon', (
    WidgetTester tester,
  ) async {
    final service = _SuggestionXmppService(unknownFallback: true);
    await tester.pumpWidget(
      MaterialApp(home: addByJidDialogForTesting(service)),
    );

    await tester.enterText(find.byType(TextField).first, 'ali');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    expect(find.text('ali@example.com'), findsOneWidget);
    expect(find.byIcon(Icons.help_outline), findsOneWidget);
  });

  testWidgets('portrait room chat folds details and keeps composer actions', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final service = XmppService()
      ..seedConnectedRoomForTesting(
        RoomEntry(
          roomJid: 'lounge@conference.example.com',
          nick: 'tester',
          subject: 'A useful room subject',
          joined: true,
          occupantCount: 12,
        ),
        name: 'The Lounge',
      );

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
    // WimsyHome seeds its initially empty storage asynchronously; restore the
    // in-memory room fixture after that first frame completes.
    service.seedConnectedRoomForTesting(
      RoomEntry(
        roomJid: 'lounge@conference.example.com',
        nick: 'tester',
        subject: 'A useful room subject',
        joined: true,
        occupantCount: 12,
      ),
      name: 'The Lounge',
    );
    await tester.pump();

    expect(find.text('The Lounge'), findsOneWidget);
    expect(
      find.text('A useful room subject', findRichText: true),
      findsNothing,
    );
    expect(find.byTooltip('Invite to room'), findsOneWidget);
    expect(find.byTooltip('Leave room'), findsOneWidget);
    expect(find.text('Leave'), findsNothing);
    expect(find.byTooltip('Attachments'), findsOneWidget);
    expect(find.byTooltip('Send'), findsOneWidget);

    await tester.tap(find.byKey(const Key('chat-header-details-button')));
    await tester.pump();
    expect(find.text('lounge@conference.example.com'), findsOneWidget);
    expect(
      find.text('A useful room subject', findRichText: true),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a short room history keeps requesting older messages to fill the screen',
    (WidgetTester tester) async {
      // A tall viewport so a handful of messages clearly won't fill it.
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({});
      final prefs = await PreferencesService.load();
      const roomJid = 'xsf@muc.xmpp.org';
      final room = RoomEntry(roomJid: roomJid, nick: 'tester', joined: true);
      final service = _OlderMessagesTrackingXmppService()
        ..seedConnectedRoomForTesting(room, name: 'xsf')
        ..seedRoomMessages({
          roomJid: [
            ChatMessage(
              from: '$roomJid/alice',
              to: 'me@example.com',
              body: 'Hello there',
              timestamp: DateTime.utc(2026),
              outgoing: false,
              messageId: 'short-history-1',
            ),
            ChatMessage(
              from: '$roomJid/bob',
              to: 'me@example.com',
              body: 'Hi!',
              timestamp: DateTime.utc(2026),
              outgoing: false,
              messageId: 'short-history-2',
            ),
          ],
        });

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
      // WimsyHome seeds its initially empty storage asynchronously; restore
      // the in-memory room fixture after that first frame completes.
      service.seedConnectedRoomForTesting(room, name: 'xsf');
      service.seedRoomMessages({
        roomJid: [
          ChatMessage(
            from: '$roomJid/alice',
            to: 'me@example.com',
            body: 'Hello there',
            timestamp: DateTime.utc(2026),
            outgoing: false,
            messageId: 'short-history-1',
          ),
          ChatMessage(
            from: '$roomJid/bob',
            to: 'me@example.com',
            body: 'Hi!',
            timestamp: DateTime.utc(2026),
            outgoing: false,
            messageId: 'short-history-2',
          ),
        ],
      });
      await tester.pump();
      await tester.pump();

      // The short history doesn't fill the tall viewport, so it can never
      // become scrollable; the fix should still have requested more history
      // for this room rather than silently stopping at two messages.
      expect(service.requestOlderMessagesCalls, greaterThan(0));
      expect(service.requestedBareJids, contains(roomJid));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('reconnecting keeps chat open and queues composed messages', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final room = RoomEntry(
      roomJid: 'lounge@conference.example.com',
      nick: 'tester',
      joined: true,
    );
    final service = XmppService()
      ..seedConnectedRoomForTesting(room, name: 'The Lounge');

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
    service.seedConnectedRoomForTesting(room, name: 'The Lounge');
    service.simulateReconnectForTesting();
    await tester.pump();

    expect(find.text('The Lounge'), findsOneWidget);
    expect(find.byType(LoginScreen), findsNothing);
    expect(find.byKey(const Key('reconnection-indicator')), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Queued while offline');
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();

    expect(find.text('Queued while offline'), findsOneWidget);
    expect(service.pendingMessageCountForTesting, 1);

    Log.i('WidgetTest', 'Reconnect attempt scheduled');
    await tester.tap(find.byTooltip('Set presence'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Connection log...'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('landscape phone keeps the compact room chat layout', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(915, 412);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final room = RoomEntry(
      roomJid: 'lounge@conference.example.com',
      nick: 'tester',
      subject: 'A useful room subject',
      joined: true,
    );
    final service = XmppService()
      ..seedConnectedRoomForTesting(
        room,
        name: 'The Lounge',
        quicRtt: const [35, 42],
        quicLoss: const [0, 2],
        quicSent: const [50, 50],
      );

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
    service.seedConnectedRoomForTesting(
      room,
      name: 'The Lounge',
      quicRtt: const [35, 42],
      quicLoss: const [0, 2],
      quicSent: const [50, 50],
    );
    await tester.pump();

    expect(find.byKey(const Key('chat-header-details-button')), findsOneWidget);
    expect(find.byTooltip('Invite to room'), findsOneWidget);
    expect(find.byTooltip('Leave room'), findsOneWidget);
    expect(find.text('Leave'), findsNothing);
    expect(find.byTooltip('Attachments'), findsOneWidget);
    expect(find.byTooltip('Send'), findsOneWidget);
    expect(find.textContaining('Signed in as'), findsNothing);
    expect(find.byTooltip('Set presence'), findsOneWidget);
    expect(find.byTooltip('RTT: 42ms'), findsOneWidget);
    expect(find.byTooltip('Loss over 2 seconds: 2%'), findsOneWidget);

    await tester.tap(find.byType(TextField));
    await tester.pump();
    final regularEditableState = tester.state<EditableTextState>(
      find.byType(EditableText),
    );
    tester.view.viewInsets = const FakeViewPadding(bottom: 240);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      find.byKey(const Key('landscape-fullscreen-composer')),
      findsOneWidget,
    );
    expect(find.text('The Lounge'), findsNothing);
    expect(find.byTooltip('Set presence'), findsNothing);
    expect(find.byTooltip('Attachments'), findsOneWidget);
    expect(find.byTooltip('Send'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
    expect(
      tester.state<EditableTextState>(find.byType(EditableText)),
      same(regularEditableState),
    );
    expect(
      tester.widget<TextField>(find.byType(TextField)).focusNode?.hasFocus,
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('landscape phone puts New Chat before banner graphs', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(915, 412);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final room = RoomEntry(
      roomJid: 'lounge@conference.example.com',
      nick: 'tester',
      joined: true,
    );
    final service = XmppService()
      ..seedConnectedRoomForTesting(
        room,
        name: 'The Lounge',
        quicRtt: const [35, 42],
        quicLoss: const [0, 2],
      )
      ..selectChat(null);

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

    final newChat = find.byKey(const Key('landscape-new-chat-button'));
    final rttGraph = find.byTooltip('RTT: 42ms');
    expect(newChat, findsOneWidget);
    expect(rttGraph, findsOneWidget);
    expect(
      tester.getCenter(newChat).dx,
      lessThan(tester.getCenter(rttGraph).dx),
    );
    expect(find.widgetWithText(FilledButton, 'New Chat'), findsNothing);

    await tester.tap(newChat);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('add-by-jid-fullscreen-dialog')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('physically short tablet uses the landscape-phone layout', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(2560, 1600);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final room = RoomEntry(
      roomJid: 'tablet@conference.example.com',
      nick: 'tester',
      joined: true,
    );
    final service = XmppService()
      ..seedConnectedRoomForTesting(room, name: 'Tablet Room');

    await tester.pumpWidget(
      MaterialApp(
        home: WimsyHome(
          service: service,
          storage: StorageService(),
          notifications: NotificationService(),
          preferences: prefs,
          physicalDisplayHeightInches: 4.0,
        ),
      ),
    );
    await tester.pump();
    service.seedConnectedRoomForTesting(room, name: 'Tablet Room');
    await tester.pump();

    expect(find.text('Tablet Room'), findsOneWidget);
    expect(find.textContaining('Signed in as'), findsNothing);
    expect(find.byTooltip('Set presence'), findsOneWidget);
    expect(find.byKey(const Key('chat-header-details-button')), findsOneWidget);

    await tester.tap(find.byType(TextField));
    tester.view.viewInsets = const FakeViewPadding(bottom: 600);
    await tester.pump();

    expect(
      find.byKey(const Key('landscape-fullscreen-composer')),
      findsNothing,
    );
    expect(find.text('Tablet Room'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('display metric changes refresh the physical layout size', (
    WidgetTester tester,
  ) async {
    const displayMetricsChannel = MethodChannel('wimsy/display_metrics');
    var physicalHeightInches = 7.0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      displayMetricsChannel,
      (call) async => physicalHeightInches,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        displayMetricsChannel,
        null,
      ),
    );
    tester.view.physicalSize = const Size(2560, 1600);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final service = XmppService();
    const roomJid = 'foldable@conference.example.com';
    final room = RoomEntry(roomJid: roomJid, nick: 'tester', joined: true);
    service.seedConnectedRoomForTesting(room, name: 'Foldable Room');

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

    expect(find.textContaining('Signed in as'), findsOneWidget);

    physicalHeightInches = 4.0;
    tester.view.physicalSize = const Size(2558, 1600);
    await tester.pump();
    await tester.pump();

    expect(find.textContaining('Signed in as'), findsNothing);
    expect(find.byKey(const Key('chat-header-details-button')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('message viewport stays pinned by its lower edge', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final service = XmppService();
    const jid = 'reader@conference.example.com';
    final room = RoomEntry(roomJid: jid, nick: 'tester', joined: true);
    final messages = List.generate(
      40,
      (index) => ChatMessage(
        from: jid,
        to: 'tester@example.com',
        body: 'Message $index with enough text to occupy a visible row',
        timestamp: DateTime.utc(2026, 1, 1, 0, index),
        outgoing: false,
        messageId: 'message-$index',
      ),
    );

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
    service.seedConnectedRoomForTesting(room, name: 'Reader Room');
    service.seedRoomMessages({jid: messages});
    await tester.pumpAndSettle();

    final scrollable = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(const Key('message-list')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    final position = scrollable.position;
    position.jumpTo(position.maxScrollExtent - 160);
    final distanceFromBottom = position.maxScrollExtent - position.pixels;

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump();
    expect(
      position.maxScrollExtent - position.pixels,
      closeTo(distanceFromBottom, 0.01),
    );

    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pump();
    expect(
      position.maxScrollExtent - position.pixels,
      closeTo(distanceFromBottom, 0.01),
    );

    tester.view.physicalSize = const Size(1000, 800);
    await tester.pump();
    expect(
      position.maxScrollExtent - position.pixels,
      closeTo(distanceFromBottom, 0.01),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('selecting a chat does not focus the composer on mobile', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final service = XmppService();
    const jid = 'mobile@example.com';

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: WimsyHome(
          service: service,
          storage: StorageService(),
          notifications: NotificationService(),
          preferences: prefs,
        ),
      ),
    );
    await tester.pump();
    service.seedConnectedRoomForTesting(
      RoomEntry(
        roomJid: 'connected@conference.example.com',
        nick: 'tester',
        joined: true,
      ),
    );
    service.selectChat(null);
    service.seedMessages({
      jid: [
        ChatMessage(
          from: jid,
          to: 'tester@example.com',
          body: 'Most recent message',
          timestamp: DateTime.utc(2026),
          outgoing: false,
          messageId: 'latest',
        ),
      ],
    });
    await tester.pump();

    await tester.tap(find.text(jid));
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.autofocus, isFalse);
    expect(field.focusNode?.hasFocus, isFalse);
    expect(tester.view.viewInsets.bottom, 0);
    expect(find.text('Most recent message'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Login form builds without framework exceptions', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();

    await tester.pumpWidget(
      MaterialApp(
        home: LoginScreen(
          service: XmppService(),
          storage: StorageService(),
          preferences: prefs,
        ),
      ),
    );

    expect(find.text('Remember password on this device'), findsOneWidget);
    expect(find.byKey(const Key('connection-log-panel')), findsOneWidget);
    expect(
      find.text('Connection details will appear here after you tap Connect.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Login link prefills account fields', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final loginLink = ValueNotifier<LoginLinkValues?>(
      const LoginLinkValues(
        jid: 'tester@example.org',
        password: 'test-password',
        displayName: 'Test Person',
      ),
    );
    addTearDown(loginLink.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: LoginScreen(
          service: XmppService(),
          storage: StorageService(),
          preferences: prefs,
          loginLink: loginLink,
        ),
      ),
    );
    await tester.pump();

    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'JID'))
          .controller
          ?.text,
      'tester@example.org',
    );
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Password'))
          .controller
          ?.text,
      'test-password',
    );
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Display name'))
          .controller
          ?.text,
      'Test Person',
    );
  });

  testWidgets('Message composer requests normal sentence text input', (
    WidgetTester tester,
  ) async {
    final controller = TextEditingController();
    final focusNode = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focusNode.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageComposerTextField(
            controller: controller,
            focusNode: focusNode,
            autofocus: false,
            enabled: true,
            onChanged: (_) {},
            onSubmitted: (_) {},
          ),
        ),
      ),
    );

    final composer = tester.widget<TextField>(
      find.byKey(const Key('message-composer-input')),
    );
    expect(composer.keyboardType, TextInputType.text);
    expect(composer.textCapitalization, TextCapitalization.sentences);
    expect(composer.autocorrect, isTrue);
    expect(composer.enableSuggestions, isTrue);
  });

  testWidgets('unconfirmed outgoing message shows a pending clock', (
    WidgetTester tester,
  ) async {
    final message = ChatMessage(
      from: 'alice@example.com',
      to: 'bob@example.com',
      body: 'Still sending',
      timestamp: DateTime.utc(2026),
      outgoing: true,
      messageId: 'pending-message-test',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageBubble(
            message: message,
            senderName: 'You',
            timestamp: '12:00',
            avatarBytes: null,
            chatBareJid: 'bob@example.com',
            isRoom: false,
            service: XmppService(),
            replySenderName: null,
            replyBody: null,
            onReplyTargetTap: null,
            inviteRoomJid: null,
            inviteRoomName: null,
            inviteAvatarBytes: null,
            inviteReason: null,
            onJoinInvite: null,
            selfReactionSenderId: 'alice@example.com',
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

    expect(find.byKey(const Key('pending-message-clock')), findsOneWidget);
    expect(find.bySemanticsLabel('Message sending'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'reply card renders the replied-to message as a nested bubble without '
    'its own avatar or a further nested reply, and tapping it scrolls '
    'instead of opening the action card',
    (WidgetTester tester) async {
      final grandparent = ChatMessage(
        from: 'carol@example.com',
        to: 'bob@example.com',
        body: 'Original message',
        timestamp: DateTime.utc(2026),
        outgoing: false,
        messageId: 'grandparent-message',
      );
      final parent = ChatMessage(
        from: 'alice@example.com',
        to: 'bob@example.com',
        body: 'Replying to carol',
        timestamp: DateTime.utc(2026),
        outgoing: false,
        messageId: 'parent-message',
        replyToId: grandparent.messageId,
      );
      final child = ChatMessage(
        from: 'bob@example.com',
        to: 'alice@example.com',
        body: 'Replying to alice',
        timestamp: DateTime.utc(2026),
        outgoing: true,
        messageId: 'child-message',
        replyToId: parent.messageId,
      );

      var scrolledToId = '';

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(
              message: child,
              senderName: 'You',
              timestamp: '12:00',
              avatarBytes: null,
              chatBareJid: 'alice@example.com',
              isRoom: false,
              service: XmppService(),
              replySenderName: 'alice',
              replyBody: parent.body,
              replyTargetMessage: parent,
              onReplyTargetTap: () => scrolledToId = parent.messageId!,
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

      // The nested bubble shows the replied-to message's own body...
      expect(find.text(parent.body), findsOneWidget);
      // ...and the top-level message's own body is still shown too.
      expect(find.text(child.body), findsOneWidget);
      // The grandparent message (parent's own reply target) must not be
      // rendered anywhere - replies are only ever nested one level deep.
      expect(find.text(grandparent.body), findsNothing);
      // Only the outer message's avatar is shown; the nested reply bubble
      // suppresses its own.
      expect(find.byType(AvatarWithPresence), findsOneWidget);

      await tester.tap(find.text(parent.body));
      await tester.pump();

      // Tapping the nested bubble scrolled to the original message...
      expect(scrolledToId, parent.messageId);
      // ...instead of opening the message action card.
      expect(find.byType(MessageActionCard), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('confirmed outgoing message replaces the pending clock', (
    WidgetTester tester,
  ) async {
    final message = ChatMessage(
      from: 'alice@example.com',
      to: 'bob@example.com',
      body: 'Sent',
      timestamp: DateTime.utc(2026),
      outgoing: true,
      messageId: 'acked-message-test',
      acked: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageBubble(
            message: message,
            senderName: 'You',
            timestamp: '12:00',
            avatarBytes: null,
            chatBareJid: 'bob@example.com',
            isRoom: false,
            service: XmppService(),
            replySenderName: null,
            replyBody: null,
            onReplyTargetTap: null,
            inviteRoomJid: null,
            inviteRoomName: null,
            inviteAvatarBytes: null,
            inviteReason: null,
            onJoinInvite: null,
            selfReactionSenderId: 'alice@example.com',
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

    expect(find.byKey(const Key('pending-message-clock')), findsNothing);
    expect(find.byIcon(Icons.done), findsOneWidget);
  });

  testWidgets('message timestamp stays right-justified in the header row', (
    WidgetTester tester,
  ) async {
    // Regression test: the sender-name `Flexible` and the right-aligned
    // `Spacer` previously both defaulted to flex: 1, so the leftover width
    // was split evenly between them instead of all going to the `Spacer`.
    // Since the name shrinks to its own content width, that meant roughly
    // half of the space meant to push the timestamp to the right margin
    // went unused, leaving it stranded mid-row instead of right-justified.
    final message = ChatMessage(
      from: 'alice@example.com',
      to: 'bob@example.com',
      body: 'Hi',
      timestamp: DateTime.utc(2026),
      outgoing: true,
      messageId: 'alignment-test',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageBubble(
            message: message,
            senderName: 'You',
            timestamp: '12:00',
            avatarBytes: null,
            chatBareJid: 'bob@example.com',
            isRoom: false,
            service: XmppService(),
            replySenderName: null,
            replyBody: null,
            onReplyTargetTap: null,
            inviteRoomJid: null,
            inviteRoomName: null,
            inviteAvatarBytes: null,
            inviteReason: null,
            onJoinInvite: null,
            selfReactionSenderId: 'alice@example.com',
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

    final timestampBox = tester.renderObject(find.text('12:00')) as RenderBox;
    final timestampRight =
        timestampBox.localToGlobal(Offset.zero).dx + timestampBox.size.width;
    // The message list in the real UI pads itself by 16 either side; here
    // the bubble fills the whole 800-wide test viewport, so the timestamp
    // (followed only by its status tick) should sit close to the right
    // edge rather than stranded around the middle of the row.
    expect(timestampRight, greaterThan(750));
  });

  testWidgets('long pressing a message opens its complete action menu', (
    WidgetTester tester,
  ) async {
    var replied = false;
    var reactedWith = '';
    late StateSetter rebuild;
    final message = ChatMessage(
      from: 'bob@example.com',
      to: 'alice@example.com',
      body: 'A message with actions',
      timestamp: DateTime.utc(2026),
      outgoing: false,
      messageId: 'long-press-menu-test',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return Scaffold(
              body: MessageBubble(
                message: message,
                senderName: 'Bob',
                timestamp: '12:00',
                avatarBytes: null,
                chatBareJid: 'bob@example.com',
                isRoom: false,
                service: XmppService(),
                replySenderName: null,
                replyBody: null,
                onReplyTargetTap: null,
                inviteRoomJid: null,
                inviteRoomName: null,
                inviteAvatarBytes: null,
                inviteReason: null,
                onJoinInvite: null,
                selfReactionSenderId: 'alice@example.com',
                recentReactionOptions: const ['👍'],
                onReact: (emoji) => reactedWith = emoji,
                onEdit: null,
                onReply: () => replied = true,
                onAcceptFile: null,
                onDeclineFile: null,
                onFallbackUpload: null,
              ),
            );
          },
        ),
      ),
    );

    await tester.longPress(find.text('A message with actions'));
    await tester.pumpAndSettle();

    expect(find.text('Reply'), findsOneWidget);
    expect(find.text('View XML'), findsOneWidget);
    expect(find.text('👍'), findsOneWidget);

    rebuild(() {});
    await tester.pump();
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();
    expect(replied, isTrue);

    await tester.longPress(find.text('A message with actions'));
    await tester.pumpAndSettle();
    rebuild(() {});
    await tester.pump();
    await tester.tap(find.text('👍'));
    await tester.pumpAndSettle();
    expect(reactedWith, '👍');
  });

  testWidgets(
    'tapping anywhere on a message opens the action card with selectable text',
    (WidgetTester tester) async {
      final message = ChatMessage(
        from: 'bob@example.com',
        to: 'alice@example.com',
        body: 'Tap this message to select its text',
        timestamp: DateTime.utc(2026),
        outgoing: false,
        messageId: 'tap-anywhere-test',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(
              message: message,
              senderName: 'Bob',
              timestamp: '12:00',
              avatarBytes: null,
              chatBareJid: 'bob@example.com',
              isRoom: false,
              service: XmppService(),
              replySenderName: null,
              replyBody: null,
              onReplyTargetTap: null,
              inviteRoomJid: null,
              inviteRoomName: null,
              inviteAvatarBytes: null,
              inviteReason: null,
              onJoinInvite: null,
              selfReactionSenderId: 'alice@example.com',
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

      // A plain tap anywhere in the message body - not a long-press, and
      // not on the avatar/menu icon - should bring up the action card.
      await tester.tap(find.text('Tap this message to select its text'));
      await tester.pumpAndSettle();

      expect(find.text('View XML'), findsOneWidget);
      // The previewed message body is rendered through a real, interactive
      // MessageBubble (no longer wrapped in an actively-ignoring
      // IgnorePointer), so its text remains selectable.
      final ignorePointers = tester
          .widgetList<IgnorePointer>(
            find.ancestor(
              of: find.text('Tap this message to select its text'),
              matching: find.byType(IgnorePointer),
            ),
          )
          .toList();
      expect(ignorePointers.every((widget) => !widget.ignoring), isTrue);
      expect(
        find.descendant(
          of: find.byType(MessageActionCard),
          matching: find.byType(SelectableText),
        ),
        findsWidgets,
      );
    },
  );

  testWidgets(
    'message action card shows a Retract action only for outgoing messages',
    (WidgetTester tester) async {
      var retracted = false;
      final outgoingMessage = ChatMessage(
        from: 'alice@example.com',
        to: 'bob@example.com',
        body: 'Oops, wrong chat',
        timestamp: DateTime.utc(2026),
        outgoing: true,
        messageId: 'outgoing-retract-test',
        // Avoid the perpetually-animating pending-message clock (shown for
        // unacked outgoing messages), which would otherwise keep
        // `pumpAndSettle` from ever settling.
        acked: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(
              message: outgoingMessage,
              senderName: 'Alice',
              timestamp: '12:00',
              avatarBytes: null,
              chatBareJid: 'bob@example.com',
              isRoom: false,
              service: XmppService(),
              replySenderName: null,
              replyBody: null,
              onReplyTargetTap: null,
              inviteRoomJid: null,
              inviteRoomName: null,
              inviteAvatarBytes: null,
              inviteReason: null,
              onJoinInvite: null,
              selfReactionSenderId: 'alice@example.com',
              recentReactionOptions: const [],
              onReact: null,
              onEdit: null,
              onRetract: () => retracted = true,
              onReply: null,
              onAcceptFile: null,
              onDeclineFile: null,
              onFallbackUpload: null,
            ),
          ),
        ),
      );

      await tester.longPress(find.text('Oops, wrong chat'));
      await tester.pumpAndSettle();

      expect(find.text('Retract'), findsOneWidget);
      await tester.tap(find.text('Retract'));
      await tester.pumpAndSettle();
      expect(retracted, isTrue);
    },
  );

  testWidgets(
    'message action card shows a Moderate action when supplied for a MUC message',
    (WidgetTester tester) async {
      var moderated = false;
      final otherMessage = ChatMessage(
        from: 'carol',
        to: 'room@conference.example.com',
        body: 'Spam spam spam',
        timestamp: DateTime.utc(2026),
        outgoing: false,
        stanzaId: 'archive-moderate-test',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(
              message: otherMessage,
              senderName: 'Carol',
              timestamp: '12:00',
              avatarBytes: null,
              chatBareJid: 'room@conference.example.com',
              isRoom: true,
              service: XmppService(),
              replySenderName: null,
              replyBody: null,
              onReplyTargetTap: null,
              inviteRoomJid: null,
              inviteRoomName: null,
              inviteAvatarBytes: null,
              inviteReason: null,
              onJoinInvite: null,
              selfReactionSenderId: 'alice@example.com',
              recentReactionOptions: const [],
              onReact: null,
              onEdit: null,
              onModerate: () => moderated = true,
              onReply: null,
              onAcceptFile: null,
              onDeclineFile: null,
              onFallbackUpload: null,
            ),
          ),
        ),
      );

      await tester.longPress(find.text('Spam spam spam'));
      await tester.pumpAndSettle();

      expect(find.text('Moderate'), findsOneWidget);
      await tester.tap(find.text('Moderate'));
      await tester.pumpAndSettle();
      expect(moderated, isTrue);
    },
  );

  testWidgets(
    'message action card hides the Moderate action when not supplied',
    (WidgetTester tester) async {
      final otherMessage = ChatMessage(
        from: 'carol',
        to: 'room@conference.example.com',
        body: 'Just chatting',
        timestamp: DateTime.utc(2026),
        outgoing: false,
        stanzaId: 'archive-moderate-test-2',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(
              message: otherMessage,
              senderName: 'Carol',
              timestamp: '12:00',
              avatarBytes: null,
              chatBareJid: 'room@conference.example.com',
              isRoom: true,
              service: XmppService(),
              replySenderName: null,
              replyBody: null,
              onReplyTargetTap: null,
              inviteRoomJid: null,
              inviteRoomName: null,
              inviteAvatarBytes: null,
              inviteReason: null,
              onJoinInvite: null,
              selfReactionSenderId: 'alice@example.com',
              recentReactionOptions: const [],
              onReact: null,
              onEdit: null,
              onModerate: null,
              onReply: null,
              onAcceptFile: null,
              onDeclineFile: null,
              onFallbackUpload: null,
            ),
          ),
        ),
      );

      await tester.longPress(find.text('Just chatting'));
      await tester.pumpAndSettle();

      expect(find.text('Moderate'), findsNothing);
    },
  );

  testWidgets(
    'message action card hides the Retract action for incoming messages',
    (WidgetTester tester) async {
      final incomingMessage = ChatMessage(
        from: 'bob@example.com',
        to: 'alice@example.com',
        body: 'Someone else said this',
        timestamp: DateTime.utc(2026),
        outgoing: false,
        messageId: 'incoming-retract-test',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(
              message: incomingMessage,
              senderName: 'Bob',
              timestamp: '12:00',
              avatarBytes: null,
              chatBareJid: 'bob@example.com',
              isRoom: false,
              service: XmppService(),
              replySenderName: null,
              replyBody: null,
              onReplyTargetTap: null,
              inviteRoomJid: null,
              inviteRoomName: null,
              inviteAvatarBytes: null,
              inviteReason: null,
              onJoinInvite: null,
              selfReactionSenderId: 'alice@example.com',
              recentReactionOptions: const [],
              onReact: null,
              onEdit: null,
              onRetract: null,
              onReply: null,
              onAcceptFile: null,
              onDeclineFile: null,
              onFallbackUpload: null,
            ),
          ),
        ),
      );

      await tester.longPress(find.text('Someone else said this'));
      await tester.pumpAndSettle();

      expect(find.text('Retract'), findsNothing);
    },
  );

  testWidgets('message menu can add a known room occupant to contacts', (
    WidgetTester tester,
  ) async {
    var added = false;
    final message = ChatMessage(
      from: 'Bob',
      to: 'room@conference.example.com',
      body: 'Hello from a room',
      timestamp: DateTime.utc(2026),
      outgoing: false,
      messageId: 'room-roster-menu-test',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageBubble(
            message: message,
            senderName: 'Bob',
            timestamp: '12:00',
            avatarBytes: null,
            chatBareJid: 'bob@example.com',
            isRoom: false,
            service: XmppService(),
            replySenderName: null,
            replyBody: null,
            onReplyTargetTap: null,
            inviteRoomJid: null,
            inviteRoomName: null,
            inviteAvatarBytes: null,
            inviteReason: null,
            onJoinInvite: null,
            onAddToRoster: () => added = true,
            selfReactionSenderId: 'Alice',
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

    await tester.longPress(find.text('Hello from a room'));
    await tester.pumpAndSettle();
    expect(find.text('Add to contacts'), findsOneWidget);

    await tester.tap(find.text('Add to contacts'));
    await tester.pump();
    expect(added, isTrue);
  });

  testWidgets('long-press menu waits for the recognizing touch to end', (
    WidgetTester tester,
  ) async {
    final message = ChatMessage(
      from: 'bob@example.com',
      to: 'alice@example.com',
      body: 'Hold this message',
      timestamp: DateTime.utc(2026),
      outgoing: false,
      messageId: 'held-menu-test',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageBubble(
            message: message,
            senderName: 'Bob',
            timestamp: '12:00',
            avatarBytes: null,
            chatBareJid: 'bob@example.com',
            isRoom: false,
            service: XmppService(),
            replySenderName: null,
            replyBody: null,
            onReplyTargetTap: null,
            inviteRoomJid: null,
            inviteRoomName: null,
            inviteAvatarBytes: null,
            inviteReason: null,
            onJoinInvite: null,
            selfReactionSenderId: 'alice@example.com',
            recentReactionOptions: const [],
            onReact: (_) {},
            onEdit: null,
            onReply: () {},
            onAcceptFile: null,
            onDeclineFile: null,
            onFallbackUpload: null,
          ),
        ),
      ),
    );

    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Hold this message')),
    );
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    expect(find.text('Reply'), findsNothing);

    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('Reply'), findsOneWidget);
  });

  testWidgets('bodyless room invitation renders its card and join action', (
    WidgetTester tester,
  ) async {
    var joined = false;
    final message = ChatMessage(
      from: 'juliet@example.com',
      to: 'romeo@example.com',
      body: '',
      timestamp: DateTime.utc(2026),
      outgoing: false,
      messageId: 'invite-card-test',
      inviteRoomJid: 'room@example.com',
      inviteReason: 'Join the discussion',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageBubble(
            message: message,
            senderName: 'Juliet',
            timestamp: '12:00',
            avatarBytes: null,
            chatBareJid: 'bob@example.com',
            isRoom: false,
            service: XmppService(),
            replySenderName: null,
            replyBody: null,
            onReplyTargetTap: null,
            inviteRoomJid: 'room@example.com',
            inviteRoomName: 'Discussion room',
            inviteAvatarBytes: null,
            inviteReason: 'Join the discussion',
            onJoinInvite: () => joined = true,
            selfReactionSenderId: 'romeo@example.com',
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

    expect(find.text('Discussion room'), findsOneWidget);
    expect(find.text('Join the discussion'), findsOneWidget);
    expect(find.text('Join'), findsOneWidget);

    await tester.tap(find.text('Join'));
    expect(joined, isTrue);
  });

  testWidgets('sent room invitation renders a non-interactive card', (
    WidgetTester tester,
  ) async {
    final message = ChatMessage(
      from: 'romeo@example.com',
      to: 'juliet@example.com',
      body: '',
      timestamp: DateTime.utc(2026),
      outgoing: true,
      messageId: 'sent-invite-card-test',
      inviteRoomJid: 'room@example.com',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageBubble(
            message: message,
            senderName: 'You',
            timestamp: '12:00',
            avatarBytes: null,
            chatBareJid: 'bob@example.com',
            isRoom: false,
            service: XmppService(),
            replySenderName: null,
            replyBody: null,
            onReplyTargetTap: null,
            inviteRoomJid: 'room@example.com',
            inviteRoomName: 'Discussion room',
            inviteAvatarBytes: null,
            inviteReason: null,
            onJoinInvite: null,
            selfReactionSenderId: 'romeo@example.com',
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

    expect(find.text('Discussion room'), findsOneWidget);
    expect(find.text('room@example.com'), findsOneWidget);
    expect(find.text('Join'), findsNothing);
  });

  testWidgets('Login screen displays and clears live connection logs', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();

    final service = XmppService();
    await tester.pumpWidget(
      MaterialApp(
        home: LoginScreen(
          service: service,
          storage: StorageService(),
          preferences: prefs,
        ),
      ),
    );

    service.simulateInitialConnectForTesting();
    Log.i('LoginTest', 'Negotiating secure connection');
    await tester.pump();

    expect(
      find.textContaining('Negotiating secure connection'),
      findsOneWidget,
    );

    service.seedConnectedRoomForTesting(
      RoomEntry(roomJid: 'room@example.com', joined: true),
    );
    Log.i('LoginTest', 'Runtime traffic is not retained');
    await tester.pump();
    expect(
      find.textContaining('Runtime traffic is not retained'),
      findsNothing,
    );

    await tester.ensureVisible(find.text('Clear'));
    await tester.tap(find.text('Clear'));
    await tester.pump();

    expect(find.textContaining('Negotiating secure connection'), findsNothing);
  });

  testWidgets('Stop button cancels connecting and re-enables inputs', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final service = _ConnectingXmppService();

    await tester.pumpWidget(
      MaterialApp(
        home: AnimatedBuilder(
          animation: service,
          builder: (context, _) => LoginScreen(
            service: service,
            storage: StorageService(),
            preferences: prefs,
          ),
        ),
      ),
    );

    expect(find.byKey(const Key('stop-connecting-button')), findsOneWidget);
    expect(
      tester.widget<TextField>(find.widgetWithText(TextField, 'JID')).enabled,
      isFalse,
    );

    await tester.ensureVisible(find.byKey(const Key('stop-connecting-button')));
    await tester.tap(find.byKey(const Key('stop-connecting-button')));
    await tester.pump();

    expect(service.disconnectCalled, isTrue);
    expect(find.byKey(const Key('stop-connecting-button')), findsNothing);
    expect(
      tester.widget<TextField>(find.widgetWithText(TextField, 'JID')).enabled,
      isTrue,
    );
  });

  testWidgets('Manual connection offers each native transport protocol', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();

    await tester.pumpWidget(
      MaterialApp(
        home: LoginScreen(
          service: XmppService(),
          storage: StorageService(),
          preferences: prefs,
        ),
      ),
    );

    await tester.tap(find.text('Manual connection'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('manual-transport-selector')), findsOneWidget);

    await tester.ensureVisible(
      find.byKey(const Key('manual-transport-selector')),
    );
    await tester.tap(find.byKey(const Key('manual-transport-selector')));
    await tester.pumpAndSettle();
    expect(find.text('StartTLS'), findsWidgets);
    expect(find.text('Direct TLS'), findsOneWidget);
    expect(find.text('QUIC'), findsOneWidget);
  });

  testWidgets(
    'portrait phone composer has expandable attachment button with options',
    (WidgetTester tester) async {
      final previousFilePicker = FilePickerPlatform.instance;
      FilePickerPlatform.instance = _FakeFilePickerPlatform();
      addTearDown(() => FilePickerPlatform.instance = previousFilePicker);

      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      SharedPreferences.setMockInitialValues({});
      final prefs = await PreferencesService.load();
      final room = RoomEntry(
        roomJid: 'general@conference.example.com',
        nick: 'tester',
        joined: true,
      );
      final service = XmppService()
        ..seedConnectedRoomForTesting(room, name: 'General');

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

      // Verify the single '+' attachments button exists and distinct attachment buttons are not directly in composer.
      final attachmentButton = find.byTooltip('Attachments');
      expect(attachmentButton, findsOneWidget);
      expect(
        find.descendant(of: attachmentButton, matching: find.byIcon(Icons.add)),
        findsOneWidget,
      );
      expect(find.byTooltip('Send file'), findsNothing);
      expect(find.byTooltip('Send photo'), findsNothing);
      expect(find.byTooltip('Send mini app'), findsNothing);

      // Tap the attachments '+' button to open the popup menu.
      await tester.tap(attachmentButton);
      await tester.pumpAndSettle();

      // Verify all attachment options are visible in the popup menu.
      expect(find.text('Send file'), findsOneWidget);
      expect(find.byIcon(Icons.attach_file), findsOneWidget);
      expect(find.text('Send photo'), findsOneWidget);
      expect(find.byIcon(Icons.photo_camera), findsOneWidget);
      expect(find.text('Send mini app'), findsOneWidget);
      expect(find.byIcon(Icons.widgets_outlined), findsOneWidget);

      // Dismiss menu.
      await tester.tap(find.text('Send file'));
      await tester.pumpAndSettle();
      expect(find.text('Send mini app'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('attachments button is disabled when chat cannot be sent to', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.load();
    final room = RoomEntry(
      roomJid: 'inactive@conference.example.com',
      nick: 'tester',
      joined: false,
    );
    final service = XmppService();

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
    service.seedConnectedRoomForTesting(room, name: 'Inactive Room');
    await tester.pump();

    final popup = tester.widget<PopupMenuButton<dynamic>>(
      find.byWidgetPredicate(
        (w) => w is PopupMenuButton && w.tooltip == 'Attachments',
      ),
    );
    expect(popup.enabled, isFalse);
  });
}
