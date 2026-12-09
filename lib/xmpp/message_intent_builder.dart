import 'package:xmpp_stone/xmpp_stone.dart';

import '../location/geoloc.dart';
import '../models/chat_message.dart';
import 'jmi.dart';
import 'webxdc.dart';

class ReactionUpdate {
  ReactionUpdate(this.targetId, this.reactions);

  final String targetId;
  final List<String> reactions;
}

// Inbound out-of-band file/media reference, parsed with a three-way
// fallback priority (see MessageStanzaParser.extractOobInfo):
// XEP-0447 Stateless File Sharing (`urn:xmpp:sfs:0`) first, then XEP-0385
// Stateless Inline Media Sharing (`urn:xmpp:sims:1`), then legacy XEP-0066
// `jabber:x:oob` last. [disposition], [mimeType], [fileName], [fileSize],
// [width] and [height] are only populated when the richer SFS/SIMS
// metadata was present; plain `jabber:x:oob` only ever yields [url] and
// [description].
class OobInfo {
  const OobInfo({
    required this.url,
    this.description,
    this.disposition,
    this.mimeType,
    this.fileName,
    this.fileSize,
    this.width,
    this.height,
  });

  final String url;
  final String? description;
  final String? disposition;
  final String? mimeType;
  final String? fileName;
  final int? fileSize;
  final int? width;
  final int? height;
}

/// The human-readable marking of a XEP-0258 `<securitylabel/>` envelope.
///
/// [text]/[fgColor]/[bgColor] are either derived by actually parsing the
/// `<label/>` against a known security policy (SPIF) — the preferred,
/// policy-accurate path — or, when that isn't possible (no policy known,
/// unsupported/undecodable label format, ...), taken from the server's
/// pre-rendered `<displaymarking/>` as a fallback. [isFallback] tells the
/// UI which of the two happened, so it can warn the user that the shown
/// marking hasn't been policy-verified.
class SecurityLabelInfo {
  const SecurityLabelInfo({
    required this.text,
    this.fgColor,
    this.bgColor,
    this.isFallback = false,
  });

  final String text;
  final String? fgColor;
  final String? bgColor;
  final bool isFallback;
}

class ReplyPayload {
  const ReplyPayload({
    required this.replyToId,
    this.replyToJid,
    this.fallbackBody,
    this.cleanedBody,
  });

  final String replyToId;
  final String? replyToJid;
  final String? fallbackBody;
  final String? cleanedBody;
}

// XEP-0424/XEP-0425: describes a MAM-replayed "tombstone" message, where
// the archive has already replaced the original body with a
// `<retracted/>` (or `<moderated><retracted/></moderated>`) marker by the
// time we fetch history - as opposed to a "live retraction", where the
// original message (and body) is still present when we observe the
// `<retract/>` request.
class RetractionTombstone {
  const RetractionTombstone({
    this.stamp,
    required this.isModeration,
    this.moderatedBy,
    this.reason,
  });

  final DateTime? stamp;
  final bool isModeration;
  final String? moderatedBy;
  final String? reason;
}

class MessageScopedId {
  const MessageScopedId({required this.scopeJid, required this.id});

  final String scopeJid;
  final String id;
}

typedef ReplyPayloadExtractor =
    ReplyPayload? Function(XmppElement stanza, {String? body});

abstract class MessageIntent {
  const MessageIntent();
}

class HandleJmiIntent extends MessageIntent {
  const HandleJmiIntent({required this.action, required this.archived});

  final JmiAction action;
  final bool archived;
}

class ApplyReceiptIntent extends MessageIntent {
  const ApplyReceiptIntent({required this.scopedId});

  final MessageScopedId scopedId;
}

class ApplyDisplayedIntent extends MessageIntent {
  const ApplyDisplayedIntent({required this.scopedId});

  final MessageScopedId scopedId;
}

class ApplyReactionIntent extends MessageIntent {
  const ApplyReactionIntent({
    required this.targetBareJid,
    required this.senderBareJid,
    required this.update,
  });

  final String targetBareJid;
  final String senderBareJid;
  final ReactionUpdate update;
}

class SendReceiptIntent extends MessageIntent {
  const SendReceiptIntent({required this.toBareJid, required this.scopedId});

  final String toBareJid;
  final MessageScopedId scopedId;
}

