import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:xmpp_stone/xmpp_stone.dart';

class TestConnection extends Connection {
  TestConnection(super.account);

  AbstractStanza? lastWrittenStanza;

  @override
  void writeStanza(AbstractStanza stanza) {
    lastWrittenStanza = stanza;
  }

  @override
  void writeNonza(Nonza nonza) {}

  @override
  void write(Object? message) {}
}

PresenceStanza _buildMucPresence({
  required String fromFullJid,
  required String nick,
  required bool unavailable,
  String? realJid,
  String? role,
  String? affiliation,
  String? statusText,
  PresenceShowElement? show,
}) {
  final stanza = unavailable
      ? PresenceStanza.withType(PresenceType.UNAVAILABLE)
      : PresenceStanza();
  stanza.fromJid = Jid.fromFullJid('$fromFullJid/$nick');
  final x = XmppElement()..name = 'x';
  x.addAttribute(XmppAttribute('xmlns', 'http://jabber.org/protocol/muc#user'));
  final item = XmppElement()..name = 'item';
  item.addAttribute(XmppAttribute('role', role ?? 'participant'));
  item.addAttribute(XmppAttribute('affiliation', affiliation ?? 'member'));
  if (realJid != null) {
    item.addAttribute(XmppAttribute('jid', realJid));
  }
  x.addChild(item);
  final mucStatusCode = XmppElement()..name = 'status';
  mucStatusCode.addAttribute(XmppAttribute('code', '110'));
  x.addChild(mucStatusCode);
  stanza.addChild(x);
  if (statusText != null) {
    // The free-text presence `<status/>` (no `code` attribute) is distinct
    // from the MUC numeric `<status code="..."/>` elements above.
    stanza.status = statusText;
  }
  if (show != null) {
    stanza.show = show;
  }
  return stanza;
}

