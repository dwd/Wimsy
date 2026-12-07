import 'dart:async';

import 'package:collection/collection.dart' show IterableExtension;
import 'package:xmpp_stone/src/Connection.dart';
import 'package:xmpp_stone/src/data/Jid.dart';
import 'package:xmpp_stone/src/elements/XmppAttribute.dart';
import 'package:xmpp_stone/src/elements/XmppElement.dart';
import 'package:xmpp_stone/src/elements/stanzas/AbstractStanza.dart';
import 'package:xmpp_stone/src/elements/stanzas/MessageStanza.dart';
import 'package:xmpp_stone/src/elements/stanzas/PresenceStanza.dart';

/// Emitted when a MUC join attempt is rejected by the server with a
/// presence stanza of type="error". The [roomJid] is the bare JID of the
/// room and [errorCondition] is the XMPP error condition element name
/// (e.g. "registration-required", "forbidden", "not-allowed").
class MucJoinError {
  MucJoinError({required this.roomJid, required this.errorCondition});

  final String roomJid;
  final String errorCondition;
}

class MucManager {
  static const _mucNs = 'http://jabber.org/protocol/muc';
  static const _mucUserNs = 'http://jabber.org/protocol/muc#user';
  // XEP-0421: Anonymous unique occupant identifiers for MUCs.
  static const _occupantIdNs = 'urn:xmpp:occupant-id:0';

  static final Map<Connection, MucManager> _instances = {};

  static MucManager getInstance(Connection connection) {
    var instance = _instances[connection];
    if (instance == null) {
      instance = MucManager(connection);
      _instances[connection] = instance;
    }
    return instance;
  }

  final Connection _connection;

  final StreamController<MucMessage> _messageController =
      StreamController.broadcast();
  final StreamController<MucPresenceUpdate> _presenceController =
      StreamController.broadcast();
  final StreamController<MucSubjectUpdate> _subjectController =
      StreamController.broadcast();
  final StreamController<MucJoinError> _joinErrorController =
      StreamController.broadcast();
  final StreamController<MucArchiveCursor> _archiveCursorController =
      StreamController.broadcast();

  Stream<MucMessage> get roomMessageStream => _messageController.stream;
  Stream<MucPresenceUpdate> get roomPresenceStream =>
      _presenceController.stream;
  Stream<MucSubjectUpdate> get roomSubjectStream => _subjectController.stream;
  /// Emits for MAM-archived groupchat stanzas with no displayable content
  /// (e.g. marker-only entries) so callers can still advance backward-paging
  /// cursors past their archive id. See [MucArchiveCursor].
  Stream<MucArchiveCursor> get roomArchiveCursorStream =>
      _archiveCursorController.stream;

  /// Emits an event when the server rejects a room join with an error presence.
  Stream<MucJoinError> get roomJoinErrorStream => _joinErrorController.stream;

  MucManager(this._connection) {
    _connection.inStanzasStream.listen(_handleStanza);
  }

  void joinRoom(
    Jid roomJid,
    String nick, {
    String? password,
    bool suppressHistory = false,
  }) {
    final stanza = PresenceStanza();
    stanza.toJid = Jid.fromFullJid('${roomJid.userAtDomain}/$nick');
    final x = XmppElement()..name = 'x';
    x.addAttribute(XmppAttribute('xmlns', _mucNs));
    if (password != null && password.trim().isNotEmpty) {
      final pass = XmppElement()..name = 'password';
      pass.textValue = password;
      x.addChild(pass);
    }
    if (suppressHistory) {
      // Request no server-side history on join; we rely on MAM for catch-up.
      final history = XmppElement()..name = 'history';
      history.addAttribute(XmppAttribute('maxchars', '0'));
      x.addChild(history);
    }
    stanza.addChild(x);
    _connection.writeStanza(stanza);
  }

  void leaveRoom(Jid roomJid, String nick) {
    final stanza = PresenceStanza.withType(PresenceType.UNAVAILABLE);
    stanza.toJid = Jid.fromFullJid('${roomJid.userAtDomain}/$nick');
    _connection.writeStanza(stanza);
  }

