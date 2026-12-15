import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/models/chat_message.dart';
import 'package:wimsy/models/contact_entry.dart';
import 'package:wimsy/xmpp/muc_invite.dart';
import 'package:wimsy/xmpp/xmpp_service.dart';
import 'package:xmpp_stone/xmpp_stone.dart';

void main() {
  const room = 'room@conference.example.com';

  test('direct invite creates a pending entry, not a bookmark', () {
    final service = XmppService();
    service.handleDirectInviteForTesting(
      'alice@example.com',
      MucDirectInvite(roomJid: room, reason: 'join us', password: 'pw'),
    );

    final invite = service.pendingRoomInvites.single;
    expect(invite.roomJid, room);
    expect(invite.inviterJid, 'alice@example.com');
    expect(invite.reason, 'join us');
    expect(invite.password, 'pw');
    expect(service.contacts, isEmpty);
  });

  test(
    'direct invite is surfaced regardless of source (live, MAM or carbon)',
    () {
      // Regression test: xmpp_service used to only register a pending
      // invite when the stanza was observed live, so an invite replayed
      // from a XEP-0313 MAM catch-up (e.g. received while offline) or
      // mirrored via a XEP-0280 carbon was silently dropped. The handler
      // no longer takes a source, so it can't special-case 'live' again.
      for (final inviter in [
        'mam-inviter@example.com',
        'carbon-inviter@example.com',
        'live-inviter@example.com',
      ]) {
        final service = XmppService();
        service.handleDirectInviteForTesting(
          inviter,
          MucDirectInvite(roomJid: room),
        );
        expect(service.pendingRoomInvites, hasLength(1));
        expect(service.pendingRoomInvites.single.inviterJid, inviter);
      }
    },
  );

  test('mediated invite creates a pending entry', () {
    final service = XmppService();
    final stanza = MessageStanza('id1', MessageStanzaType.NORMAL);
    service.handleMediatedInviteForTesting(
      stanza,
      MucMediatedInvite(roomJid: room, inviterJid: 'bob@example.com'),
    );

    final invite = service.pendingRoomInvites.single;
    expect(invite.mediated, isTrue);
    expect(invite.inviterJid, 'bob@example.com');
  });

  test('duplicate invites to the same room are ignored', () {
    final service = XmppService();
    final invite = MucDirectInvite(roomJid: room);
    service.handleDirectInviteForTesting('alice@example.com', invite);
    service.handleDirectInviteForTesting('bob@example.com', invite);
    expect(service.pendingRoomInvites, hasLength(1));
  });

  test('invites to an already-joined room are ignored', () {
    final invite = MucDirectInvite(roomJid: room);
    final service = XmppService()..markRoomJoinedForTesting(room);
    service.handleDirectInviteForTesting('alice@example.com', invite);
    expect(service.pendingRoomInvites, isEmpty);
  });

  test(
    'invites to a bookmarked-but-not-joined room are still surfaced',
    () {
      // A bookmark alone (e.g. autojoin failed, or the room was bookmarked
      // on another device) should not hide a new invite - only an active
      // join should.
      final invite = MucDirectInvite(roomJid: room);
      final service = XmppService()
        ..seedBookmarks([ContactEntry(jid: room, isBookmark: true)]);
      service.handleDirectInviteForTesting('alice@example.com', invite);
      expect(service.pendingRoomInvites, hasLength(1));
    },
  );

  test('declining discards the entry without bookmarking', () {
    final service = XmppService();
    service.handleDirectInviteForTesting(
      'alice@example.com',
      MucDirectInvite(roomJid: room),
    );

    service.declineRoomInvite(room);

    expect(service.pendingRoomInvites, isEmpty);
    expect(service.contacts, isEmpty);
  });

  test(
    'accept fails and keeps the invite when bookmarks are unavailable',
    () async {
      final service = XmppService();
      service.handleDirectInviteForTesting(
        'alice@example.com',
        MucDirectInvite(roomJid: room),
      );

      expect(await service.acceptRoomInvite(room), isFalse);
      expect(service.pendingRoomInvites, hasLength(1));
    },
  );

  test(
    'a brand-new mediated invite is recorded with its invite card metadata, '
    'not as an empty message',
    () {
      // Regression test: _addMessage used to never thread inviteRoomJid/
      // inviteReason/invitePassword through to a *brand-new* ChatMessage
      // (only the merge-into-an-existing-messageId path did), so a first-
      // time mediated invitation was stored with an empty body and no
      // invite metadata at all - rendering as a bare empty message bubble
      // instead of an "Invitation to <room>" card.
      final service = XmppService();
      final stanza = MessageStanza('id1', MessageStanzaType.NORMAL);
      service.handleMediatedInviteForTesting(
        stanza,
        MucMediatedInvite(
          roomJid: room,
          inviterJid: 'bob@example.com',
          reason: 'join us',
          password: 'pw',
        ),
      );

      final message = service.messagesFor('bob@example.com').single;
      expect(message.inviteRoomJid, room);
      expect(message.inviteReason, 'join us');
      expect(message.invitePassword, 'pw');
    },
  );

  test(
    'a long-since-accepted mediated invite stops showing as a message and '
    'its leftover 1:1 chat disappears once the room is joined',
    () {
      // Regression test: previously an accepted mediated MUC invitation's
      // message (stored with inviteRoomJid set, in the inviter's 1:1 chat)
      // was never cleared, so it kept rendering an "Invitation to <room>"
      // card forever - or, for messages predating that card, as an empty
      // bubble - in a leftover 1:1 chat with the inviter that was never
      // otherwise messaged.
      final service = XmppService();
      final stanza = MessageStanza('id1', MessageStanzaType.NORMAL);
      service.handleMediatedInviteForTesting(
        stanza,
        MucMediatedInvite(roomJid: room, inviterJid: 'bob@example.com'),
      );

      // Before the room is joined, the invite message and its 1:1 chat with
      // the inviter are both still visible.
      expect(service.messagesFor('bob@example.com'), hasLength(1));
      expect(
        service.contacts.map((c) => c.jid),
        contains('bob@example.com'),
      );

      service.markRoomJoinedForTesting(room);

      // Once the invitation has been accepted (the room is joined), the
      // resolved invite message is hidden and the now-empty leftover chat
      // with the inviter no longer appears in the contact/chat list.
      expect(service.messagesFor('bob@example.com'), isEmpty);
      expect(
        service.contacts.map((c) => c.jid),
        isNot(contains('bob@example.com')),
      );
    },
  );

  test(
    'a legacy, truly content-less message (predating invite metadata) is '
    'hidden along with its otherwise-unmessaged contact',
    () {
      // Covers historical records stored by older app versions that never
      // carried invite metadata at all: an empty body, no oobUrl, no
      // attachment, nothing to render. Such a message is content-less
      // regardless of _isResolvedInvite, so the message and its leftover
      // contact should disappear just like a resolved invite does.
      final service = XmppService();
      service.seedMessages({
        'carol@example.com': [
          ChatMessage(
            from: 'carol@example.com',
            to: 'me@example.com',
            body: '',
            timestamp: DateTime(2020),
            outgoing: false,
          ),
        ],
      });

      expect(service.messagesFor('carol@example.com'), isEmpty);
      expect(
        service.contacts.map((c) => c.jid),
        isNot(contains('carol@example.com')),
      );
    },
  );

  test(
    'a contact with real messages besides a resolved invite stays visible',
    () {
      final service = XmppService()
        ..seedConnectedChatForTesting('bob@example.com');
      final stanza = MessageStanza('id1', MessageStanzaType.NORMAL);
      service.handleMediatedInviteForTesting(
        stanza,
        MucMediatedInvite(roomJid: room, inviterJid: 'bob@example.com'),
      );
      service.sendMessage(toBareJid: 'bob@example.com', text: 'hi there');

      service.markRoomJoinedForTesting(room);

      final messages = service.messagesFor('bob@example.com');
      expect(messages, hasLength(1));
      expect(messages.single.body, 'hi there');
      expect(
        service.contacts.map((c) => c.jid),
        contains('bob@example.com'),
      );
    },
  );

  test(
    'isDisplayableMessage flags resolved invites and legacy empty messages '
    'as non-displayable, so notification dispatch can skip them',
    () {
      // Regression test for the periodic-renotification bug: a resolved
      // invite (or a legacy content-less message) is hidden from the chat
      // UI entirely, so the user can never open it to mark it read - it
      // would otherwise stay "unseen" forever and main.dart's
      // _handleIncomingMessage would keep re-firing a notification for it
      // on every reconnect/MAM replay. isDisplayableMessage is the public
      // hook main.dart uses to suppress that.
      final service = XmppService();
      final stanza = MessageStanza('id1', MessageStanzaType.NORMAL);
      service.handleMediatedInviteForTesting(
        stanza,
        MucMediatedInvite(roomJid: room, inviterJid: 'bob@example.com'),
      );
      final invite = service.messagesFor('bob@example.com').single;
      expect(service.isDisplayableMessage(invite), isTrue);

      service.markRoomJoinedForTesting(room);
      // Same message object: only the room's join state changed, which is
      // what _isResolvedInvite (and so isDisplayableMessage) re-evaluates.
      expect(service.isDisplayableMessage(invite), isFalse);

      final legacyEmpty = ChatMessage(
        from: 'carol@example.com',
        to: 'me@example.com',
        body: '',
        timestamp: DateTime(2020),
        outgoing: false,
      );
      expect(service.isDisplayableMessage(legacyEmpty), isFalse);

      final normal = ChatMessage(
        from: 'carol@example.com',
        to: 'me@example.com',
        body: 'hi there',
        timestamp: DateTime(2020),
        outgoing: false,
      );
      expect(service.isDisplayableMessage(normal), isTrue);
    },
  );
}
