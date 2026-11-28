import '../location/geoloc.dart';
import '../xmpp/message_location.dart';

// The origin of a [ChatMessage], used to distinguish messages replayed
// from XEP-0313 Message Archive Management (MAM), mirrored via XEP-0280
// Carbons, and ones observed live on the wire. Represented as a plain String
// (rather than a Dart enum) to stay consistent with the rest of this class's
// simple-string-field style and to keep storage/serialization trivial. Room
// for future sources such as 'offline' or 'history' if/when those are
// distinguished.
class MessageSource {
  MessageSource._();

  // A message replayed from a XEP-0313 MAM `<result/>` archive query.
  static const String mam = 'mam';

  // A message observed live (incoming or outgoing) on the current stream.
  static const String live = 'live';

  // A message mirrored from another resource by XEP-0280 Carbons.
  static const String carbon = 'carbon';
}

class ChatMessage {
  ChatMessage({
    required this.from,
    required this.to,
    required this.body,
    required this.timestamp,
    required this.outgoing,
    this.messageId,
    this.mamId,
    this.stanzaId,
    this.oobUrl,
    this.oobDescription,
    this.rawXml,
    this.inviteRoomJid,
    this.inviteReason,
    this.invitePassword,
    this.fileTransferId,
    this.fileName,
    this.fileSize,
    this.fileMime,
    this.fileBytes,
    this.fileState,
    this.edited = false,
    this.editedAt,
    this.retracted = false,
    this.retractedAt,
    this.moderated = false,
    this.moderationReason,
    this.senderOccupantId,
    this.reactions,
    this.replyToId,
    this.replyToJid,
    this.replyFallback,
    this.callSid,
    this.callVideo = false,
    this.callStatus,
    this.callStartedAt,
    this.callEndedAt,
    this.acked = false,
    this.receiptReceived = false,
    this.displayed = false,
    this.readByMe = false,
    this.markerSent = false,
    this.receiptSent = false,
    this.locallyOriginated = false,
    this.securityLabelText,
    this.securityLabelFgColor,
    this.securityLabelBgColor,
    this.securityLabelIsFallback = false,
    this.webxdcThreadId,
    this.isWebxdcWidget = false,
    this.webxdcDocument,
    this.webxdcSummary,
    this.webxdcJsonPayload,
    this.encryptionProtocol,
    this.encryptionError,
    this.plaintext,
    this.source = MessageSource.live,
  });

  final String from;
  final String to;
  final String body;
  final DateTime timestamp;
  final bool outgoing;
  final String? messageId;
  final String? mamId;
  final String? stanzaId;
  final String? oobUrl;
  final String? oobDescription;
  final String? rawXml;