  void sendGroupMessage(Jid roomJid, String body, {String? messageId}) {
    final stanza = MessageStanza(
      messageId ?? AbstractStanza.getRandomId(),
      MessageStanzaType.GROUPCHAT,
    );
    stanza.toJid = roomJid;
    stanza.body = body;
    _connection.writeStanza(stanza);
  }

  void _handleStanza(AbstractStanza? stanza) {
    if (stanza == null) {
      return;
    }
    if (stanza is MessageStanza) {
      final isGroupchat = stanza.type == MessageStanzaType.GROUPCHAT;
      final isMamGroupchat = _isMamGroupchatResult(stanza);
      if (isGroupchat || isMamGroupchat) {
        _handleGroupMessage(stanza);
      }
    } else if (stanza is PresenceStanza) {
      _handlePresence(stanza);
    }
  }

  void _handleGroupMessage(MessageStanza stanza) {
    final parsed = parseMucGroupMessage(stanza);
    if (parsed == null) {
      return;
    }
    if (parsed.subject != null) {
      _subjectController.add(parsed.subject!);
      return;
    }
    if (parsed.archiveCursor != null) {
      _archiveCursorController.add(parsed.archiveCursor!);
      return;
    }
    if (parsed.message != null) {
      _messageController.add(parsed.message!);
    }
  }

  void _handlePresence(PresenceStanza stanza) {
    final from = stanza.fromJid;
    if (from == null) {
      return;
    }
    // A join-rejected error presence has type="error" and the from JID has no
    // resource (just the room bare JID). Detect it early and emit on the error
    // stream so callers can disable autojoin and surface the error to the user.
    if (stanza.type == PresenceType.ERROR) {
      final roomJid = from.userAtDomain;
      if (roomJid.isNotEmpty) {
        final condition = _extractErrorCondition(stanza);
        _joinErrorController.add(
          MucJoinError(roomJid: roomJid, errorCondition: condition),
        );
      }
      return;
    }
    if (from.resource == null || from.resource!.isEmpty) {
      return;
    }
    final x = stanza.children.firstWhereOrNull(
      (child) =>
          child.name == 'x' && child.getAttribute('xmlns')?.value == _mucUserNs,
    );
    if (x == null) {
      return;
    }
    final item = x.getChild('item');
    final role = item?.getAttribute('role')?.value;
    final affiliation = item?.getAttribute('affiliation')?.value;
    final realJid = item?.getAttribute('jid')?.value;
    final statusCodes = x.children
        .where((child) => child.name == 'status')
        .map((child) => child.getAttribute('code')?.value ?? '')
        .where((code) => code.isNotEmpty)
        .toSet();
    final isSelf = statusCodes.contains('110');
    final isUnavailable = stanza.type == PresenceType.UNAVAILABLE;
    final occupantId = stanza.children
        .firstWhereOrNull(
          (child) =>
              child.name == 'occupant-id' &&
              child.getAttribute('xmlns')?.value == _occupantIdNs,
        )
        ?.getAttribute('id')
        ?.value;
    final presence = MucPresenceUpdate(
      roomJid: from.userAtDomain,
      nick: from.resource ?? '',
      role: role,
      affiliation: affiliation,
      realJid: realJid,
      isSelf: isSelf,
      unavailable: isUnavailable,
      statusCodes: statusCodes,
      occupantId: (occupantId == null || occupantId.isEmpty)
          ? null
          : occupantId,
      status: stanza.status,
      show: stanza.show,
    );
    _presenceController.add(presence);
  }

  /// Extracts the XMPP error condition element name from a presence error
  /// stanza (e.g. "registration-required", "forbidden", "not-allowed").
  String _extractErrorCondition(PresenceStanza stanza) {
    const xmppStanzasNs = 'urn:ietf:params:xml:ns:xmpp-stanzas';
    final error = stanza.getChild('error');
    if (error == null) {
      return '';
    }
    for (final child in error.children) {
      final xmlns = child.getAttribute('xmlns')?.value;
      if (xmlns == xmppStanzasNs && child.name != 'text') {
        return child.name ?? '';
      }
    }
    return '';
  }
}

