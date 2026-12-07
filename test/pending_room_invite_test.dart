import 'package:flutter_test/flutter_test.dart';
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
}