  /// The inline XEP-0080 location preserved in the message's original XML.
  GeoLocation? get location =>
      rawXml == null || retracted ? null : locationFromMessageXml(rawXml!);
  final String? inviteRoomJid;
  final String? inviteReason;
  final String? invitePassword;
  final String? fileTransferId;
  final String? fileName;
  final int? fileSize;
  final String? fileMime;
  final int? fileBytes;
  final String? fileState;
  final bool edited;
  final DateTime? editedAt;
  // XEP-0424: whether this message has been retracted (currently only set
  // for "live retractions", i.e. when the `<retract/>` request itself was
  // observed), and the timestamp at which that retraction was observed.
  final bool retracted;
  final DateTime? retractedAt;
  // XEP-0425: whether this message was retracted by room moderation
  // (as opposed to a XEP-0424 self-retraction by its original sender).
  // Set together with [retracted]/[retractedAt] (moderation is rendered
  // the same way, struck through, but with a "Moderated" chip instead of
  // "Retracted"). When the moderator supplied a reason, [body] is
  // replaced entirely with that reason and is not struck through - see
  // [moderationReason].
  final bool moderated;
  // The moderator-supplied reason for a XEP-0425 moderation action, when
  // one was given. When present, this text replaces [body] for display.
  final String? moderationReason;
  // XEP-0421/XEP-0424: the sender's anonymous unique occupant identifier
  // at the time this (MUC) message was sent, when the room discloses one.
  // Used to authorise a later retraction request against the same
  // occupant identity, even if the sender's nickname later changes.
  final String? senderOccupantId;
  final Map<String, List<String>>? reactions;
  final String? replyToId;
  final String? replyToJid;
  final String? replyFallback;
  final String? callSid;
  final bool? callVideo;
  final String? callStatus;
  final DateTime? callStartedAt;
  final DateTime? callEndedAt;
  // Whether an outgoing message has a server acknowledgement, either from
  // QUIC/XEP-0198 or from an observed Carbon sent-copy.
  final bool acked;
  final bool receiptReceived;
  final bool displayed;
  // Whether the local user has read this incoming message.
  final bool readByMe;
  // Whether a XEP-0333 displayed marker has been sent for this message.
  final bool markerSent;
  // Whether a XEP-0184 delivery receipt has been sent for this message.
  final bool receiptSent;
  // Whether this exact device/session wrote the outgoing stanza itself (as
  // opposed to merely observing it, e.g. via a XEP-0280 carbon reflecting a
  // send performed by another of the user's resources). Only locally
  // originated messages can be candidates for [UnackedMessageRecovery]
  // resend-on-reconnect; a Carbon acknowledgement must never make this
  // device resend a message sent by another resource.
  final bool locallyOriginated;
  // XEP-0258: the display marking text of this message's security label,
  // and its suggested foreground/background colours, or null if the
  // message carries no security label. When [securityLabelIsFallback] is
  // true, the label's `<label/>` could not be parsed against a known
  // security policy, so this text/colour came from the server's
  // pre-rendered `<displaymarking/>` instead and hasn't been
  // policy-verified.
  final String? securityLabelText;
  final String? securityLabelFgColor;
  final String? securityLabelBgColor;
  final bool securityLabelIsFallback;
  // XEP-0491: the `<thread/>` id linking a widget-sharing offer message
  // and its subsequent updates.
  final String? webxdcThreadId;
  // XEP-0491: whether this message is the original widget-sharing offer
  // (as opposed to a plain file/oob attachment).
  final bool isWebxdcWidget;
  // XEP-0491: the latest known document/title for the widget, as carried
  // by this specific message.
  final String? webxdcDocument;
  // XEP-0491: the latest known summary text for the widget, as carried
  // by this specific message.
  final String? webxdcSummary;
  // XEP-0491: this message's own webxdc JSON payload as received on it
  // (not the "latest merged state" across the whole thread).
  final String? webxdcJsonPayload;
  // The E2EE protocol identifier (e.g. 'omemo2') that produced/protects
  // this message, or null if it is unencrypted. Mirrors
  // [EncryptionBackend.protocolId] (see lib/encryption/encryption_backend.dart).
  final String? encryptionProtocol;
  // A human-readable description of why an encrypted message could not be
  // decrypted, or null if decryption succeeded (or the message isn't
  // encrypted). When set, the UI should render an "undecryptable message"
  // placeholder instead of [body].
  final String? encryptionError;
  // The actual decrypted plaintext of this message, when known, kept
  // separate from [body] (which, for an encrypted message, may instead
  // hold the wire-level XEP-0380 fallback text copied verbatim from the
  // original/replayed stanza - see e.g. a MAM catch-up or carbon replay of
  // an already-decrypted message, which never re-runs decryption and so
  // only ever knows the fallback text). Once set for a given messageId, a
  // later merge must never clear or replace it with that fallback text;
  // this is what keeps a successfully decrypted message's text stable
  // (both inbound and outbound) across restarts and history replays.
  final String? plaintext;
  // Where this message came from: [MessageSource.mam] when replayed from a
  // MAM archive query, [MessageSource.carbon] when mirrored by Carbons, or
  // [MessageSource.live] when observed live. Defaults to [MessageSource.live],
  // matching historical (pre-this-field) behaviour.
  final String source;

  // Sentinel object used to distinguish "caller passed null explicitly" from
  // "caller did not pass this parameter" in copyWith.
  static const Object _absent = Object();