const _replyNs = 'urn:xmpp:reply:0';
const _featureFallbackNs = 'urn:xmpp:feature-fallback:0';
const _legacyFallbackNs = 'urn:xmpp:fallback:0';

bool _isMamGroupchatResult(MessageStanza stanza) {
  final result =
      stanza.children.firstWhereOrNull((child) => child.name == 'result');
  final forwarded = result?.getChild('forwarded');
  final forwardedMessage = forwarded?.getChild('message');
  final type = forwardedMessage?.getAttribute('type')?.value;
  return type == 'groupchat';
}

String? _extractForwardedBody(XmppElement? message) {
  return message?.getChild('body')?.textValue;
}

String? _extractForwardedSubject(XmppElement? message) {
  return message?.getChild('subject')?.textValue;
}

String? _extractOobUrl(XmppElement? message) {
  if (message == null) {
    return null;
  }
  for (final child in message.children) {
    if (child.name != 'x' ||
        child.getAttribute('xmlns')?.value != 'jabber:x:oob') {
      continue;
    }
    final url = child.getChild('url')?.textValue?.trim();
    if (url != null && url.isNotEmpty) {
      return url;
    }
  }
  return null;
}

_ReactionInfo? _extractReactions(XmppElement? message) {
  if (message == null) {
    return null;
  }
  for (final child in message.children) {
    if (child.name != 'reactions' ||
        child.getAttribute('xmlns')?.value != 'urn:xmpp:reactions:0') {
      continue;
    }
    final targetId = child.getAttribute('id')?.value;
    if (targetId == null || targetId.isEmpty) {
      return null;
    }
    final reactions = child.children
        .where((reaction) => reaction.name == 'reaction')
        .map((reaction) => reaction.textValue?.trim() ?? '')
        .where((value) => value.isNotEmpty)
        .toList();
    return _ReactionInfo(targetId, reactions);
  }
  return null;
}

/// Extracts the XEP-0359 stanza-id applied by the MUC room with JID
/// [roomJid] from the given [message] element. Returns null if no
/// room-applied stanza-id element is present. Does NOT fall back to the
/// stanza's own id attribute — callers that need such a fallback must
/// handle it explicitly.
String? _extractStanzaId(XmppElement? message, String roomJid) {
  if (message == null) {
    return null;
  }
  final stanzaId = message.children
      .firstWhereOrNull(
        (child) =>
            child.name == 'stanza-id' &&
            child.getAttribute('xmlns')?.value == 'urn:xmpp:sid:0' &&
            child.getAttribute('by')?.value == roomJid,
      )
      ?.getAttribute('id')
      ?.value;
  if (stanzaId != null && stanzaId.isNotEmpty) {
    return stanzaId;
  }
  final byMatch = message.children
      .firstWhereOrNull(
        (child) =>
            child.name == 'stanza-id' &&
            child.getAttribute('by')?.value == roomJid,
      )
      ?.getAttribute('id')
      ?.value;
  if (byMatch != null && byMatch.isNotEmpty) {
    return byMatch;
  }
  return null;
}

String? _extractMessageIdAttr(
    XmppElement? forwardedMessage, MessageStanza stanza) {
  final forwardedId = forwardedMessage?.getAttribute('id')?.value;
  if (forwardedId != null && forwardedId.isNotEmpty) {
    return forwardedId;
  }
  final stanzaId = stanza.id;
  if (stanzaId != null && stanzaId.isNotEmpty) {
    return stanzaId;
  }
  return null;
}

String? _extractReplaceId(XmppElement? element) {
  final replace = element?.children.firstWhereOrNull(
    (child) =>
        child.name == 'replace' &&
        child.getAttribute('xmlns')?.value == 'urn:xmpp:message-correct:0',
  );
  final id = replace?.getAttribute('id')?.value;
  if (id == null || id.isEmpty) {
    return null;
  }
  return id;
}