class SendMarkerIntent extends MessageIntent {
  const SendMarkerIntent({
    required this.toBareJid,
    required this.scopedId,
    required this.name,
  });

  final String toBareJid;
  final MessageScopedId scopedId;
  final String name;
}

class AddMessageIntent extends MessageIntent {
  const AddMessageIntent({
    required this.bareJid,
    required this.from,
    required this.to,
    required this.body,
    required this.timestamp,
    required this.messageId,
    required this.rawXml,
    this.oobUrl,
    this.oobDescription,
    this.replyToId,
    this.replyToJid,
    this.replyFallback,
    this.securityLabelText,
    this.securityLabelFgColor,
    this.securityLabelBgColor,
    this.securityLabelIsFallback = false,
    this.source = MessageSource.live,
  });

  final String bareJid;
  final String from;
  final String to;
  final String body;
  final DateTime timestamp;
  final String messageId;
  final String rawXml;
  final String? oobUrl;
  final String? oobDescription;
  final String? replyToId;
  final String? replyToJid;
  final String? replyFallback;
  final String? securityLabelText;
  final String? securityLabelFgColor;
  final String? securityLabelBgColor;
  final bool securityLabelIsFallback;
  // Where this message came from: [MessageSource.carbon] when mirrored by
  // a live XEP-0280 Carbon, [MessageSource.live] otherwise. This builder
  // never produces [MessageSource.mam] (archived stanzas bail out above
  // with an `UnhandledMessageIntent(reason: 'archived')`).
  final String source;
}

class UnhandledMessageIntent extends MessageIntent {
  const UnhandledMessageIntent({required this.reason});

  final String reason;
}

// XEP-0491: applies a WebXDC widget update - either the initial
// widget-sharing offer (see [isOffer]) or a later state update reusing
// the same [threadId].
class ApplyWebxdcUpdateIntent extends MessageIntent {
  const ApplyWebxdcUpdateIntent({
    required this.targetBareJid,
    required this.threadId,
    required this.update,
    this.info,
    required this.isOffer,
    this.fileTransferOobUrl,
    this.fileName,
  });

  final String targetBareJid;
  final String threadId;
  final WebxdcUpdatePayload update;
  final String? info;
  final bool isOffer;
  final String? fileTransferOobUrl;
  final String? fileName;
}

class MessageIntentBuilder {
  MessageIntentBuilder({
    required this.currentUserBareJid,
    required this.activeChatBareJid,
    required this.parseJmiAction,
    required this.extractReceiptsId,
    required this.extractMarkerId,
    required this.extractReactionUpdate,
    required this.reactionChatTarget,
    required this.extractOobInfoFromStanza,
    this.extractLocation,
    this.extractReplyPayload,
    this.extractSecurityLabel,
    required this.isArchivedStanza,
    required this.bareJid,
    required this.hasReceiptRequest,
    required this.hasMarkable,
    required this.serializeStanza,
    required this.now,
    required this.extractThread,
    required this.extractWebxdcUpdate,
    required this.isWebxdcWidgetOffer,
  });

  final String? Function() currentUserBareJid;
  final String? Function() activeChatBareJid;
  final JmiAction? Function(MessageStanza stanza) parseJmiAction;
  final String? Function(MessageStanza stanza) extractReceiptsId;
  final String? Function(MessageStanza stanza, String name) extractMarkerId;
  final ReactionUpdate? Function(MessageStanza stanza) extractReactionUpdate;
  final String Function(String fromBare, String toBare) reactionChatTarget;
  final OobInfo? Function(XmppElement stanza) extractOobInfoFromStanza;
  final GeoLocation? Function(XmppElement stanza)? extractLocation;
  final ReplyPayloadExtractor? extractReplyPayload;
  // XEP-0258: extracts the `<displaymarking/>` of a `<securitylabel/>`
  // envelope, when present.
  final SecurityLabelInfo? Function(XmppElement stanza)? extractSecurityLabel;
  final bool Function(MessageStanza stanza) isArchivedStanza;
  final String Function(String jid) bareJid;
  final bool Function(MessageStanza stanza) hasReceiptRequest;
  final bool Function(MessageStanza stanza) hasMarkable;
  final String Function(XmppElement stanza) serializeStanza;
  final DateTime Function() now;
  // XEP-0491: extracts the `<thread/>` id linking a widget offer message
  // and its subsequent updates.
  final String? Function(MessageStanza stanza) extractThread;
  // XEP-0491: extracts the `<x xmlns='urn:xmpp:webxdc:0'>` payload of a
  // widget update message, when present.
  final WebxdcUpdatePayload? Function(MessageStanza stanza)
  extractWebxdcUpdate;
  // XEP-0491: whether this stanza is the initial widget-sharing offer.
  final bool Function(MessageStanza stanza, String? oobUrl)
  isWebxdcWidgetOffer;