void main() {
  test('MUC join builds presence stanza', () {
    final account = XmppAccountSettings(
      'test',
      'user',
      'example.com',
      'pass',
      5222,
    );
    final connection = TestConnection(account);
    final muc = connection.getMucModule();

    muc.joinRoom(Jid.fromFullJid('room@conference.example'), 'nick');

    final stanza = connection.lastWrittenStanza as PresenceStanza;
    expect(stanza.toJid?.fullJid, 'room@conference.example/nick');
    final x = stanza.getChild('x');
    expect(x?.getAttribute('xmlns')?.value, 'http://jabber.org/protocol/muc');
  });

  test('MUC groupchat message emits stream', () async {
    final account = XmppAccountSettings(
      'test',
      'user',
      'example.com',
      'pass',
      5222,
    );
    final connection = TestConnection(account);
    final muc = connection.getMucModule();

    final message = MessageStanza('m1', MessageStanzaType.GROUPCHAT);
    message.fromJid = Jid.fromFullJid('room@conference.example/alice');
    message.body = 'Hello room';

    final completer = Completer<MucMessage>();
    final sub = muc.roomMessageStream.listen((event) {
      completer.complete(event);
    });

    connection.fireNewStanzaEvent(message);

    final received = await completer.future.timeout(const Duration(seconds: 1));
    await sub.cancel();

    expect(received.roomJid, 'room@conference.example');
    expect(received.nick, 'alice');
    expect(received.body, 'Hello room');
  });

  test('MUC groupchat message exposes replace id', () async {
    final account = XmppAccountSettings(
      'test',
      'user',
      'example.com',
      'pass',
      5222,
    );
    final connection = TestConnection(account);
    final muc = connection.getMucModule();

    final message = MessageStanza('m2', MessageStanzaType.GROUPCHAT);
    message.fromJid = Jid.fromFullJid('room@conference.example/alice');
    message.body = 'Corrected';
    final replace = XmppElement()..name = 'replace';
    replace.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:message-correct:0'));
    replace.addAttribute(XmppAttribute('id', 'orig-1'));
    message.addChild(replace);

    final completer = Completer<MucMessage>();
    final sub = muc.roomMessageStream.listen((event) {
      completer.complete(event);
    });

    connection.fireNewStanzaEvent(message);

    final received = await completer.future.timeout(const Duration(seconds: 1));
    await sub.cancel();

    expect(received.replaceId, 'orig-1');
  });

  test(
    'MUC groupchat message exposes reply id and the room stanza-id for a '
    'live message',
    () async {
      final account = XmppAccountSettings(
        'test',
        'user',
        'example.com',
        'pass',
        5222,
      );
      final connection = TestConnection(account);
      final muc = connection.getMucModule();

      final message = MessageStanza('m2b', MessageStanzaType.GROUPCHAT);
      message.fromJid = Jid.fromFullJid('room@conference.example/alice');
      message.body = 'Replying to you';
      final reply = XmppElement()..name = 'reply';
      reply.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:reply:0'));
      reply.addAttribute(XmppAttribute('id', 'orig-live-1'));
      reply.addAttribute(XmppAttribute('to', 'room@conference.example/bob'));
      message.addChild(reply);
      final stanzaId = XmppElement()..name = 'stanza-id';
      stanzaId.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:sid:0'));
      stanzaId.addAttribute(XmppAttribute('id', 'room-stanza-id-1'));
      stanzaId.addAttribute(
        XmppAttribute('by', 'room@conference.example'),
      );
      message.addChild(stanzaId);

      final completer = Completer<MucMessage>();
      final sub = muc.roomMessageStream.listen((event) {
        completer.complete(event);
      });

      connection.fireNewStanzaEvent(message);

      final received =
          await completer.future.timeout(const Duration(seconds: 1));
      await sub.cancel();

      expect(received.source, 'live');
      expect(received.replyToId, 'orig-live-1');
      expect(received.replyToJid, 'room@conference.example/bob');
      // Live messages carry the room-applied XEP-0359 stanza-id directly on
      // the stanza itself, per XEP-0461 - this is what a reply built from
      // this message must reference.
      expect(received.stanzaId, 'room-stanza-id-1');
      expect(received.mamResultId, isNull);
    },
  );

  test(
    'MUC groupchat message exposes reply id for a MAM-replayed message and '
    'falls back to the MAM result id when no stanza-id element is '
    'forwarded',
    () async {
      final account = XmppAccountSettings(
        'test',
        'user',
        'example.com',
        'pass',
        5222,
      );
      final connection = TestConnection(account);
      final muc = connection.getMucModule();

      final message = MessageStanza('m2c', MessageStanzaType.GROUPCHAT);
      message.fromJid = Jid.fromFullJid('room@conference.example');
      final result = XmppElement()..name = 'result';
      result.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:mam:2'));
      result.addAttribute(XmppAttribute('id', 'mam-archive-id-1'));
      final forwarded = XmppElement()..name = 'forwarded';
      final delay = XmppElement()..name = 'delay';
      delay.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:delay'));
      delay.addAttribute(XmppAttribute('stamp', '2024-01-02T03:04:05Z'));
      forwarded.addChild(delay);
      final inner = XmppElement()..name = 'message';
      inner.addAttribute(
        XmppAttribute('from', 'room@conference.example/alice'),
      );
      inner.addAttribute(XmppAttribute('type', 'groupchat'));
      inner.addAttribute(XmppAttribute('id', 'orig-sender-id'));
      inner.addChild(
        XmppElement()
          ..name = 'body'
          ..textValue = 'Replying to you, from history',
      );
      final reply = XmppElement()..name = 'reply';
      reply.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:reply:0'));
      reply.addAttribute(XmppAttribute('id', 'orig-mam-1'));
      reply.addAttribute(XmppAttribute('to', 'room@conference.example/bob'));
      inner.addChild(reply);
      // Deliberately no <stanza-id/> child on the forwarded message - some
      // servers omit it from MAM replays, relying on the enveloping MAM
      // <result id="..."/> as the equivalent XEP-0359 archive id instead.
      forwarded.addChild(inner);
      result.addChild(forwarded);
      message.addChild(result);

      final completer = Completer<MucMessage>();
      final sub = muc.roomMessageStream.listen((event) {
        completer.complete(event);
      });

      connection.fireNewStanzaEvent(message);

      final received =
          await completer.future.timeout(const Duration(seconds: 1));
      await sub.cancel();

      expect(received.source, 'mam');
      expect(received.replyToId, 'orig-mam-1');
      expect(received.replyToJid, 'room@conference.example/bob');
      expect(received.stanzaId, isNull);
      expect(received.mamResultId, 'mam-archive-id-1');
    },
  );

  test('MUC groupchat message exposes retract id', () async {
    final account = XmppAccountSettings(
      'test',
      'user',
      'example.com',
      'pass',
      5222,
    );
    final connection = TestConnection(account);
    final muc = connection.getMucModule();

    final message = MessageStanza('m3', MessageStanzaType.GROUPCHAT);
    message.fromJid = Jid.fromFullJid('room@conference.example/alice');
    final retract = XmppElement()..name = 'retract';
    retract.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:message-retract:1'));
    retract.addAttribute(XmppAttribute('id', 'orig-2'));
    message.addChild(retract);

    final completer = Completer<MucMessage>();
    final sub = muc.roomMessageStream.listen((event) {
      completer.complete(event);
    });

    connection.fireNewStanzaEvent(message);

    final received = await completer.future.timeout(const Duration(seconds: 1));
    await sub.cancel();

    expect(received.retractId, 'orig-2');
  });

  test(
    'MUC groupchat retraction exposes the sender occupant-id, for '
    'XEP-0424 retraction authorisation',
    () async {
      final account = XmppAccountSettings(
        'test',
        'user',
        'example.com',
        'pass',
        5222,
      );
      final connection = TestConnection(account);
      final muc = connection.getMucModule();

      final message = MessageStanza('m3b', MessageStanzaType.GROUPCHAT);
      message.fromJid = Jid.fromFullJid('room@conference.example/alice');
      final retract = XmppElement()..name = 'retract';
      retract.addAttribute(
        XmppAttribute('xmlns', 'urn:xmpp:message-retract:1'),
      );
      retract.addAttribute(XmppAttribute('id', 'orig-2b'));
      message.addChild(retract);
      final occupantId = XmppElement()..name = 'occupant-id';
      occupantId.addAttribute(
        XmppAttribute('xmlns', 'urn:xmpp:occupant-id:0'),
      );
      occupantId.addAttribute(XmppAttribute('id', 'occ-alice-1'));
      message.addChild(occupantId);

      final completer = Completer<MucMessage>();
      final sub = muc.roomMessageStream.listen((event) {
        completer.complete(event);
      });

      connection.fireNewStanzaEvent(message);

      final received =
          await completer.future.timeout(const Duration(seconds: 1));
      await sub.cancel();

      expect(received.retractId, 'orig-2b');
      expect(received.occupantId, 'occ-alice-1');
    },
  );

  test(
    'MUC groupchat message exposes a XEP-0425 moderation notice',
    () async {
      final account = XmppAccountSettings(
        'test',
        'user',
        'example.com',
        'pass',
        5222,
      );
      final connection = TestConnection(account);
      final muc = connection.getMucModule();

      final message = MessageStanza('m3c', MessageStanzaType.GROUPCHAT);
      message.fromJid = Jid.fromFullJid('room@conference.example');
      final applyTo = XmppElement()..name = 'apply-to';
      applyTo.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:fasten:0'));
      applyTo.addAttribute(XmppAttribute('id', 'archive-stanza-id-1'));
      final moderated = XmppElement()..name = 'moderated';
      moderated.addAttribute(
        XmppAttribute('xmlns', 'urn:xmpp:message-moderate:0'),
      );
      moderated.addAttribute(
        XmppAttribute('by', 'room@conference.example/firstwitch'),
      );
      final retract = XmppElement()..name = 'retract';
      retract.addAttribute(
        XmppAttribute('xmlns', 'urn:xmpp:message-retract:1'),
      );
      moderated.addChild(retract);
      final reason = XmppElement()..name = 'reason';
      reason.textValue = 'Insults';
      moderated.addChild(reason);
      applyTo.addChild(moderated);
      message.addChild(applyTo);

      final completer = Completer<MucMessage>();
      final sub = muc.roomMessageStream.listen((event) {
        completer.complete(event);
      });

      connection.fireNewStanzaEvent(message);

      final received =
          await completer.future.timeout(const Duration(seconds: 1));
      await sub.cancel();

      expect(received.moderateApplyToId, 'archive-stanza-id-1');
      expect(received.moderatedBy, 'room@conference.example/firstwitch');
      expect(received.moderationReason, 'Insults');
    },
  );

  test(
    'MUC groupchat moderation notice without a reason exposes null reason',
    () async {
      final account = XmppAccountSettings(
        'test',
        'user',
        'example.com',
        'pass',
        5222,
      );
      final connection = TestConnection(account);
      final muc = connection.getMucModule();

      final message = MessageStanza('m3d', MessageStanzaType.GROUPCHAT);
      message.fromJid = Jid.fromFullJid('room@conference.example');
      final applyTo = XmppElement()..name = 'apply-to';
      applyTo.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:fasten:0'));
      applyTo.addAttribute(XmppAttribute('id', 'archive-stanza-id-2'));
      final moderated = XmppElement()..name = 'moderated';
      moderated.addAttribute(
        XmppAttribute('xmlns', 'urn:xmpp:message-moderate:0'),
      );
      final retract = XmppElement()..name = 'retract';
      retract.addAttribute(
        XmppAttribute('xmlns', 'urn:xmpp:message-retract:1'),
      );
      moderated.addChild(retract);
      applyTo.addChild(moderated);
      message.addChild(applyTo);

      final completer = Completer<MucMessage>();
      final sub = muc.roomMessageStream.listen((event) {
        completer.complete(event);
      });

      connection.fireNewStanzaEvent(message);

      final received =
          await completer.future.timeout(const Duration(seconds: 1));
      await sub.cancel();

      expect(received.moderateApplyToId, 'archive-stanza-id-2');
      expect(received.moderationReason, isNull);
    },
  );

  test(
    'MUC groupchat message exposes a plain XEP-0424 MAM retraction '
    'tombstone',
    () async {
      final account = XmppAccountSettings(
        'test',
        'user',
        'example.com',
        'pass',
        5222,
      );
      final connection = TestConnection(account);
      final muc = connection.getMucModule();

      final message = MessageStanza('m3e', MessageStanzaType.GROUPCHAT);
      message.fromJid = Jid.fromFullJid('room@conference.example');
      final retracted = XmppElement()..name = 'retracted';
      retracted.addAttribute(
        XmppAttribute('xmlns', 'urn:xmpp:message-retract:1'),
      );
      retracted.addAttribute(
        XmppAttribute('stamp', '2019-09-20T23:09:32Z'),
      );
      message.addChild(retracted);

      final completer = Completer<MucMessage>();
      final sub = muc.roomMessageStream.listen((event) {
        completer.complete(event);
      });

      connection.fireNewStanzaEvent(message);

      final received =
          await completer.future.timeout(const Duration(seconds: 1));
      await sub.cancel();

      expect(received.retractionTombstoneStamp, DateTime.parse('2019-09-20T23:09:32Z'));
      expect(received.isModerationTombstone, isFalse);
    },
  );

  test(
    'MUC groupchat message exposes a XEP-0425 MAM moderation tombstone '
    'with a reason',
    () async {
      final account = XmppAccountSettings(
        'test',
        'user',
        'example.com',
        'pass',
        5222,
      );
      final connection = TestConnection(account);
      final muc = connection.getMucModule();

      final message = MessageStanza('m3f', MessageStanzaType.GROUPCHAT);
      message.fromJid = Jid.fromFullJid('room@conference.example');
      final moderated = XmppElement()..name = 'moderated';
      moderated.addAttribute(
        XmppAttribute('xmlns', 'urn:xmpp:message-moderate:0'),
      );
      moderated.addAttribute(
        XmppAttribute('by', 'room@conference.example/thirdwitch'),
      );
      final retracted = XmppElement()..name = 'retracted';
      retracted.addAttribute(
        XmppAttribute('xmlns', 'urn:xmpp:message-retract:1'),
      );
      retracted.addAttribute(
        XmppAttribute('stamp', '2019-09-20T23:09:32Z'),
      );
      moderated.addChild(retracted);
      final reason = XmppElement()..name = 'reason';
      reason.textValue = 'Insults';
      moderated.addChild(reason);
      message.addChild(moderated);

      final completer = Completer<MucMessage>();
      final sub = muc.roomMessageStream.listen((event) {
        completer.complete(event);
      });

      connection.fireNewStanzaEvent(message);

      final received =
          await completer.future.timeout(const Duration(seconds: 1));
      await sub.cancel();

      expect(received.isModerationTombstone, isTrue);
      expect(received.tombstoneModeratedBy, 'room@conference.example/thirdwitch');
      expect(received.tombstoneReason, 'Insults');
      expect(received.retractionTombstoneStamp, DateTime.parse('2019-09-20T23:09:32Z'));
    },
  );

  test('MUC presence emits occupant updates', () async {
    final account = XmppAccountSettings(
      'test',
      'user',
      'example.com',
      'pass',
      5222,
    );
    final connection = TestConnection(account);
    final muc = connection.getMucModule();

    final presence = _buildMucPresence(
      fromFullJid: 'room@conference.example',
      nick: 'me',
      unavailable: false,
      realJid: 'me@example.com/resource',
    );

    final completer = Completer<MucPresenceUpdate>();
    final sub = muc.roomPresenceStream.listen((event) {
      completer.complete(event);
    });

    connection.fireNewStanzaEvent(presence);

    final update = await completer.future.timeout(const Duration(seconds: 1));
    await sub.cancel();

    expect(update.roomJid, 'room@conference.example');
    expect(update.realJid, 'me@example.com/resource');
    expect(update.nick, 'me');
    expect(update.isSelf, true);
    expect(update.unavailable, false);
  });

  test(
    'MUC presence update captures role, affiliation, and status text',
    () async {
      final account = XmppAccountSettings(
        'test',
        'user',
        'example.com',
        'pass',
        5222,
      );
      final connection = TestConnection(account);
      final muc = connection.getMucModule();

      final presence = _buildMucPresence(
        fromFullJid: 'room@conference.example',
        nick: 'alice',
        unavailable: false,
        role: 'moderator',
        affiliation: 'owner',
        statusText: 'Away at lunch',
        show: PresenceShowElement.AWAY,
      );

      final completer = Completer<MucPresenceUpdate>();
      final sub = muc.roomPresenceStream.listen((event) {
        completer.complete(event);
      });

      connection.fireNewStanzaEvent(presence);

      final update = await completer.future.timeout(
        const Duration(seconds: 1),
      );
      await sub.cancel();

      expect(update.nick, 'alice');
      expect(update.role, 'moderator');
      expect(update.affiliation, 'owner');
      expect(update.status, 'Away at lunch');
      expect(update.show, PresenceShowElement.AWAY);
    },
  );

  test('MUC presence update defaults show to null when absent', () async {
    final account = XmppAccountSettings(
      'test',
      'user',
      'example.com',
      'pass',
      5222,
    );
    final connection = TestConnection(account);
    final muc = connection.getMucModule();

    final presence = _buildMucPresence(
      fromFullJid: 'room@conference.example',
      nick: 'bob',
      unavailable: false,
    );

    final completer = Completer<MucPresenceUpdate>();
    final sub = muc.roomPresenceStream.listen((event) {
      completer.complete(event);
    });

    connection.fireNewStanzaEvent(presence);

    final update = await completer.future.timeout(const Duration(seconds: 1));
    await sub.cancel();

    expect(update.nick, 'bob');
    expect(update.show, isNull);
  });
}