// XEP-0424: extracts the `id` of a live `<retract/>` request's target
// message, when present.
String? _extractRetractId(XmppElement? element) {
  final retract = element?.children.firstWhereOrNull(
    (child) =>
        child.name == 'retract' &&
        child.getAttribute('xmlns')?.value == 'urn:xmpp:message-retract:1',
  );
  final id = retract?.getAttribute('id')?.value;
  if (id == null || id.isEmpty) {
    return null;
  }
  return id;
}

// XEP-0421: extracts the sender's anonymous unique occupant identifier
// from a message stanza's `<occupant-id/>` element, when present. Used to
// authorise XEP-0424 retraction requests against the occupant that sent
// the original message, independent of (and more robust than) nickname.
String? _extractOccupantId(XmppElement? element) {
  final occupantId = element?.children.firstWhereOrNull(
    (child) =>
        child.name == 'occupant-id' &&
        child.getAttribute('xmlns')?.value == MucManager._occupantIdNs,
  );
  final id = occupantId?.getAttribute('id')?.value;
  if (id == null || id.isEmpty) {
    return null;
  }
  return id;
}

// XEP-0425: extracts a room moderator's message moderation notice, when
// present. The MUC service rewrites a moderation action as a top-level
// `<apply-to id='<archive-stanza-id>' xmlns='urn:xmpp:fasten:0'>`
// (XEP-0422 message fastening) targeting the moderated message by its
// XEP-0359 archive stanza-id, wrapping a `<moderated by='...'
// xmlns='urn:xmpp:message-moderate:0'>` element that itself wraps a
// `<retract xmlns='urn:xmpp:message-retract:1'/>` marker and an optional
// `<reason/>` the moderator supplied. This notice is sent by the room
// itself (from its bare JID), not by the moderator, so no further sender
// authorisation is needed on our side - the room has already verified the
// moderator's authority.
_ModerationInfo? _extractModeration(XmppElement? element) {
  final applyTo = element?.children.firstWhereOrNull(
    (child) =>
        child.name == 'apply-to' &&
        child.getAttribute('xmlns')?.value == 'urn:xmpp:fasten:0',
  );
  final applyToId = applyTo?.getAttribute('id')?.value;
  if (applyToId == null || applyToId.isEmpty) {
    return null;
  }
  final moderated = applyTo?.children.firstWhereOrNull(
    (child) =>
        child.name == 'moderated' &&
        child.getAttribute('xmlns')?.value == 'urn:xmpp:message-moderate:0',
  );
  if (moderated == null) {
    return null;
  }
  final hasRetract = moderated.children.any(
    (child) =>
        child.name == 'retract' &&
        child.getAttribute('xmlns')?.value == 'urn:xmpp:message-retract:1',
  );
  if (!hasRetract) {
    return null;
  }
  final by = moderated.getAttribute('by')?.value;
  final reasonElement = moderated.children.firstWhereOrNull(
    (child) => child.name == 'reason',
  );
  final reason = reasonElement?.textValue?.trim();
  return _ModerationInfo(
    applyToId: applyToId,
    by: (by != null && by.isNotEmpty) ? by : null,
    reason: (reason != null && reason.isNotEmpty) ? reason : null,
  );
}

class _ModerationInfo {
  const _ModerationInfo({required this.applyToId, this.by, this.reason});

  final String applyToId;
  final String? by;
  final String? reason;
}