  List<MessageIntent> build(MessageStanza stanza) {
    // XEP-0280: a live carbon-copied message arrives wrapped in an outer
    // <message><sent|received><forwarded><message/></forwarded></sent|received></message>
    // envelope whose own from/to/id/body describe the envelope itself -
    // typically the current user's own bare/full JID on one or both sides -
    // not the actual conversation. Using those envelope attributes here
    // misidentifies every live carbon as a message from ourselves (dropped
    // below as a self-message) and loses the real body/id, orphaning reply
    // references. Resolve the effective from/to/body/id from the inner
    // forwarded `<message/>` instead, when present. (A XEP-0313 MAM
    // `<result/>` wrapper is unaffected, since that bails out via
    // [isArchivedStanza] further down.)
    final carbonMessage = _liveCarbonForwardedMessage(stanza);
    final fromJid = carbonMessage != null
        ? Jid.fromFullJid(carbonMessage.getAttribute('from')?.value ?? '')
        : stanza.fromJid;
    final toJid = carbonMessage != null
        ? Jid.fromFullJid(carbonMessage.getAttribute('to')?.value ?? '')
        : stanza.toJid;
    final fromBare = fromJid?.userAtDomain ?? '';
    final toBare = toJid?.userAtDomain ?? '';
    if (fromBare.isEmpty) {
      return const [UnhandledMessageIntent(reason: 'missing-from')];
    }
    final jmiAction = parseJmiAction(stanza);
    if (jmiAction != null) {
      return [
        HandleJmiIntent(action: jmiAction, archived: isArchivedStanza(stanza)),
      ];
    }
    final receiptId = extractReceiptsId(stanza);
    if (receiptId != null) {
      return [
        ApplyReceiptIntent(
          scopedId: MessageScopedId(scopeJid: fromBare, id: receiptId),
        ),
      ];
    }
    final displayedId = extractMarkerId(stanza, 'displayed');
    if (displayedId != null) {
      return [
        ApplyDisplayedIntent(
          scopedId: MessageScopedId(scopeJid: fromBare, id: displayedId),
        ),
      ];
    }
    final reaction = extractReactionUpdate(stanza);
    if (reaction != null) {
      final targetBare = reactionChatTarget(fromBare, toBare);
      if (targetBare.isEmpty) {
        return const [UnhandledMessageIntent(reason: 'reaction-target-empty')];
      }
      return [
        ApplyReactionIntent(
          targetBareJid: targetBare,
          senderBareJid: fromBare,
          update: reaction,
        ),
      ];
    }
    final effectiveBody = carbonMessage != null
        ? carbonMessage.getChild('body')?.textValue
        : stanza.body;
    ReplyPayload? reply;
    final replyExtractor = extractReplyPayload;
    if (replyExtractor != null) {
      reply = replyExtractor(stanza, body: effectiveBody);
    }
    final body = reply?.cleanedBody ?? effectiveBody ?? '';
    final oobInfo = extractOobInfoFromStanza(stanza);
    final oobUrl = oobInfo?.url;
    final securityLabel = extractSecurityLabel?.call(stanza);
    if (isArchivedStanza(stanza)) {
      return const [UnhandledMessageIntent(reason: 'archived')];
    }
    final selfBare = currentUserBareJid();
    if (selfBare != null && bareJid(fromBare) == selfBare) {
      return const [UnhandledMessageIntent(reason: 'self-message')];
    }
    // XEP-0491: widget offers/updates can carry an empty body and/or no
    // oob attachment, so they must be recognised before the generic
    // empty-body bail-out below.
    final threadId = extractThread(stanza);
    final webxdcUpdate = extractWebxdcUpdate(stanza);
    final isOffer = isWebxdcWidgetOffer(stanza, oobUrl);
    final isWebxdcMessage =
        webxdcUpdate != null || (threadId != null && isOffer);
    if (!isWebxdcMessage &&
        body.trim().isEmpty &&
        extractLocation?.call(stanza) == null &&
        (oobUrl == null || oobUrl.isEmpty)) {
      return const [UnhandledMessageIntent(reason: 'empty-body')];
    }
    final messageId = carbonMessage != null
        ? carbonMessage.getAttribute('id')?.value
        : stanza.id;
    if (messageId == null || messageId.isEmpty) {
      return const [UnhandledMessageIntent(reason: 'missing-message-id')];
    }
    final intents = <MessageIntent>[];
    if (hasReceiptRequest(stanza)) {
      intents.add(
        SendReceiptIntent(
          toBareJid: fromBare,
          scopedId: MessageScopedId(scopeJid: fromBare, id: messageId),
        ),
      );
    }
    if (hasMarkable(stanza)) {
      intents.add(
        SendMarkerIntent(
          toBareJid: fromBare,
          scopedId: MessageScopedId(scopeJid: fromBare, id: messageId),
          name: 'received',
        ),
      );
      final activeBare = activeChatBareJid();
      if (activeBare != null && bareJid(activeBare) == bareJid(fromBare)) {
        intents.add(
          SendMarkerIntent(
            toBareJid: fromBare,
            scopedId: MessageScopedId(scopeJid: fromBare, id: messageId),
            name: 'displayed',
          ),
        );
      }
    }
    if (isWebxdcMessage) {
      intents.add(
        ApplyWebxdcUpdateIntent(
          targetBareJid: fromBare,
          threadId: threadId ?? '',
          update: webxdcUpdate ?? const WebxdcUpdatePayload(),
          info: body.trim().isEmpty ? null : body,
          isOffer: isOffer,
          fileTransferOobUrl: isOffer ? oobUrl : null,
          fileName: isOffer ? _deriveWebxdcFileName(oobInfo) : null,
        ),
      );
    } else {
      intents.add(
        AddMessageIntent(
          bareJid: fromBare,
          from: fromBare,
          to: toBare,
          body: body,
          timestamp: now(),
          messageId: messageId,
          rawXml: serializeStanza(carbonMessage ?? stanza),
          oobUrl: oobUrl,
          oobDescription: oobInfo?.description,
          replyToId: reply?.replyToId,
          replyToJid: reply?.replyToJid,
          replyFallback: reply?.fallbackBody,
          source: carbonMessage != null
              ? MessageSource.carbon
              : MessageSource.live,
          securityLabelText: securityLabel?.text,
          securityLabelFgColor: securityLabel?.fgColor,
          securityLabelBgColor: securityLabel?.bgColor,
          securityLabelIsFallback: securityLabel?.isFallback ?? false,
        ),
      );
    }
    if (intents.isEmpty) {
      return const [UnhandledMessageIntent(reason: 'no-action')];
    }
    return intents;
  }
}