  ChatMessage copyWith({
    String? from,
    String? to,
    String? body,
    DateTime? timestamp,
    bool? outgoing,
    Object? messageId = _absent,
    Object? mamId = _absent,
    Object? stanzaId = _absent,
    Object? oobUrl = _absent,
    Object? oobDescription = _absent,
    Object? rawXml = _absent,
    Object? inviteRoomJid = _absent,
    Object? inviteReason = _absent,
    Object? invitePassword = _absent,
    Object? fileTransferId = _absent,
    Object? fileName = _absent,
    Object? fileSize = _absent,
    Object? fileMime = _absent,
    Object? fileBytes = _absent,
    Object? fileState = _absent,
    bool? edited,
    Object? editedAt = _absent,
    bool? retracted,
    Object? retractedAt = _absent,
    bool? moderated,
    Object? moderationReason = _absent,
    Object? senderOccupantId = _absent,
    Object? reactions = _absent,
    Object? replyToId = _absent,
    Object? replyToJid = _absent,
    Object? replyFallback = _absent,
    Object? callSid = _absent,
    Object? callVideo = _absent,
    Object? callStatus = _absent,
    Object? callStartedAt = _absent,
    Object? callEndedAt = _absent,
    bool? acked,
    bool? receiptReceived,
    bool? displayed,
    bool? readByMe,
    bool? markerSent,
    bool? receiptSent,
    bool? locallyOriginated,
    Object? securityLabelText = _absent,
    Object? securityLabelFgColor = _absent,
    Object? securityLabelBgColor = _absent,
    bool? securityLabelIsFallback,
    Object? webxdcThreadId = _absent,
    bool? isWebxdcWidget,
    Object? webxdcDocument = _absent,
    Object? webxdcSummary = _absent,
    Object? webxdcJsonPayload = _absent,
    Object? encryptionProtocol = _absent,
    Object? encryptionError = _absent,
    Object? plaintext = _absent,
    String? source,
  }) {
    return ChatMessage(
      from: from ?? this.from,
      to: to ?? this.to,
      body: body ?? this.body,
      timestamp: timestamp ?? this.timestamp,
      outgoing: outgoing ?? this.outgoing,
      messageId: identical(messageId, _absent)
          ? this.messageId
          : messageId as String?,
      mamId: identical(mamId, _absent) ? this.mamId : mamId as String?,
      stanzaId: identical(stanzaId, _absent)
          ? this.stanzaId
          : stanzaId as String?,
      oobUrl: identical(oobUrl, _absent) ? this.oobUrl : oobUrl as String?,
      oobDescription: identical(oobDescription, _absent)
          ? this.oobDescription
          : oobDescription as String?,
      rawXml: identical(rawXml, _absent) ? this.rawXml : rawXml as String?,
      inviteRoomJid: identical(inviteRoomJid, _absent)
          ? this.inviteRoomJid
          : inviteRoomJid as String?,
      inviteReason: identical(inviteReason, _absent)
          ? this.inviteReason
          : inviteReason as String?,
      invitePassword: identical(invitePassword, _absent)
          ? this.invitePassword
          : invitePassword as String?,
      fileTransferId: identical(fileTransferId, _absent)
          ? this.fileTransferId
          : fileTransferId as String?,
      fileName: identical(fileName, _absent)
          ? this.fileName
          : fileName as String?,
      fileSize: identical(fileSize, _absent) ? this.fileSize : fileSize as int?,
      fileMime: identical(fileMime, _absent)
          ? this.fileMime
          : fileMime as String?,
      fileBytes: identical(fileBytes, _absent)
          ? this.fileBytes
          : fileBytes as int?,
      fileState: identical(fileState, _absent)
          ? this.fileState
          : fileState as String?,
      edited: edited ?? this.edited,
      editedAt: identical(editedAt, _absent)
          ? this.editedAt
          : editedAt as DateTime?,
      retracted: retracted ?? this.retracted,
      retractedAt: identical(retractedAt, _absent)
          ? this.retractedAt
          : retractedAt as DateTime?,
      moderated: moderated ?? this.moderated,
      moderationReason: identical(moderationReason, _absent)
          ? this.moderationReason
          : moderationReason as String?,
      senderOccupantId: identical(senderOccupantId, _absent)
          ? this.senderOccupantId
          : senderOccupantId as String?,
      reactions: identical(reactions, _absent)
          ? this.reactions
          : reactions as Map<String, List<String>>?,
      replyToId: identical(replyToId, _absent)
          ? this.replyToId
          : replyToId as String?,
      replyToJid: identical(replyToJid, _absent)
          ? this.replyToJid
          : replyToJid as String?,
      replyFallback: identical(replyFallback, _absent)
          ? this.replyFallback
          : replyFallback as String?,
      callSid: identical(callSid, _absent) ? this.callSid : callSid as String?,
      callVideo: identical(callVideo, _absent)
          ? this.callVideo
          : callVideo as bool?,
      callStatus: identical(callStatus, _absent)
          ? this.callStatus
          : callStatus as String?,
      callStartedAt: identical(callStartedAt, _absent)
          ? this.callStartedAt
          : callStartedAt as DateTime?,
      callEndedAt: identical(callEndedAt, _absent)
          ? this.callEndedAt
          : callEndedAt as DateTime?,
      acked: acked ?? this.acked,
      receiptReceived: receiptReceived ?? this.receiptReceived,
      displayed: displayed ?? this.displayed,
      readByMe: readByMe ?? this.readByMe,
      markerSent: markerSent ?? this.markerSent,
      receiptSent: receiptSent ?? this.receiptSent,
      locallyOriginated: locallyOriginated ?? this.locallyOriginated,
      securityLabelText: identical(securityLabelText, _absent)
          ? this.securityLabelText
          : securityLabelText as String?,
      securityLabelFgColor: identical(securityLabelFgColor, _absent)
          ? this.securityLabelFgColor
          : securityLabelFgColor as String?,
      securityLabelBgColor: identical(securityLabelBgColor, _absent)
          ? this.securityLabelBgColor
          : securityLabelBgColor as String?,
      securityLabelIsFallback:
          securityLabelIsFallback ?? this.securityLabelIsFallback,
      webxdcThreadId: identical(webxdcThreadId, _absent)
          ? this.webxdcThreadId
          : webxdcThreadId as String?,
      isWebxdcWidget: isWebxdcWidget ?? this.isWebxdcWidget,
      webxdcDocument: identical(webxdcDocument, _absent)
          ? this.webxdcDocument
          : webxdcDocument as String?,
      webxdcSummary: identical(webxdcSummary, _absent)
          ? this.webxdcSummary
          : webxdcSummary as String?,
      webxdcJsonPayload: identical(webxdcJsonPayload, _absent)
          ? this.webxdcJsonPayload
          : webxdcJsonPayload as String?,
      encryptionProtocol: identical(encryptionProtocol, _absent)
          ? this.encryptionProtocol
          : encryptionProtocol as String?,
      encryptionError: identical(encryptionError, _absent)
          ? this.encryptionError
          : encryptionError as String?,
      plaintext: identical(plaintext, _absent)
          ? this.plaintext
          : plaintext as String?,
      source: source ?? this.source,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'from': from,
      'to': to,
      'body': body,
      'timestamp': timestamp.toIso8601String(),
      'outgoing': outgoing,
      'messageId': messageId,
      'mamId': mamId,
      'stanzaId': stanzaId,
      'oobUrl': oobUrl,
      'oobDescription': oobDescription,
      'rawXml': rawXml,
      'inviteRoomJid': inviteRoomJid,
      'inviteReason': inviteReason,
      'invitePassword': invitePassword,
      'fileTransferId': fileTransferId,
      'fileName': fileName,
      'fileSize': fileSize,
      'fileMime': fileMime,
      'fileBytes': fileBytes,
      'fileState': fileState,
      'edited': edited,
      'editedAt': editedAt?.toIso8601String(),
      'retracted': retracted,
      'retractedAt': retractedAt?.toIso8601String(),
      'moderated': moderated,
      'moderationReason': moderationReason,
      'senderOccupantId': senderOccupantId,
      'reactions': reactions ?? const {},
      'replyToId': replyToId,
      'replyToJid': replyToJid,
      'replyFallback': replyFallback,
      'callSid': callSid,
      'callVideo': callVideo ?? false,
      'callStatus': callStatus,
      'callStartedAt': callStartedAt?.toIso8601String(),
      'callEndedAt': callEndedAt?.toIso8601String(),
      'acked': acked,
      'receiptReceived': receiptReceived,
      'displayed': displayed,
      'readByMe': readByMe,
      'markerSent': markerSent,
      'receiptSent': receiptSent,
      'locallyOriginated': locallyOriginated,
      'securityLabelText': securityLabelText,
      'securityLabelFgColor': securityLabelFgColor,
      'securityLabelBgColor': securityLabelBgColor,
      'securityLabelIsFallback': securityLabelIsFallback,
      'webxdcThreadId': webxdcThreadId,
      'isWebxdcWidget': isWebxdcWidget,
      'webxdcDocument': webxdcDocument,
      'webxdcSummary': webxdcSummary,
      'webxdcJsonPayload': webxdcJsonPayload,
      'encryptionProtocol': encryptionProtocol,
      'encryptionError': encryptionError,
      'plaintext': plaintext,
      'source': source,
    };
  }