// XEP-0424/XEP-0425: extracts a MAM-replayed "tombstone" for a message
// whose own body has already been replaced by the archive - a top-level
// `<retracted stamp='.../>` (plain retraction) or a `<moderated
// by='...'><retracted stamp='.../>[<reason/>]</moderated>` (moderation) -
// since the original body is gone by the time we fetch history. This is
// distinct from [_extractRetractId]/[_extractModeration], which observe
// the live request/notice while the original message is still present.
_TombstoneInfo? _extractTombstone(XmppElement? element) {
  final moderated = element?.children.firstWhereOrNull(
    (child) =>
        child.name == 'moderated' &&
        child.getAttribute('xmlns')?.value == 'urn:xmpp:message-moderate:0',
  );
  if (moderated != null) {
    final retracted = moderated.children.firstWhereOrNull(
      (child) =>
          child.name == 'retracted' &&
          child.getAttribute('xmlns')?.value == 'urn:xmpp:message-retract:1',
    );
    if (retracted != null) {
      final by = moderated.getAttribute('by')?.value;
      final reason = moderated.getChild('reason')?.textValue?.trim();
      return _TombstoneInfo(
        stamp: _parseStamp(retracted.getAttribute('stamp')?.value),
        isModeration: true,
        by: (by != null && by.isNotEmpty) ? by : null,
        reason: (reason != null && reason.isNotEmpty) ? reason : null,
      );
    }
  }
  final retracted = element?.children.firstWhereOrNull(
    (child) =>
        child.name == 'retracted' &&
        child.getAttribute('xmlns')?.value == 'urn:xmpp:message-retract:1',
  );
  if (retracted != null) {
    return _TombstoneInfo(
      stamp: _parseStamp(retracted.getAttribute('stamp')?.value),
      isModeration: false,
    );
  }
  return null;
}

DateTime? _parseStamp(String? stamp) {
  if (stamp == null || stamp.isEmpty) {
    return null;
  }
  try {
    return DateTime.parse(stamp);
  } catch (_) {
    return null;
  }
}

class _TombstoneInfo {
  const _TombstoneInfo({
    this.stamp,
    required this.isModeration,
    this.by,
    this.reason,
  });

  final DateTime? stamp;
  final bool isModeration;
  final String? by;
  final String? reason;
}

Jid? _parseForwardedFrom(XmppElement? message) {
  final from = message?.getAttribute('from')?.value;
  if (from == null || from.isEmpty) {
    return null;
  }
  return Jid.fromFullJid(from);
}

DateTime? _extractDelayedTimestamp(XmppElement? element) {
  final delayed = element?.getChild('delay');
  final stamp = delayed?.getAttribute('stamp')?.value;
  if (stamp == null || stamp.isEmpty) {
    return null;
  }
  try {
    return DateTime.parse(stamp);
  } catch (_) {
    return null;
  }
}

