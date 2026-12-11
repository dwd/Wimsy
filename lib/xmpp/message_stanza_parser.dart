import 'dart:convert';

import 'package:spiffing/spiffing.dart' as spiffing;
import 'package:xmpp_stone/xmpp_stone.dart';

import '../location/geoloc.dart';
import 'message_intent_builder.dart';
import 'message_location.dart';
import 'webxdc.dart';

class MessageStanzaParser {
  const MessageStanzaParser();

  /// Extracts an inline location, including from forwarded message wrappers.
  GeoLocation? extractLocation(XmppElement stanza) =>
      locationFromMessageXml(stanza.buildXmlString());

  static const _replyNs = 'urn:xmpp:reply:0';
  // XEP-0428 renamed its namespace from `urn:xmpp:feature-fallback:0` to
  // `urn:xmpp:fallback:0`. We send the current one but must keep accepting
  // the legacy one, which is still emitted by deployed clients and servers
  // (and by our own MUC handling) — otherwise the quoted fallback text is
  // not stripped and the quote is shown twice.
  static const _fallbackNamespaces = <String>{
    'urn:xmpp:fallback:0',
    'urn:xmpp:feature-fallback:0',
  };

  bool hasReceiptRequest(MessageStanza stanza) {
    return _hasChildWithXmlns(stanza, 'request', 'urn:xmpp:receipts');
  }

  bool hasMarkable(MessageStanza stanza) {
    return _hasChildWithXmlns(stanza, 'markable', 'urn:xmpp:chat-markers:0');
  }

  String? extractReceiptsId(MessageStanza stanza) {
    final element = _findChildWithXmlns(
      stanza,
      'received',
      'urn:xmpp:receipts',
    );
    return element?.getAttribute('id')?.value;
  }

  String? extractMarkerId(MessageStanza stanza, String name) {
    final element = _findChildWithXmlns(
      stanza,
      name,
      'urn:xmpp:chat-markers:0',
    );
    return element?.getAttribute('id')?.value;
  }

  // Inbound file/media reference, resolved with a three-way fallback
  // priority: XEP-0447 Stateless File Sharing (`urn:xmpp:sfs:0`) first, as
  // it's the richest source we now send ourselves; then XEP-0385 Stateless
  // Inline Media Sharing (`urn:xmpp:sims:1`), sent by some clients as a
  // compatibility reference alongside (or instead of) SFS; then legacy
  // XEP-0066 `jabber:x:oob` last, for backward-compat with older/other
  // clients and MAM-archived old messages.
  OobInfo? extractOobInfo(XmppElement stanza) {
    for (final candidate in _candidateMessages(stanza)) {
      for (final child in candidate.children) {
        if (child.name == 'file-sharing' &&
            child.getAttribute('xmlns')?.value == 'urn:xmpp:sfs:0') {
          final info = _parseFileSharing(child);
          if (info != null) {
            return info;
          }
        }
      }
      for (final child in candidate.children) {
        if (child.name != 'reference' ||
            child.getAttribute('xmlns')?.value != 'urn:xmpp:reference:0') {
          continue;
        }
        final mediaSharing = child.getChild('media-sharing');
        if (mediaSharing == null ||
            mediaSharing.getAttribute('xmlns')?.value != 'urn:xmpp:sims:1') {
          continue;
        }
        final info = _parseSimsMediaSharing(mediaSharing);
        if (info != null) {
          return info;
        }
      }
      for (final child in candidate.children) {
        if (child.name != 'x') {
          continue;
        }
        if (child.getAttribute('xmlns')?.value != 'jabber:x:oob') {
          continue;
        }
        final url = child.getChild('url')?.textValue?.trim();
        if (url == null || url.isEmpty) {
          continue;
        }
        final description = child.getChild('desc')?.textValue?.trim();
        return OobInfo(url: url, description: description);
      }
    }
    return null;
  }