  static ChatMessage? fromMap(Map<String, dynamic>? map) {
    if (map == null) {
      return null;
    }
    final from = map['from']?.toString() ?? '';
    final to = map['to']?.toString() ?? '';
    final body = map['body']?.toString() ?? '';
    final ts = map['timestamp']?.toString() ?? '';
    final outgoing = map['outgoing'] == true;
    final messageId = map['messageId']?.toString();
    final mamId = map['mamId']?.toString();
    final stanzaId = map['stanzaId']?.toString();
    final oobUrl = map['oobUrl']?.toString();
    final oobDescription = map['oobDescription']?.toString();
    final rawXml = map['rawXml']?.toString();
    final inviteRoomJid = map['inviteRoomJid']?.toString();
    final inviteReason = map['inviteReason']?.toString();
    final invitePassword = map['invitePassword']?.toString();
    final fileTransferId = map['fileTransferId']?.toString();
    final fileName = map['fileName']?.toString();
    final fileSizeRaw = map['fileSize'];
    final fileBytesRaw = map['fileBytes'];
    final fileMime = map['fileMime']?.toString();
    final fileState = map['fileState']?.toString();
    final edited = map['edited'] == true;
    final editedAtRaw = map['editedAt']?.toString();
    final retracted = map['retracted'] == true;
    final retractedAtRaw = map['retractedAt']?.toString();
    final moderated = map['moderated'] == true;
    final moderationReason = map['moderationReason']?.toString();
    final senderOccupantId = map['senderOccupantId']?.toString();
    final reactions = _parseReactions(map['reactions']);
    final replyToId = map['replyToId']?.toString();
    final replyToJid = map['replyToJid']?.toString();
    final replyFallback = map['replyFallback']?.toString();
    final callSid = map['callSid']?.toString();
    final callVideo = map['callVideo'] == true;
    final callStatus = map['callStatus']?.toString();
    final callStartedAt = DateTime.tryParse(
      map['callStartedAt']?.toString() ?? '',
    );
    final callEndedAt = DateTime.tryParse(map['callEndedAt']?.toString() ?? '');
    final acked = map['acked'] == true;
    // Older cache records predate persisted tick state. An outgoing message
    // restored without that state is necessarily historical, so treat it as
    // delivered instead of regressing it to the pending/no-tick state.
    final receiptReceived = map.containsKey('receiptReceived')
        ? map['receiptReceived'] == true
        : outgoing;
    final displayed = map['displayed'] == true;
    final readByMe = map['readByMe'] == true;
    final markerSent = map['markerSent'] == true;
    final receiptSent = map['receiptSent'] == true;
    // Older cache records predate this flag. A restored outgoing message
    // with no recorded value can't be proven to be a carbon reflection, so
    // default it to [outgoing] to preserve the pre-existing resend
    // behaviour for genuinely own messages persisted before this field
    // existed.
    final locallyOriginated = map.containsKey('locallyOriginated')
        ? map['locallyOriginated'] == true
        : outgoing;
    final securityLabelText = map['securityLabelText']?.toString();
    final securityLabelFgColor = map['securityLabelFgColor']?.toString();
    final securityLabelBgColor = map['securityLabelBgColor']?.toString();
    final securityLabelIsFallback = map['securityLabelIsFallback'] == true;
    final webxdcThreadId = map['webxdcThreadId']?.toString();
    final isWebxdcWidget = map['isWebxdcWidget'] == true;
    final webxdcDocument = map['webxdcDocument']?.toString();
    final webxdcSummary = map['webxdcSummary']?.toString();
    final webxdcJsonPayload = map['webxdcJsonPayload']?.toString();
    final encryptionProtocol = map['encryptionProtocol']?.toString();
    final encryptionError = map['encryptionError']?.toString();
    final plaintext = map['plaintext']?.toString();
    // Older cache records predate this field. A restored message with no
    // recorded source can't be proven to have come from MAM, so default it
    // to [MessageSource.live] to preserve the pre-existing (unwrapped-live)
    // behaviour for messages persisted before this field existed.
    final source = map['source']?.toString();
    final hasSource = source != null && source.isNotEmpty;
    final fileSize = fileSizeRaw is int
        ? fileSizeRaw
        : int.tryParse(fileSizeRaw?.toString() ?? '');
    final fileBytes = fileBytesRaw is int
        ? fileBytesRaw
        : int.tryParse(fileBytesRaw?.toString() ?? '');
    final hasBody = body.isNotEmpty;
    final hasOobUrl = oobUrl != null && oobUrl.isNotEmpty;
    final hasRawXml = rawXml != null && rawXml.isNotEmpty;
    final hasInvite = inviteRoomJid != null && inviteRoomJid.isNotEmpty;
    final hasFileTransfer = fileTransferId != null && fileTransferId.isNotEmpty;
    final hasWebxdc =
        isWebxdcWidget || (webxdcThreadId != null && webxdcThreadId.isNotEmpty);
    if (from.isEmpty ||
        to.isEmpty ||
        ts.isEmpty ||
        !hasRawXml ||
        (!hasBody &&
            !hasOobUrl &&
            !hasInvite &&
            !hasFileTransfer &&
            !hasWebxdc &&
            (!hasRawXml || locationFromMessageXml(rawXml) == null))) {
      return null;
    }
    final timestamp = DateTime.tryParse(ts);
    if (timestamp == null) {
      return null;
    }
    final editedAt = editedAtRaw == null
        ? null
        : DateTime.tryParse(editedAtRaw);
    final retractedAt = retractedAtRaw == null
        ? null
        : DateTime.tryParse(retractedAtRaw);
    return ChatMessage(
      from: from,
      to: to,
      body: body,
      timestamp: timestamp,
      outgoing: outgoing,
      messageId: messageId,
      mamId: mamId,
      stanzaId: stanzaId,
      oobUrl: oobUrl,
      oobDescription: oobDescription,
      rawXml: rawXml,
      inviteRoomJid: inviteRoomJid,
      inviteReason: inviteReason,
      invitePassword: invitePassword,
      fileTransferId: fileTransferId,
      fileName: fileName,
      fileSize: fileSize,
      fileMime: fileMime,
      fileBytes: fileBytes,
      fileState: fileState,
      edited: edited,
      editedAt: editedAt,
      retracted: retracted,
      retractedAt: retractedAt,
      moderated: moderated,
      moderationReason: moderationReason,
      senderOccupantId: senderOccupantId,
      reactions: reactions,
      replyToId: replyToId,
      replyToJid: replyToJid,
      replyFallback: replyFallback,
      callSid: callSid,
      callVideo: callVideo,
      callStatus: callStatus,
      callStartedAt: callStartedAt,
      callEndedAt: callEndedAt,
      acked: acked,
      receiptReceived: receiptReceived,
      displayed: displayed,
      readByMe: readByMe,
      markerSent: markerSent,
      receiptSent: receiptSent,
      locallyOriginated: locallyOriginated,
      securityLabelText: securityLabelText,
      securityLabelFgColor: securityLabelFgColor,
      securityLabelBgColor: securityLabelBgColor,
      securityLabelIsFallback: securityLabelIsFallback,
      webxdcThreadId: webxdcThreadId,
      isWebxdcWidget: isWebxdcWidget,
      webxdcDocument: webxdcDocument,
      webxdcSummary: webxdcSummary,
      webxdcJsonPayload: webxdcJsonPayload,
      encryptionProtocol: encryptionProtocol,
      encryptionError: encryptionError,
      plaintext: plaintext,
      source: hasSource ? source : MessageSource.live,
    );
  }

  static Map<String, List<String>> _parseReactions(dynamic raw) {
    if (raw is! Map) {
      return const {};
    }
    final result = <String, List<String>>{};
    for (final entry in raw.entries) {
      final emoji = entry.key?.toString() ?? '';
      if (emoji.isEmpty) {
        continue;
      }
      final value = entry.value;
      if (value is List) {
        final senders = value
            .map((item) => item.toString())
            .where((item) => item.isNotEmpty)
            .toList();
        if (senders.isNotEmpty) {
          result[emoji] = senders;
        }
      }
    }
    return result.isEmpty ? const {} : result;
  }
}