MucParsedGroupMessage? parseMucGroupMessage(MessageStanza stanza) {
  final result =
      stanza.children.firstWhereOrNull((child) => child.name == 'result');
  final forwarded = result?.getChild('forwarded');
  final forwardedMessage = forwarded?.getChild('message');
  final forwardedFrom = _parseForwardedFrom(forwardedMessage);
  final from = forwardedFrom ?? stanza.fromJid;
  if (from == null) {
    return null;
  }
  // XEP-0313 security consideration: a MAM archive is only authoritative
  // for its own JID. When this is a MAM result, the forwarded message's
  // room (its bare `from`) must match the bare JID of the entity that
  // actually sent this MAM response (the room/archive we queried).
  // Otherwise a malicious/buggy/MITM'd archive could smuggle a message
  // for a different room into this room's history — reject it.
  if (result != null && forwardedFrom != null && stanza.fromJid != null) {
    if (forwardedFrom.userAtDomain != stanza.fromJid!.userAtDomain) {
      return null;
    }
  }
  final roomJid = from.userAtDomain;
  final nick = from.resource;
  final rawBody = _extractForwardedBody(forwardedMessage) ?? stanza.body ?? '';
  final replyInfo =
      _extractReplyInfo(forwardedMessage) ?? _extractReplyInfo(stanza);
  final fallbackRange = _extractReplyFallbackRange(forwardedMessage) ??
      _extractReplyFallbackRange(stanza);
  final fallbackBody = (replyInfo != null &&
          fallbackRange != null &&
          fallbackRange.end > fallbackRange.start)
      ? _substringByRunes(rawBody, fallbackRange.start, fallbackRange.end)
          ?.trimRight()
      : null;
  final body = (replyInfo != null &&
          fallbackRange != null &&
          fallbackRange.end > fallbackRange.start)
      ? _removeRuneRange(rawBody, fallbackRange.start, fallbackRange.end)
      : rawBody;
  final oobUrl = _extractOobUrl(forwardedMessage) ?? _extractOobUrl(stanza);
  final reactionsInfo =
      _extractReactions(forwardedMessage) ?? _extractReactions(stanza);
  final subject = _extractForwardedSubject(forwardedMessage) ?? stanza.subject;
  if (subject != null && subject.isNotEmpty && body.trim().isEmpty) {
    return MucParsedGroupMessage.subject(
      MucSubjectUpdate(roomJid: roomJid, subject: subject),
    );
  }
  final retractId =
      _extractRetractId(forwardedMessage) ?? _extractRetractId(stanza);
  final occupantId =
      _extractOccupantId(forwardedMessage) ?? _extractOccupantId(stanza);
  final moderation =
      _extractModeration(forwardedMessage) ?? _extractModeration(stanza);
  final tombstone =
      _extractTombstone(forwardedMessage) ?? _extractTombstone(stanza);
  final timestamp = _extractDelayedTimestamp(forwarded) ??
      _extractDelayedTimestamp(forwardedMessage) ??
      _extractDelayedTimestamp(stanza) ??
      DateTime.now();
  final mamResultId = result?.getAttribute('id')?.value;
  if (body.trim().isEmpty &&
      (oobUrl == null || oobUrl.isEmpty) &&
      reactionsInfo == null &&
      retractId == null &&
      moderation == null &&
      tombstone == null) {
    // A MAM-archived stanza with no displayable content (e.g. a
    // XEP-0333 `<displayed/>` marker only) still carries an archive id
    // that backward-paging history fetches need to advance past -
    // otherwise the same page gets re-requested forever. Live stanzas
    // with no archive id and no content carry no useful information, so
    // those are still dropped.
    if (mamResultId != null && mamResultId.isNotEmpty) {
      return MucParsedGroupMessage.archiveCursor(
        MucArchiveCursor(
          roomJid: roomJid,
          mamId: mamResultId,
          timestamp: timestamp,
        ),
      );
    }
    return null;
  }
  final forwardedStanzaId = _extractStanzaId(forwardedMessage, roomJid);
  final directStanzaId = _extractStanzaId(stanza, roomJid);
  final messageIdAttr = _extractMessageIdAttr(forwardedMessage, stanza);
  final replaceId =
      _extractReplaceId(forwardedMessage) ?? _extractReplaceId(stanza);
  return MucParsedGroupMessage.message(
    MucMessage(
      roomJid: roomJid,
      nick: nick ?? '',
      body: body,
      oobUrl: oobUrl,
      rawXml: (forwardedMessage ?? stanza).buildXmlString(),
      rawStanza: stanza,
      source: (mamResultId != null && mamResultId.isNotEmpty) ? 'mam' : 'live',
      replaceId: replaceId,
      retractId: retractId,
      occupantId: occupantId,
      moderateApplyToId: moderation?.applyToId,
      moderatedBy: moderation?.by,
      moderationReason: moderation?.reason,
      retractionTombstoneStamp: tombstone?.stamp,
      isModerationTombstone: tombstone?.isModeration ?? false,
      tombstoneModeratedBy: tombstone?.by,
      tombstoneReason: tombstone?.reason,
      reactionTargetId: reactionsInfo?.targetId,
      reactions: reactionsInfo?.reactions ?? const [],
      replyToId: replyInfo?.id,
      replyToJid: replyInfo?.toJid,
      replyFallback:
          (fallbackBody == null || fallbackBody.isEmpty) ? null : fallbackBody,
      mamResultId: mamResultId,
      messageId: messageIdAttr,
      stanzaId: forwardedStanzaId ?? directStanzaId,
      timestamp: timestamp,
    ),
  );
}