  // XEP-0447 §4: `<file-sharing/>` wraps a XEP-0446 `<file/>` metadata
  // element and a `<sources/>` list; we only understand `<url-data/>`
  // sources (XEP-0447 §3.2), which is all we ever send ourselves.
  OobInfo? _parseFileSharing(XmppElement fileSharing) {
    final sources = fileSharing.getChild('sources');
    String? url;
    if (sources != null) {
      for (final source in sources.children) {
        if (source.name != 'url-data') {
          continue;
        }
        final target = source.getAttribute('target')?.value?.trim();
        if (target != null && target.isNotEmpty) {
          url = target;
          break;
        }
      }
    }
    if (url == null || url.isEmpty) {
      return null;
    }
    final disposition = fileSharing.getAttribute('disposition')?.value;
    final file = fileSharing.getChild('file');
    final mimeType = file?.getChild('media-type')?.textValue?.trim();
    final fileName = file?.getChild('name')?.textValue?.trim();
    final sizeText = file?.getChild('size')?.textValue?.trim();
    final fileSize = (sizeText != null) ? int.tryParse(sizeText) : null;
    final description = file?.getChild('desc')?.textValue?.trim();
    int? width;
    int? height;
    final dimensions = file?.getChild('dimensions')?.textValue?.trim();
    if (dimensions != null && dimensions.contains('x')) {
      final parts = dimensions.split('x');
      if (parts.length == 2) {
        width = int.tryParse(parts[0]);
        height = int.tryParse(parts[1]);
      }
    }
    return OobInfo(
      url: url,
      description: (description != null && description.isNotEmpty)
          ? description
          : null,
      disposition: (disposition != null && disposition.isNotEmpty)
          ? disposition
          : null,
      mimeType: (mimeType != null && mimeType.isNotEmpty) ? mimeType : null,
      fileName: (fileName != null && fileName.isNotEmpty) ? fileName : null,
      fileSize: fileSize,
      width: width,
      height: height,
    );
  }

  // XEP-0385 §4: `<media-sharing/>` wraps a XEP-0234 Jingle
  // `<file/>` metadata element and a `<sources/>` list of `<reference/>`
  // (or, per some implementations, `<url-data/>`) elements.
  OobInfo? _parseSimsMediaSharing(XmppElement mediaSharing) {
    final sources = mediaSharing.getChild('sources');
    String? url;
    if (sources != null) {
      for (final source in sources.children) {
        if (source.name == 'reference') {
          final uri = source.getAttribute('uri')?.value?.trim();
          if (uri != null && uri.isNotEmpty) {
            url = uri;
            break;
          }
        } else if (source.name == 'url-data') {
          final target = source.getAttribute('target')?.value?.trim();
          if (target != null && target.isNotEmpty) {
            url = target;
            break;
          }
        }
      }
    }
    if (url == null || url.isEmpty) {
      return null;
    }
    final file = mediaSharing.getChild('file');
    final mimeType = file?.getChild('media-type')?.textValue?.trim();
    final fileName = file?.getChild('name')?.textValue?.trim();
    final sizeText = file?.getChild('size')?.textValue?.trim();
    final fileSize = (sizeText != null) ? int.tryParse(sizeText) : null;
    final description = file?.getChild('desc')?.textValue?.trim();
    return OobInfo(
      url: url,
      description: (description != null && description.isNotEmpty)
          ? description
          : null,
      mimeType: (mimeType != null && mimeType.isNotEmpty) ? mimeType : null,
      fileName: (fileName != null && fileName.isNotEmpty) ? fileName : null,
      fileSize: fileSize,
    );
  }

  // XEP-0258: extracts the human-readable marking of a `<securitylabel/>`
  // envelope. We first try to actually parse the primary `<label/>`
  // against a security policy (SPIF) we know about, which is the only way
  // to get a marking that's guaranteed to match the label's real meaning.
  // When that isn't possible (no policy known, unsupported/undecodable
  // label format, empty `<label/>`, ...) we fall back to the server's
  // pre-rendered `<displaymarking/>`, flagging the result as a fallback so
  // the UI can warn that it hasn't been policy-verified.
  SecurityLabelInfo? extractSecurityLabel(XmppElement stanza) {
    for (final candidate in _candidateMessages(stanza)) {
      for (final child in candidate.children) {
        if (child.name != 'securitylabel' ||
            child.getAttribute('xmlns')?.value != 'urn:xmpp:sec-label:0') {
          continue;
        }
        return parseSecurityLabelElement(child);
      }
    }
    return null;
  }

  ReactionUpdate? extractReactionUpdate(XmppElement stanza) {
    for (final candidate in _candidateMessages(stanza)) {
      for (final child in candidate.children) {
        if (child.name != 'reactions' ||
            child.getAttribute('xmlns')?.value != 'urn:xmpp:reactions:0') {
          continue;
        }
        final targetId = child.getAttribute('id')?.value ?? '';
        if (targetId.isEmpty) {
          return null;
        }
        final reactions = child.children
            .where((reaction) => reaction.name == 'reaction')
            .map((reaction) => reaction.textValue?.trim() ?? '')
            .where((value) => value.isNotEmpty)
            .toList();
        return ReactionUpdate(targetId, reactions);
      }
    }
    return null;
  }