// XEP-0280: finds the inner forwarded `<message/>` of a live Carbon
// envelope (`<sent/>`/`<received/>`), if [stanza] is one. Returns null for
// a plain live stanza or a XEP-0313 MAM `<result/>` wrapper - the latter
// never reaches here, since [MessageIntentBuilder.build] bails out on
// [MessageIntentBuilder.isArchivedStanza] first.
XmppElement? _liveCarbonForwardedMessage(MessageStanza stanza) {
  for (final child in stanza.children) {
    if (child.name != 'sent' && child.name != 'received') {
      continue;
    }
    final forwarded = child.getChild('forwarded');
    final message = forwarded?.getChild('message');
    if (message != null) {
      return message;
    }
  }
  return null;
}

// XEP-0491: derives a simple display filename for a widget offer's `.xdc`
// attachment - the oob `<desc/>` if present, otherwise the last path
// segment of the oob URL.
String? _deriveWebxdcFileName(OobInfo? oobInfo) {
  final description = oobInfo?.description;
  if (description != null && description.isNotEmpty) {
    return description;
  }
  final url = oobInfo?.url;
  if (url == null || url.isEmpty) {
    return null;
  }
  final uri = Uri.tryParse(url);
  final segments = uri?.pathSegments ?? const <String>[];
  for (final segment in segments.reversed) {
    if (segment.isNotEmpty) {
      return segment;
    }
  }
  return null;
}