class _ReactionInfo {
  const _ReactionInfo(this.targetId, this.reactions);

  final String targetId;
  final List<String> reactions;
}

class _ReplyInfo {
  const _ReplyInfo({required this.id, this.toJid});

  final String id;
  final String? toJid;
}

class _FallbackRange {
  const _FallbackRange(this.start, this.end);

  final int start;
  final int end;
}

class MucParsedGroupMessage {
  const MucParsedGroupMessage.message(this.message)
      : subject = null,
        archiveCursor = null;
  const MucParsedGroupMessage.subject(this.subject)
      : message = null,
        archiveCursor = null;
  const MucParsedGroupMessage.archiveCursor(this.archiveCursor)
      : message = null,
        subject = null;

  final MucMessage? message;
  final MucSubjectUpdate? subject;
  final MucArchiveCursor? archiveCursor;
}

/// Emitted for a MAM-archived groupchat stanza that carries no displayable
/// content (e.g. a XEP-0333 `<displayed/>` marker-only archive entry).
/// [parseMucGroupMessage] would otherwise drop such a stanza entirely,
/// losing its archive id - which backward-paging history fetches rely on
/// to know where the next, older page should start. Without this, a page
/// consisting solely of marker-only entries would never advance the local
/// cursor and the same page would be re-requested forever.
class MucArchiveCursor {
  MucArchiveCursor({
    required this.roomJid,
    required this.mamId,
    required this.timestamp,
  });

  final String roomJid;
  final String mamId;
  final DateTime timestamp;
}

class MucMessage {
  MucMessage({
    required this.roomJid,
    required this.nick,
    required this.body,
    required this.timestamp,
    this.mamResultId,
    this.messageId,
    this.stanzaId,
    this.oobUrl,
    this.rawXml,
    this.rawStanza,
    this.replaceId,
    this.retractId,
    this.occupantId,
    this.moderateApplyToId,
    this.moderatedBy,
    this.moderationReason,
    this.retractionTombstoneStamp,
    this.isModerationTombstone = false,
    this.tombstoneModeratedBy,
    this.tombstoneReason,
    this.reactionTargetId,
    this.reactions = const [],
    this.replyToId,
    this.replyToJid,
    this.replyFallback,
    this.source = 'live',
  });

  final String roomJid;
  final String nick;
  final String body;
  final DateTime timestamp;
  final String? mamResultId;
  final String? messageId;
  final String? stanzaId;
  final String? oobUrl;
  final String? rawXml;
  // The original <message/> stanza this event was parsed from (the live
  // groupchat stanza, or the outer MAM-result-wrapping stanza when this
  // came from archive catch-up) - kept around so callers can inspect
  // extension elements (e.g. XEP-0258 <securitylabel/>) that aren't
  // otherwise surfaced as dedicated fields here.
  final XmppElement? rawStanza;
  final String? replaceId;
  // XEP-0424: the `id` of a live `<retract/>` request's target message,
  // when this message carried such a request.
  final String? retractId;
  // XEP-0421: the sender's anonymous unique occupant identifier for this
  // specific stanza (original message or retraction request), when the
  // room discloses one.
  final String? occupantId;
  // XEP-0425: the XEP-0359 archive stanza-id of the message a room
  // moderation notice applies to (from its `<apply-to id='.../>`), the
  // moderator's JID/occupant-id (`<moderated by='.../>`), and the
  // moderator-supplied reason, when this stanza carried such a notice.
  final String? moderateApplyToId;
  final String? moderatedBy;
  final String? moderationReason;
  // XEP-0424/XEP-0425: when this message IS a MAM-replayed tombstone (its
  // own body has already been replaced by the archive, unlike the live
  // request/notice above which still arrives alongside the original
  // message), the timestamp the retraction/moderation took effect at,
  // whether it was a moderation (vs. a plain self-retraction), and - for
  // a moderation tombstone - the moderator and reason, when disclosed.
  final DateTime? retractionTombstoneStamp;
  final bool isModerationTombstone;
  final String? tombstoneModeratedBy;
  final String? tombstoneReason;
  final String? reactionTargetId;
  final List<String> reactions;
  final String? replyToId;
  final String? replyToJid;
  final String? replyFallback;
  // Where this message came from: 'mam' when replayed from a XEP-0313
  // archive `<result/>` wrapper, 'live' when observed live on the room's
  // groupchat stream.
  final String source;
}