  String? extractReplaceId(XmppElement stanza) {
    for (final candidate in _candidateMessages(stanza)) {
      for (final child in candidate.children) {
        if (child.name != 'replace' ||
            child.getAttribute('xmlns')?.value !=
                'urn:xmpp:message-correct:0') {
          continue;
        }
        final id = child.getAttribute('id')?.value;
        if (id != null && id.isNotEmpty) {
          return id;
        }
      }
    }
    return null;
  }

  // XEP-0424: extracts the `id` of the `<retract/>` request's target
  // message - the "live retraction" case, where we observe the retraction
  // request itself (as opposed to replaying an already-tombstoned message
  // from MAM). Returns null if the stanza carries no such request.
  String? extractRetractId(XmppElement stanza) {
    for (final candidate in _candidateMessages(stanza)) {
      for (final child in candidate.children) {
        if (child.name != 'retract' ||
            child.getAttribute('xmlns')?.value !=
                'urn:xmpp:message-retract:1') {
          continue;
        }
        final id = child.getAttribute('id')?.value;
        if (id != null && id.isNotEmpty) {
          return id;
        }
      }
    }
    return null;
  }

  // XEP-0424/XEP-0425: extracts a MAM-replayed "tombstone" - a message
  // whose own body has already been replaced by the archive with a
  // top-level `<retracted stamp='.../>` (plain XEP-0424 retraction) or a
  // `<moderated by='...'><retracted stamp='.../>[<reason/>]</moderated>`
  // (XEP-0425 moderation), since the original body is gone by the time we
  // fetch history - as opposed to a "live retraction", where we observe
  // the `<retract/>` request itself while the original message (and its
  // body) is still present. Returns null when the stanza carries neither
  // form.
  RetractionTombstone? extractRetractionTombstone(XmppElement stanza) {
    for (final candidate in _candidateMessages(stanza)) {
      for (final child in candidate.children) {
        if (child.name == 'moderated' &&
            child.getAttribute('xmlns')?.value ==
                'urn:xmpp:message-moderate:0') {
          final retracted = child.children.firstWhere(
            (c) =>
                c.name == 'retracted' &&
                c.getAttribute('xmlns')?.value ==
                    'urn:xmpp:message-retract:1',
            orElse: () => XmppElement(),
          );
          if (retracted.name != 'retracted') {
            continue;
          }
          final by = child.getAttribute('by')?.value?.trim();
          final reason = child.getChild('reason')?.textValue?.trim();
          return RetractionTombstone(
            stamp: _parseStamp(retracted.getAttribute('stamp')?.value),
            isModeration: true,
            moderatedBy: (by == null || by.isEmpty) ? null : by,
            reason: (reason == null || reason.isEmpty) ? null : reason,
          );
        }
        if (child.name == 'retracted' &&
            child.getAttribute('xmlns')?.value ==
                'urn:xmpp:message-retract:1') {
          return RetractionTombstone(
            stamp: _parseStamp(child.getAttribute('stamp')?.value),
            isModeration: false,
          );
        }
      }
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

  ReplyPayload? extractReplyPayload(XmppElement stanza, {String? body}) {
    for (final candidate in _candidateMessages(stanza)) {
      for (final child in candidate.children) {
        if (child.name != 'reply' ||
            child.getAttribute('xmlns')?.value != _replyNs) {
          continue;
        }
        final id = child.getAttribute('id')?.value?.trim() ?? '';
        if (id.isEmpty) {
          return null;
        }
        final to = child.getAttribute('to')?.value?.trim();
        final fallbackRange = _extractReplyFallbackRange(candidate);
        String? fallbackBody;
        String? cleanedBody = body;
        if (body != null &&
            fallbackRange != null &&
            fallbackRange.end > fallbackRange.start) {
          fallbackBody = _substringByRunes(
            body,
            fallbackRange.start,
            fallbackRange.end,
          )?.trimRight();
          cleanedBody = _removeRuneRange(
            body,
            fallbackRange.start,
            fallbackRange.end,
          );
        }
        return ReplyPayload(
          replyToId: id,
          replyToJid: (to == null || to.isEmpty) ? null : to,
          fallbackBody: (fallbackBody == null || fallbackBody.isEmpty)
              ? null
              : fallbackBody,
          cleanedBody: cleanedBody,
        );
      }
    }
    return null;
  }

  // XEP-0491: extracts the top-level `<thread/>` id linking a widget
  // offer message and its subsequent updates. Only looked up on the
  // stanza (or its forwarded candidates) directly, matching how
  // `<thread/>` is a top-level message child.
  String? extractThread(XmppElement stanza) {
    for (final candidate in _candidateMessages(stanza)) {
      for (final child in candidate.children) {
        if (child.name != 'thread') {
          continue;
        }
        final id = child.textValue?.trim();
        if (id != null && id.isNotEmpty) {
          return id;
        }
      }
    }
    return null;
  }

  // XEP-0491: extracts the `<x xmlns='urn:xmpp:webxdc:0'>` payload of a
  // widget update message, if present. An empty `<x/>` (no children)
  // still yields a non-null [WebxdcUpdatePayload] with all fields null,
  // since its mere presence signals "this is a widget update".
  WebxdcUpdatePayload? extractWebxdcUpdate(XmppElement stanza) {
    for (final candidate in _candidateMessages(stanza)) {
      for (final child in candidate.children) {
        if (child.name != 'x' ||
            child.getAttribute('xmlns')?.value != webxdcNamespace) {
          continue;
        }
        final document = child.getChild('document')?.textValue?.trim();
        final summary = child.getChild('summary')?.textValue?.trim();
        final json = child.getChild('json')?.textValue?.trim();
        return WebxdcUpdatePayload(
          document: (document == null || document.isEmpty)
              ? null
              : document,
          summary: (summary == null || summary.isEmpty) ? null : summary,
          json: (json == null || json.isEmpty) ? null : json,
        );
      }
    }
    return null;
  }

  // XEP-0491: whether this stanza is the initial widget-sharing offer
  // (as opposed to a plain file/oob attachment, or a later widget
  // update). This requires a `<thread/>` id together with either an oob
  // URL ending in `.xdc`, a XEP-0447 `<file-sharing/>` (SFS) element whose
  // nested `<file/>` descriptor declares [webxdcMediaType], or a XEP-0385
  // `<sims/>` (media-sharing) child with the same `<file/>` descriptor.
  bool isWebxdcWidgetOffer(XmppElement stanza, {String? oobUrl}) {
    if (extractThread(stanza) == null) {
      return false;
    }
    if (oobUrl != null && oobUrl.toLowerCase().endsWith('.xdc')) {
      return true;
    }
    for (final candidate in _candidateMessages(stanza)) {
      for (final child in candidate.children) {
        if (child.name == 'file-sharing' &&
            child.getAttribute('xmlns')?.value == 'urn:xmpp:sfs:0') {
          final mediaType = child
              .getChild('file')
              ?.getChild('media-type')
              ?.textValue
              ?.trim();
          if (mediaType == webxdcMediaType) {
            return true;
          }
        }
        if (child.name != 'sims' &&
            child.name != 'media-sharing') {
          continue;
        }
        if (child.getAttribute('xmlns')?.value != 'urn:xmpp:sims:1') {
          continue;
        }
        final file = child.getChild('file');
        final mediaType = file
            ?.getChild('media-type')
            ?.textValue
            ?.trim();
        if (mediaType == webxdcMediaType) {
          return true;
        }
      }
    }
    return false;
  }

  bool _hasChildWithXmlns(XmppElement stanza, String name, String xmlns) {
    return _findChildWithXmlns(stanza, name, xmlns) != null;
  }

  XmppElement? _findChildWithXmlns(
    XmppElement stanza,
    String name,
    String xmlns,
  ) {
    for (final child in stanza.children) {
      if (child.name == name && child.getAttribute('xmlns')?.value == xmlns) {
        return child;
      }
    }
    return null;
  }

  List<XmppElement> _candidateMessages(XmppElement stanza) {
    final candidates = <XmppElement>[stanza];
    for (final child in stanza.children) {
      if (child.name != 'result' &&
          child.name != 'sent' &&
          child.name != 'received') {
        continue;
      }
      final forwarded = child.getChild('forwarded');
      final message = forwarded?.getChild('message');
      if (message != null) {
        candidates.add(message);
      }
    }
    final directForwarded = stanza.getChild('forwarded');
    final forwardedMessage = directForwarded?.getChild('message');
    if (forwardedMessage != null) {
      candidates.add(forwardedMessage);
    }
    return candidates;
  }

  _FallbackRange? _extractReplyFallbackRange(XmppElement stanza) {
    for (final child in stanza.children) {
      if (child.name != 'fallback') {
        continue;
      }
      final xmlns = child.getAttribute('xmlns')?.value;
      if (!_fallbackNamespaces.contains(xmlns)) {
        continue;
      }
      final forNamespace = child.getAttribute('for')?.value?.trim();
      if (forNamespace != null &&
          forNamespace.isNotEmpty &&
          forNamespace != _replyNs) {
        continue;
      }
      final body = child.children.firstWhere(
        (element) => element.name == 'body',
        orElse: () => XmppElement(),
      );
      if (body.name != 'body') {
        continue;
      }
      final start = int.tryParse(body.getAttribute('start')?.value ?? '0') ?? 0;
      final endRaw = body.getAttribute('end')?.value;
      final end = int.tryParse(endRaw ?? '') ?? start;
      if (start < 0 || end < start) {
        continue;
      }
      return _FallbackRange(start, end);
    }
    return null;
  }

  String? _substringByRunes(String input, int start, int end) {
    final runes = input.runes.toList();
    if (start < 0 || end < start || start > runes.length) {
      return null;
    }
    final safeEnd = end > runes.length ? runes.length : end;
    return String.fromCharCodes(runes.sublist(start, safeEnd));
  }

  String _removeRuneRange(String input, int start, int end) {
    final runes = input.runes.toList();
    if (start < 0 || end < start || start > runes.length) {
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
}

class _FallbackRange {
  const _FallbackRange(this.start, this.end);

  final int start;
  final int end;
}

// XEP-0258: parses a `<securitylabel xmlns="urn:xmpp:sec-label:0"/>`
// element into its human-readable marking. Shared by
// [MessageStanzaParser.extractSecurityLabel] (inline labels on a message)
// and `parseSecurityLabelCatalog` (the `<item/>` entries of a catalogue
// response) since both carry an identically-shaped `<securitylabel/>`.
//
// We first try to actually parse the primary `<label/>` against a security
// policy (SPIF) we know about, which is the only way to get a marking
// that's guaranteed to match the label's real meaning. When that isn't
// possible (no policy known, unsupported/undecodable label format, empty
// `<label/>`, ...) we fall back to the server's pre-rendered
// `<displaymarking/>`, flagging the result as a fallback so the UI can
// warn that it hasn't been policy-verified.
SecurityLabelInfo? parseSecurityLabelElement(XmppElement securityLabel) {
  final parsed = _tryParseLabelMarking(securityLabel);
  if (parsed != null) {
    Log.d(
      'SecurityLabel',
      'Parsed security label from policy: "${parsed.text}" (fgColor: ${parsed.fgColor})',
    );
    return parsed;
  }
  final marking = securityLabel.getChild('displaymarking');
  final text = marking?.textValue?.trim();
  if (text == null || text.isEmpty) {
    return null;
  }
  final fgColor = marking?.getAttribute('fgcolor')?.value?.trim();
  final bgColor = marking?.getAttribute('bgcolor')?.value?.trim();
  Log.d(
    'SecurityLabel',
    'Parsed security label from fallback displaymarking: "$text" (fgColor: $fgColor, bgColor: $bgColor)',
  );
  return SecurityLabelInfo(
    text: text,
    fgColor: (fgColor == null || fgColor.isEmpty) ? null : fgColor,
    bgColor: (bgColor == null || bgColor.isEmpty) ? null : bgColor,
    isFallback: true,
  );
}

// Attempts to parse the `<securitylabel/>`'s `<label/>` child (the
// primary, policy-encoded label) and render its display marking against a
// known SPIF. Returns null (never throws) if the label is empty,
// unsupported, or otherwise cannot be decoded/rendered - callers should
// then fall back to the server-supplied `<displaymarking/>`.
SecurityLabelInfo? _tryParseLabelMarking(XmppElement securityLabel) {
  final labelElement = securityLabel.getChild('label');
  if (labelElement == null || labelElement.children.isEmpty) {
    // An empty <label/> explicitly means "use the default label" per
    // XEP-0258, which we don't currently model - fall back.
    return null;
  }
  final essLabel = labelElement.children.firstWhere(
    (c) =>
        c.name == 'esssecuritylabel' &&
        c.getAttribute('xmlns')?.value == 'urn:xmpp:sec-label:ess:0',
    orElse: () => XmppElement(),
  );
  final base64Data = essLabel.textValue?.trim();
  if (essLabel.name == null || base64Data == null || base64Data.isEmpty) {
    // Only the ESS/BER encoding (the only one shown in XEP-0258 itself)
    // is currently supported.
    return null;
  }
  try {
    final bytes = base64.decode(base64Data);
    final data = latin1.decode(bytes);
    final label = spiffing.Label.parse(data, spiffing.Format.ber);
    final text = label.policy.displayMarking(label);
    if (text.trim().isEmpty) {
      return null;
    }
    final fgColour = label.classification.fgcolour.trim();
    return SecurityLabelInfo(
      text: text,
      fgColor: fgColour.isEmpty ? null : fgColour,
    );
  } catch (_) {
    // No policy known for this label, undecodable data, etc. - fall back
    // to the server-supplied <displaymarking/>.
    return null;
  }
}