_ReplyInfo? _extractReplyInfo(XmppElement? message) {
  if (message == null) {
    return null;
  }
  final reply = message.children.firstWhereOrNull(
    (child) =>
        child.name == 'reply' && child.getAttribute('xmlns')?.value == _replyNs,
  );
  final id = reply?.getAttribute('id')?.value?.trim() ?? '';
  if (id.isEmpty) {
    return null;
  }
  final toJid = reply?.getAttribute('to')?.value?.trim();
  return _ReplyInfo(
      id: id, toJid: (toJid == null || toJid.isEmpty) ? null : toJid);
}

_FallbackRange? _extractReplyFallbackRange(XmppElement? message) {
  if (message == null) {
    return null;
  }
  for (final child in message.children) {
    if (child.name != 'fallback') {
      continue;
    }
    final xmlns = child.getAttribute('xmlns')?.value;
    if (xmlns != _featureFallbackNs && xmlns != _legacyFallbackNs) {
      continue;
    }
    final forNamespace = child.getAttribute('for')?.value?.trim();
    if (forNamespace != null &&
        forNamespace.isNotEmpty &&
        forNamespace != _replyNs) {
      continue;
    }
    final body = child.getChild('body');
    if (body == null) {
      continue;
    }
    final start = int.tryParse(body.getAttribute('start')?.value ?? '0') ?? 0;
    final end = int.tryParse(body.getAttribute('end')?.value ?? '') ?? start;
    if (start < 0 || end < start) {
      continue;
    }
    return _FallbackRange(start, end);
  }
  return null;
}

String? _substringByRunes(String input, int start, int end) {
  final runes = input.runes.toList();
  if (start < 0 || start > runes.length || end < start) {
    return null;
  }
  final safeEnd = end > runes.length ? runes.length : end;
  return String.fromCharCodes(runes.sublist(start, safeEnd));
}

String _removeRuneRange(String input, int start, int end) {
  final runes = input.runes.toList();
  if (start < 0 || start > runes.length || end < start) {
    return input;
  }
  final safeEnd = end > runes.length ? runes.length : end;
  if (safeEnd <= start) {
    return input;
  }
  final before = runes.sublist(0, start);
  final after = runes.sublist(safeEnd);
  return String.fromCharCodes(before.followedBy(after));
}

class MucPresenceUpdate {
  MucPresenceUpdate({
    required this.roomJid,
    required this.nick,
    this.role,
    this.affiliation,
    this.realJid,
    required this.isSelf,
    required this.unavailable,
    required this.statusCodes,
    this.occupantId,
    this.status,
    this.show,
  });

  final String roomJid;
  final String nick;
  final String? role;
  final String? affiliation;

  /// The occupant's real JID when the room discloses it.
  final String? realJid;
  final bool isSelf;
  final bool unavailable;
  final Set<String> statusCodes;

  /// XEP-0421: the occupant's anonymous unique identifier, stable for the
  /// lifetime of the occupant's participation in an occupant-id-capable
  /// room, when the server includes it.
  final String? occupantId;

  /// The occupant's free-text presence `<status/>` message (e.g. an away
  /// message), when present.
  final String? status;

  /// The occupant's presence `<show/>` element (e.g. "away", "dnd"), when
  /// present. `null` means the occupant is simply online/available with no
  /// particular mode advertised.
  final PresenceShowElement? show;
}

class MucSubjectUpdate {
  MucSubjectUpdate({required this.roomJid, required this.subject});

  final String roomJid;
  final String subject;
}

extension MucModuleGetter on Connection {
  MucManager getMucModule() {
    return MucManager.getInstance(this);
  }
}
