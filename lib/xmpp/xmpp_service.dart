import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_webxdc/flutter_webxdc.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:spiffing/spiffing.dart' as spiffing;
import 'package:xml/xml.dart' as xmlpkg;
import 'package:xmpp_stone/xmpp_stone.dart';

import '../deployment_defaults.dart';
import '../location/device_location.dart';
import '../location/geoloc.dart';
import '../location/location_events.dart';
import '../location/location_pep.dart';
import '../models/chat_message.dart';
import '../models/contact_entry.dart';
import '../models/keepalive_tuning.dart';
import '../models/muc_notify_settings.dart';
import '../models/pending_room_invite.dart';
import '../models/room_entry.dart';
import '../models/room_occupant.dart';
import '../bookmarks/bookmarks_manager.dart';
import '../encryption/encryption_backend.dart';
import '../encryption/encryption_manager.dart';
import '../encryption/omemo2_backend.dart' show Omemo2DeviceFingerprint;
import '../encryption/ox_backend.dart' show OxKeyFingerprint;
import '../pep/pep_explorer.dart';
import '../pep/pep_manager.dart';
import '../pep/pep_caps_manager.dart';
import '../storage/fast_token_record.dart';
import '../storage/iap_cache_record.dart';
import '../storage/storage_service.dart';
import '../av/call_session.dart';
import '../av/call_quality.dart';
import '../av/media_session.dart';
import '../av/muji_session.dart';
import '../av/sdp_mapper.dart';
import '../utils/graph_statistics.dart';
import 'call_ice.dart';
import 'certificate_trust.dart';
import 'extdisco.dart';
import 'jmi.dart';
import 'blocking.dart';
import 'control_message_outbox.dart';
import 'http_upload.dart';
import 'jingle_grouping.dart';
import 'mam_cursor.dart';
import 'mam_coordinator.dart';
import 'mam_cursor_store.dart';
import 'mam_merge_engine.dart';
import 'mam_query_planner.dart';
import 'mam_fin_page.dart';
import 'muc_invite.dart';
import 'muc_self_ping.dart';
import 'muc_config.dart';
import 'room_config.dart';
import 'jid_discovery.dart';
import 'chat_message_mutations.dart';
import 'firebase_push_token_provider.dart';
import 'pep_publish.dart';
import 'push_notifications.dart';
import 'message_intent_builder.dart';
import 'message_location.dart';
import 'message_stanza_parser.dart';
import 'startup_fetch_helpers.dart';
import 'vcard_utils.dart';
import 'webxdc.dart';
import 'ws_endpoint.dart';
import 'srv_lookup.dart';
import 'dns_cache.dart';
import 'srv_target.dart';
import 'alt_connection.dart';
import 'package:flutter_quic/flutter_quic.dart' show QuicConnectionStats;
// ignore_for_file: implementation_imports
import 'package:xmpp_stone/src/connection/XmppWebsocketApi.dart';
import 'quic_endpoint_plan.dart';
import 'quic_xmpp_socket.dart';
import 'quic_write_tracker.dart';
import 'liveness_controller.dart';
import 'recovery_work_queue.dart';
import 'room_nickname.dart';
import 'security_label_catalog.dart';
import 'security_label_policy.dart';
import 'tcp_endpoint_plan.dart';
import 'unacked_message_recovery.dart';

class ReplyReference {
  const ReplyReference({
    required this.id,
    required this.toJid,
    required this.fallback,
  });

  final String id;
  final String toJid;
  final String fallback;
}

enum XmppStatus { disconnected, connecting, connected, error }

enum CsiOverrideMode { auto, active, inactive }

/// Captures all parameters passed to [XmppService.connect] so that a failed
/// connection attempt can be automatically retried with identical settings.
class _ConnectArgs {
  const _ConnectArgs({
    required this.jid,
    required this.password,
    required this.displayName,
    required this.resource,
    this.host,
    required this.port,
    required this.useWebSocket,
    required this.directTls,
    this.connectionUrl,
    this.serverCertificateHash,
    required this.useQuic,
    required this.useTcp,
  });

  final String jid;
  final String password;
  final String displayName;
  final String resource;
  final String? host;
  final int port;
  final bool useWebSocket;
  final bool directTls;
  final String? connectionUrl;
  final String? serverCertificateHash;
  final bool useQuic;
  final bool useTcp;
}

class XmppService extends ChangeNotifier {
  /// Platform hooks: Android stops its foreground service on reset and starts
  /// a fresh service before the next connection attempt.
  Future<void> Function()? startBackgroundService;
  Future<void> Function()? stopBackgroundService;
  int _connectGeneration = 0;
  Completer<void>? _connectCompletion;
  Future<void>? _disconnecting;

  final MessageStanzaParser _messageStanzaParser = const MessageStanzaParser();

  XmppService() {
    _controlMessageOutbox = ControlMessageOutbox(
      onChanged: (entries) => _storage?.storeControlMessageOutbox(entries),
    );
    _messageIntentBuilder = MessageIntentBuilder(
      currentUserBareJid: () => _currentUserBareJid,
      activeChatBareJid: () => _activeChatBareJid,
      parseJmiAction: parseJmiAction,
      extractReceiptsId: _messageStanzaParser.extractReceiptsId,
      extractMarkerId: _messageStanzaParser.extractMarkerId,
      extractReactionUpdate: _messageStanzaParser.extractReactionUpdate,
      reactionChatTarget: _reactionChatTarget,
      extractOobInfoFromStanza: _messageStanzaParser.extractOobInfo,
      extractLocation: _messageStanzaParser.extractLocation,
      extractReplyPayload: _messageStanzaParser.extractReplyPayload,
      extractSecurityLabel: _messageStanzaParser.extractSecurityLabel,
      isArchivedStanza: _isArchivedStanza,
      bareJid: _bareJid,
      hasReceiptRequest: _messageStanzaParser.hasReceiptRequest,
      hasMarkable: _messageStanzaParser.hasMarkable,
      serializeStanza: _serializeStanza,
      now: DateTime.now,
      extractThread: _messageStanzaParser.extractThread,
      extractWebxdcUpdate: _messageStanzaParser.extractWebxdcUpdate,
      isWebxdcWidgetOffer: (stanza, url) =>
          _messageStanzaParser.isWebxdcWidgetOffer(stanza, oobUrl: url),
    );
    _mamCoordinator = MamCoordinator(
      cursorStore: _mamCursorStore,
      adapter: CallbackMamQueryAdapter(_dispatchMamPlan),
    );
  }

  late final MessageIntentBuilder _messageIntentBuilder;
  late final MamCoordinator _mamCoordinator;
  late final ControlMessageOutbox _controlMessageOutbox;

  LocationEventTracker _locationTracker = LocationEventTracker();
  Future<void> _locationOperations = Future.value();
  int _locationSession = 0;
  LocationPepSendIq? _locationSendIqForTesting;

  /// Current PEP locations, keyed by publisher bare JID. Not persisted.
  Map<String, LocationEvent> get currentLocations => _locationTracker.current;

  /// The location most recently published to our own account's XEP-0080/PEP
  /// node (by this device or another one signed in to the same account), if
  /// any. Devices without their own positioning (e.g. Linux desktop) can use
  /// this as a reasonable stand-in for "my location": a device that already
  /// publishes to our own PEP node is assumed to travel with the user.
  GeoLocation? get ownPepLocation {
    final self = _currentUserBareJid;
    if (self == null) return null;
    return currentLocations[self]?.location;
  }

  /// Publishes only after confirming the server's roster-group access policy.
  /// The node must already exist and support owner configuration and options.
  Future<bool> publishLocation(
    GeoLocation location, {
    required Iterable<String> groups,
  }) => _queueLocationOperation(location, groups);

  /// Publishes an empty location; previously delivered locations remain exposed.
  Future<bool> stopLocation({required Iterable<String> groups}) =>
      _queueLocationOperation(GeoLocation(), groups);

  // ── Continuous PEP location sharing ───────────────────────────────────────
  //
  // Once started, a fresh device fix is published immediately and then on a
  // repeating schedule: a short interval while the app is in the foreground
  // (the user is more likely to be moving/watching) and a longer interval
  // while backgrounded, to save battery. The schedule self-reschedules on
  // every tick so a foreground/background transition takes effect on the
  // next publish rather than requiring a restart.
  Timer? _continuousLocationTimer;
  List<String> _continuousLocationGroups = const [];
  Duration _continuousLocationForegroundInterval = const Duration(
    minutes: 2,
  );
  Duration _continuousLocationBackgroundInterval = const Duration(
    minutes: 10,
  );
  DeviceLocation _continuousLocationDevice = DeviceLocation();
  Future<DeviceLocationResult> Function()? _continuousLocationAcquireForTesting;

  /// Whether continuous PEP location sharing is currently active.
  bool get isSharingLocationContinuously => _continuousLocationTimer != null;

  /// Starts (or re-configures) continuous PEP location publishing: an
  /// immediate fix is published, then fresh fixes are republished on a
  /// foreground/background-aware schedule until [stopContinuousLocationSharing]
  /// is called. Returns whether the first publish succeeded.
  Future<bool> startContinuousLocationSharing({
    required Iterable<String> groups,
    Duration foregroundInterval = const Duration(minutes: 2),
    Duration backgroundInterval = const Duration(minutes: 10),
  }) async {
    _continuousLocationGroups = groups.toList();
    _continuousLocationForegroundInterval = foregroundInterval;
    _continuousLocationBackgroundInterval = backgroundInterval;
    final wasRunning = _continuousLocationTimer != null;
    final success = await _publishContinuousLocationFix();
    if (!wasRunning) {
      notifyListeners();
    }
    _scheduleNextContinuousLocationPublish();
    return success;
  }

  /// Stops continuous PEP location publishing. Does not retract or clear any
  /// previously published location; call [stopLocation] separately for that.
  void stopContinuousLocationSharing() {
    if (_continuousLocationTimer == null) return;
    _continuousLocationTimer?.cancel();
    _continuousLocationTimer = null;
    notifyListeners();
  }

  void _scheduleNextContinuousLocationPublish() {
    _continuousLocationTimer?.cancel();
    final interval = _backgroundMode
        ? _continuousLocationBackgroundInterval
        : _continuousLocationForegroundInterval;
    _continuousLocationTimer = Timer(interval, () async {
      await _publishContinuousLocationFix();
      if (_continuousLocationTimer != null) {
        _scheduleNextContinuousLocationPublish();
      }
    });
  }

  Future<bool> _publishContinuousLocationFix() async {
    // Uses the balanced-power-accuracy fix (Android's FLP
    // PRIORITY_BALANCED_POWER_ACCURACY with a 100m movement filter) rather
    // than DeviceLocation.acquire()'s high-precision GPS fix: cheaper on
    // battery for repeated polling and doesn't require precise-location
    // permission, while still needing no more than the existing
    // while-in-use/always permission already requested for one-shot shares.
    final acquire =
        _continuousLocationAcquireForTesting ??
        _continuousLocationDevice.acquireBalanced;
    final result = await acquire();
    final location = result.location;
    if (location == null) return false;
    return publishLocation(location, groups: _continuousLocationGroups);
  }

  @visibleForTesting
  void setContinuousLocationTestHooks({
    DeviceLocation? device,
    Future<DeviceLocationResult> Function()? acquire,
  }) {
    if (device != null) _continuousLocationDevice = device;
    _continuousLocationAcquireForTesting = acquire;
  }

  @override
  void dispose() {
    _continuousLocationTimer?.cancel();
    _continuousLocationTimer = null;
    super.dispose();
  }

  Future<bool> _queueLocationOperation(
    GeoLocation location,
    Iterable<String> groups,
  ) {
    final allowed = groups.toSet();
    if (allowed.isEmpty || allowed.any((group) => group.trim().isEmpty)) {
      throw ArgumentError.value(
        groups,
        'groups',
        'Must contain non-empty group names',
      );
    }
    final session = _locationSession;
    final self = _currentUserBareJid;
    final connection = _connection;
    final testSend = _locationSendIqForTesting;
    final result = _locationOperations.then((_) async {
      if (self == null ||
          _status != XmppStatus.connected ||
          session != _locationSession ||
          (connection == null && testSend == null)) {
        return false;
      }
      Future<IqStanza?> send(IqStanza iq) async {
        if (session != _locationSession ||
            _status != XmppStatus.connected ||
            (testSend == null && !identical(connection, _connection))) {
          return null;
        }
        final response = testSend != null
            ? await testSend(iq)
            : await _sendLocationIq(connection!, iq);
        if (session != _locationSession ||
            _status != XmppStatus.connected ||
            (testSend == null && !identical(connection, _connection))) {
          return null;
        }
        final from = response?.fromJid;
        if (from != null && from.fullJid != self) return null;
        return response;
      }

      return LocationPep(
        selfBareJid: self,
        sendIq: send,
      ).publish(location, groups: allowed);
    });
    _locationOperations = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<IqStanza?> _sendLocationIq(Connection connection, IqStanza iq) async {
    final response = Completer<IqStanza?>();
    final subscription = connection.inStanzasStream.listen((stanza) {
      if (stanza is IqStanza &&
          stanza.id == iq.id &&
          (stanza.type == IqStanzaType.RESULT ||
              stanza.type == IqStanzaType.ERROR) &&
          !response.isCompleted) {
        response.complete(stanza);
      }
    });
    try {
      connection.writeStanza(iq);
      return await response.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () => null,
      );
    } finally {
      await subscription.cancel();
    }
  }

  void _handleLocationStanza(AbstractStanza stanza) {
    if (stanza is! MessageStanza || stanza.type == MessageStanzaType.GROUPCHAT)
      return;
    var changed = false;
    for (final event in parseLocationXmppEvents(stanza)) {
      if (_locationTracker.apply(event)) changed = true;
    }
    if (changed) notifyListeners();
  }

  @visibleForTesting
  void handleLocationStanzaForTesting(AbstractStanza stanza) =>
      _handleLocationStanza(stanza);

  @visibleForTesting
  void setLocationTransportForTesting(
    String selfBareJid,
    LocationPepSendIq sendIq,
  ) {
    _currentUserBareJid = selfBareJid;
    _status = XmppStatus.connected;
    _locationSendIqForTesting = sendIq;
  }

  // Learned set of `pubsub#*` config field `var` names each private PEP
  // node's own configuration form advertises, keyed by node name. Populated
  // from `#configuration` PEP events (see [_handlePepNodeConfigurationStanza])
  // so that [buildPrivatePepPublishOptions]/[buildPrivatePepConfigureIq] can
  // omit fields a node doesn't support at all (e.g. some servers never
  // expose `pubsub#send_last_published_item` for XEP-0490 MDS nodes), which
  // would otherwise loop forever on `precondition-not-met`. Absent entries
  // mean "not yet known", in which case callers include fields optimistically.
  final Map<String, Set<String>> _pepNodeConfigFields = {};

  // Tracks an in-flight `pubsub#owner` reconfigure IQ per private PEP node
  // (e.g. the XEP-0490 MDS node). Several publishes to the same node can be
  // kicked off concurrently (e.g. [_replayControlMessageOutbox] replaying one
  // pending "displayed" marker per chat after a reconnect); without this
  // guard every one of them would independently observe the same
  // `<precondition-not-met/>` error and send its own redundant reconfigure
  // IQ. Instead, the first caller performs the reconfigure and the rest
  // await the same [Future] before retrying their own publish.
  final Map<String, Future<void>> _pepNodeReconfigureInFlight = {};
  Connection? _connection;
  ChatManager? _chatManager;
  StreamSubscription<XmppConnectionState>? _connectionStateSubscription;
  StreamSubscription<List<Buddy>>? _rosterSubscription;
  StreamSubscription<List<Chat>>? _chatListSubscription;
  StreamSubscription<PresenceData>? _presenceSubscription;
  StreamSubscription<PresenceErrorEvent>? _presenceErrorSubscription;
  StreamSubscription<Nonza>? _smNonzaSubscription;
  StreamSubscription<AbstractStanza?>? _pingSubscription;
  StreamSubscription<KeepaliveState>? _keepaliveStateSubscription;
  StreamSubscription<KeepaliveFailure>? _keepaliveFailureSubscription;
  StreamSubscription<ReconnectionState>? _reconnectStateSubscription;
  StreamSubscription<MessageStanza?>? _messageStanzaSubscription;
  StreamSubscription<AbstractStanza>? _smDeliveredSubscription;
  StreamSubscription<QuicWriteEvent>? _quicWriteSubscription;
  StreamSubscription<AbstractStanza?>? _pepSubscription;
  StreamSubscription<AbstractStanza?>? _mucPresenceSubscription;
  Timer? _csiIdleTimer;
  Timer? _mucSelfPingTimer;
  final Map<String, String> _pendingMucSelfPings = {};
  final Map<String, Timer> _mucSelfPingTimeouts = {};

  // ignore: unused_field
  // Hot-reload compatibility for pre-consolidation closures that still
  // reference this field name.
  final Map<String, DateTime> _pendingPings = {};
  String? _carbonsRequestId;

  // All adjustable keepalive/ping/reconnect/call timers live in a single
  // [KeepaliveTuning] instance so a settings control panel can read and
  // update every one of them consistently. See [keepaliveTuning] and
  // [applyKeepaliveTuning].
  KeepaliveTuning _keepaliveTuning = KeepaliveTuning.defaults;
  final Map<String, StreamSubscription<Message>> _chatMessageSubscriptions = {};
  final Map<String, StreamSubscription<ChatState?>> _chatStateSubscriptions =
      {};

  XmppStatus _status = XmppStatus.disconnected;
  String? _errorMessage;
  String? _currentUserBareJid;

  // A TLS certificate that failed standard CA validation (e.g. self-signed)
  // and is awaiting a trust decision from the user, or null when there is
  // none. Set from [XmppAccountSettings.onUntrustedCertificate] and cleared
  // once the user accepts or rejects it (or a new connection attempt
  // starts). See [pendingCertificate], [trustPendingCertificateAndRetry]
  // and [rejectPendingCertificate].
  PendingCertificateTrust? _pendingCertificate;
  XmppConnectionState? _lastConnectionState;
  bool _hasConnectedSession = false;
  bool _backgroundMode = false;
  bool _lowBandwidthMode = false;
  bool _networkOnline = true;

  // XEP-0357: disabled by default. Even once enabled, the default
  // [FirebasePushTokenProvider] below never touches the Firebase SDK
  // unless the discovered push component hands us its own public
  // Firebase project config over the wire (see `push_notifications.dart`),
  // so there is still no bundled push project and nothing is initialized
  // until a server actually offers credentials to register against.
  bool _pushNotificationsEnabled = false;
  PushTokenProvider _pushTokenProvider = FirebasePushTokenProvider();
  Timer? _connectivityDebounceTimer;
  final Map<String, List<ChatMessage>> _messages = {};
  final Map<String, List<ChatMessage>> _roomMessages = {};

  // Backward-paging cursor tracking the oldest MAM archive id observed for
  // a room, keyed by room bare JID, regardless of whether that archived
  // stanza produced a visible ChatMessage. Some archived stanzas (e.g.
  // XEP-0333 `<displayed/>` marker-only entries) carry no displayable
  // content and therefore never end up in `_roomMessages` - without this,
  // `_oldestRoomMamIdFor` could never see their id and `requestOlder` would
  // keep re-fetching the exact same page forever (see
  // `MucArchiveCursor`/`roomArchiveCursorStream`). Updated both from that
  // stream and from every real message added via `_addRoomMessage`.
  final Map<String, String> _oldestRoomMamIdCursor = {};
  final Map<String, DateTime> _oldestRoomMamTimestamp = {};

  // XEP-0491: live hosted WebXDC sessions keyed by widget thread id.
  final Map<String, WebxdcSession> _webxdcSessions = {};

  // XEP-0491: chat bare JID each open session belongs to.
  final Map<String, String> _webxdcSessionChatBareJids = {};

  // XEP-0491: whether each open session's chat is a MUC room.
  final Map<String, bool> _webxdcSessionIsRoom = {};

  // XEP-0491: subscriptions on session.updates (local mini-app → XMPP).
  final Map<String, StreamSubscription<WebxdcUpdate>> _webxdcUpdateSubs = {};

  // XEP-0491: cached .xdc zip bytes keyed by thread id (and also by oob URL).
  final Map<String, Uint8List> _webxdcBytesCache = {};

  // XEP-0491: serials delivered from peers so we do not re-publish them.
  final Map<String, Set<int>> _webxdcPeerSerials = {};

  // XEP-0491: in-memory, session-lifetime log of every update seen for a
  // thread (both incoming and our own outgoing ones), in arrival order.
  // Used to replay the widget's full update history when reopening a
  // session without restarting the app; unlike the single merged
  // "latest state" kept on the stored offer ChatMessage, this preserves
  // every intermediate step for widgets whose state depends on it (e.g.
  // a running tally of moves), not just the final snapshot. Not
  // persisted across restarts - after a restart, only the latest merged
  // state (from the stored ChatMessage) is available to replay.
  final Map<String, List<Map<String, Object?>>> _webxdcUpdateLog = {};
  static const int _webxdcUpdateLogCap = 500;
  final UnackedMessageRecovery _unackedMessageRecovery =
      UnackedMessageRecovery();
  final List<MessageStanza> _pendingMessages = [];
  final Set<String> _seededMessageJids = {};
  final Set<String> _seededRoomMessageJids = {};
  final List<ContactEntry> _contacts = [];
  final List<ContactEntry> _bookmarks = [];
  final Map<String, PendingRoomInvite> _pendingRoomInvites = {};
  final Map<String, RoomEntry> _rooms = {};
  final Map<String, Set<String>> _roomOccupants = {};
  final Map<String, String> _roomOccupantRealJids = {};

  // Keyed by room bare JID, then occupant nick: tracks the richer
  // role/affiliation/status details used by the room occupant list panel.
  final Map<String, Map<String, RoomOccupant>> _roomOccupantDetails = {};

  // XEP-0421: our own occupant-id in each occupant-id-capable room we've
  // joined, keyed by room bare jid.
  final Map<String, String> _roomSelfOccupantIds = {};
  final Map<String, MujiSessionState> _mujiSessions = {};
  final Map<String, StreamSubscription> _roomSubscriptions = {};
  final Map<String, PresenceData> _presenceByBareJid = {};
  final Map<String, PresenceData> _presenceByFullJid = {};
  final Map<String, DateTime> _lastSeenAt = {};
  final Set<String> _serverNotFound = {};
  final Map<String, ChatState?> _chatStates = {};
  final Map<String, String> _lastDisplayedMarkerIdByChat = {};
  String? _activeChatBareJid;
  final List<int> _quicRttHistory = [];
  final List<int> _quicLossHistory = [];
  final List<int> _quicSentHistory = [];
  final List<int> _quicOutstandingHistory = [];
  final List<int> _quicAcknowledgedHistory = [];
  final Map<int, int> _quicAcknowledgedByWrite = {};
  int _quicNewlyAcknowledgedBytes = 0;
  BigInt _lastQuicLostPackets = BigInt.zero;
  BigInt _lastQuicSentPackets = BigInt.zero;
  BigInt _lastQuicReceivedDatagrams = BigInt.zero;
  // Per-second bandwidth (bytes/sec), sampled regardless of transport
  // (QUIC, TCP, WebSocket or WebTransport). See _sampleBandwidth.
  final List<int> _bandwidthUpHistory = [];
  final List<int> _bandwidthDownHistory = [];
  BigInt _lastBandwidthBytesSent = BigInt.zero;
  BigInt _lastBandwidthBytesReceived = BigInt.zero;
  Timer? _quicStatsTimer;
  LivenessController? _livenessController;
  ConnectionHealth _connectionHealth = ConnectionHealth.healthy;
  final RecoveryWorkQueue _recoveryWork = RecoveryWorkQueue(maxConcurrent: 2);
  static const int _maxQuicHistory = 60;

  List<int> get quicRttHistory => _quicRttHistory;

  List<int> get quicLossHistory => _quicLossHistory;

  List<int> get quicOutstandingHistory => _quicOutstandingHistory;

  List<int> get quicAcknowledgedHistory => _quicAcknowledgedHistory;

  double? get quicLossPercentage =>
      packetLossPercentage(_quicLossHistory, _quicSentHistory);

  /// Upload bandwidth, in bytes/sec, sampled once per second over the past
  /// minute. Populated for every transport (QUIC, TCP, WebSocket and
  /// WebTransport).
  List<int> get bandwidthUpHistory => _bandwidthUpHistory;

  /// Download bandwidth, in bytes/sec, sampled once per second over the
  /// past minute. Populated for every transport (QUIC, TCP, WebSocket and
  /// WebTransport).
  List<int> get bandwidthDownHistory => _bandwidthDownHistory;

  /// Mean upload bandwidth in bytes/sec over the sampled window (up to the
  /// past minute), or `null` if nothing has been sampled yet.
  double? get bandwidthUpAverage => graphAverage(_bandwidthUpHistory);

  /// Mean download bandwidth in bytes/sec over the sampled window (up to
  /// the past minute), or `null` if nothing has been sampled yet.
  double? get bandwidthDownAverage => graphAverage(_bandwidthDownHistory);

  ConnectionHealth get connectionHealth => _connectionHealth;

  bool get isDegraded => _connectionHealth == ConnectionHealth.degraded;

  void Function(String bareJid, ChatMessage message)? _incomingMessageHandler;
  void Function(String roomJid, ChatMessage message)?
  _incomingRoomMessageHandler;
  void Function(CallSession session)? _incomingCallHandler;
  void Function(CallSession session)? _callSessionEndedHandler;
  void Function(List<ContactEntry> roster)? _rosterPersistor;
  void Function(List<ContactEntry> bookmarks)? _bookmarkPersistor;
  void Function(String bareJid, List<ChatMessage> messages)? _messagePersistor;
  void Function(String roomJid, List<ChatMessage> messages)?
  _roomMessagePersistor;
  PresenceData _selfPresence = PresenceData(
    PresenceShowElement.CHAT,
    'Online',
    null,
  );
  Duration? _lastPingLatency;
  DateTime? _lastPingAt;
  bool _carbonsEnabled = false;
  static const String _capsNode = 'https://wimsy.im/caps';
  static const String _capsHash = 'sha-1';
  static const String _replyNamespace = 'urn:xmpp:reply:0';
  static const String _fallbackNamespace = 'urn:xmpp:fallback:0';
  static const String _retractNamespace = 'urn:xmpp:message-retract:1';
  static const String _jingleNamespace = 'urn:xmpp:jingle:1';
  static const String _jingleRtpNamespace = 'urn:xmpp:jingle:apps:rtp:1';
  static const String _jingleGroupingNamespace =
      'urn:xmpp:jingle:apps:grouping:0';
  static const String _jingleGroupingBundle = 'BUNDLE';
  String? _capsVer;
  bool _csiInactive = false;
  CsiOverrideMode _csiOverrideMode = CsiOverrideMode.auto;
  final MamCursorStore _mamCursorStore = MamCursorStore();
  final Map<String, Timer> _mamCatchUpTimers = {};
  // Snapshot of a room's latest known mam-id taken immediately before
  // sending the join stanza (see joinRoom). Consumed once by the first
  // post-join catch-up request so the cursor can't be shifted forward by
  // live messages received while the join is still in flight.
  final Map<String, String> _roomJoinMamCursor = {};
  // Per-scope (see _mamScopeKey) latest confirmed mam-id, persisted to disk
  // so a disconnect or crash mid-catch-up resumes from exactly where the
  // previous session left off instead of relying solely on whatever got
  // merged into the in-memory/persisted message cache before the crash.
  // Only ids that arrived via an actual MAM result are trusted here until
  // catch-up for that scope completes; see _bumpScopeLastMamId.
  final Map<String, String> _scopeLastMamId = {};
  // Scopes for which MAM catch-up last completed, persisted alongside
  // _scopeLastMamId so a restart knows whether the id above was advanced
  // only by confirmed MAM results (not yet complete) or may also include
  // trusted live ids (complete).
  final Set<String> _scopeCatchUpComplete = {};
  DateTime? _lastGlobalMamSyncAt;
  StorageService? _storage;

  // XEP-0258: the security policies (SPIFs) known to this session, fetched
  // from the server's `urn:xmpp:sec-label:policy:0` IQHandler and/or seeded
  // from disk. Registering a policy here (via `Site.load`) is what lets
  // `MessageStanzaParser.extractSecurityLabel` resolve a message's
  // `<label/>` into an actual display marking instead of falling back to
  // the server-supplied `<displaymarking/>`.
  final spiffing.Site _securityLabelSite = spiffing.Site();

  // XEP-0258 (policy extension): the SPIFs known to be loaded on the
  // server, in server-defined (primary policy first) order. Populated by
  // `_refreshSecurityLabelPolicies`. `Site` has no way to enumerate the
  // policies registered with it, so this is kept alongside it.
  List<SecurityLabelPolicyRef> _securityLabelPolicyRefs = [];

  // XEP-0258 (catalog extension): the security labels the user is allowed
  // to attach to an outgoing message, fetched once per session (without a
  // `to=` recipient, so not filtered by peer clearance - see
  // `security_label_catalog.dart`) and/or seeded from disk.
  List<SecurityLabelCatalogEntry> _securityLabelCatalog = [];

  // XEP-0258: a label staged by the user to be attached to their next
  // outgoing message in a given chat (keyed by the chat's bare JID - works
  // for both 1:1 chats and MUC rooms). Labels are per-outgoing-message,
  // not sticky: the entry is cleared once the message carrying it is sent,
  // and the user must re-pick a label for their next message.
  final Map<String, ({XmppElement element, SecurityLabelInfo info})>
  _pendingSecurityLabel = {};
  String? _rosterVersion;
  final Map<String, String> _displayedStanzaIdByChat = {};
  final Map<String, DateTime> _displayedAtByChat = {};

  // R1.3: pending displayed-sync markers we received from MDS but could
  // not yet match to any locally cached message. Resolved as messages
  // with the matching stanza-id are appended (live or via MAM). Persisted
  // through `StorageService.storeDisplayedSyncPending` so the resolution
  // survives restarts.
  final Map<String, String> _displayedSyncPending = {};

  // R2.1: globally newest MAM id ingested from the account (DM) archive.
  // Persisted via `StorageService.storeLastMamIdSeen` so future sessions
  // can issue a single unified catch-up query (`afterId=` this anchor)
  // instead of fanning out per-chat. The unified-query wiring is a
  // follow-up; this commit lays the persistence foundation.
  String? _lastMamIdSeen;
  final Map<String, DateTime> _roomLastTrafficAt = {};
  final Map<String, DateTime> _roomLastPingAt = {};
  final Map<String, DateTime> _roomHistoryCutoffAt = {};
  final Set<String> _mucDefaultConfigSent = {};
  PepManager? _pepManager;
  PepCapsManager? _pepCapsManager;
  EncryptionManager? _encryptionManager;
  BookmarksManager? _bookmarksManager;
  PrivacyListsManager? _privacyListsManager;
  JingleManager? _jingleManager;
  IbbManager? _ibbManager;
  String? _httpUploadServiceJid;
  bool _pepVcardConversionSupported = false;
  String _lastSelfAvatarHash = '';
  bool _blockingSupported = false;
  bool _blockingHandlerRegistered = false;
  final Set<String> _blockedJids = {};
  static const String _blockListName = 'wimsy-blocked';
  MucManager? _mucManager;
  final Map<String, Uint8List> _vcardAvatarBytes = {};
  final Map<String, String> _vcardAvatarState = {};
  final Map<String, String> _vcardDisplayNames = {};
  final Set<String> _vcardRequests = {};
  final Set<String> _vcardUnavailable = {};
  static const _vcardNoAvatar = vcardNoAvatarSentinel;
  String _selfVcardPhotoHash = '';
  bool _selfVcardPhotoKnown = false;
  final Map<String, _FileTransferSession> _fileTransfers = {};
  final Map<String, CallSession> _callSessions = {};
  final Map<String, DateTime> _callStartedAtBySid = {};
  final Map<String, String> _callSessionByPeerKey = {};
  final Map<String, Map<String, JingleRtpDescription>>
  _callLocalDescriptionsBySid = {};
  final Map<String, Map<String, JingleRtpDescription>>
  _callRemoteDescriptionsBySid = {};
  final WebRtcMediaSession _mediaSession = WebRtcMediaSession();
  final Map<String, RTCPeerConnection> _callPeerConnections = {};
  final Map<String, CallMediaKind> _callMediaKindBySid = {};
  final Map<String, MediaStream> _callLocalStreamBySid = {};
  final Map<String, MediaStream> _callLocalPreviewStreamBySid = {};
  final Map<String, MediaStream> _callRemoteStreamBySid = {};
  final Map<String, MediaStreamHandle> _replacementVideoCaptureBySid = {};
  final Map<String, Map<String, JingleIceTransport>> _callLocalTransportsBySid =
      {};
  final Map<String, Map<String, JingleIceTransport>>
  _callRemoteTransportsBySid = {};
  final Map<String, List<String>> _callContentNamesBySid = {};
  final Map<String, bool> _callLocalBundleBySid = {};
  final Map<String, bool> _callRemoteBundleBySid = {};
  final Map<String, String> _callBundleTransportNameBySid = {};
  final Map<String, List<String>> _callRemoteBundleGroupOrderBySid = {};
  final Map<String, bool> _callMutedBySid = {};
  final Map<String, bool> _callVideoEnabledBySid = {};
  final Map<String, bool> _callRemoteVideoEnabledBySid = {};
  final Map<String, bool> _callRemoteAllowsVideoBySid = {};
  final Map<String, int> _callLocalVideoRevisionBySid = {};
  final Map<String, bool> _callLocalSpeakingBySid = {};
  final Map<String, bool> _callRemoteSpeakingBySid = {};
  final Set<String> _callAcceptedBySid = {};
  final Set<String> _callAcceptingBySid = {};
  // Tracks audio-only calls that are mid-upgrade to video (a Jingle
  // content-add for the video section was sent and we're waiting for the
  // remote's content-accept/content-reject), and the pending completers used
  // to resolve upgradeCallToVideo() once that response arrives.
  final Set<String> _callVideoUpgradePendingBySid = {};
  final Map<String, Completer<JingleSessionEvent?>>
  _pendingContentAddCompleters = {};
  final Set<String> _callLoggedIceQueueBySid = {};
  final Map<String, String> _callSelectedCandidateSummaryBySid = {};
  final Map<String, String> _callCandidatePairSummaryBySid = {};
  // Last known state per individual candidate-pair report id, keyed by call
  // sid, so we can log precisely which pair transitioned and to what state
  // (e.g. a single pair stuck at "in-progress" forever, or one that flips to
  // "failed" while others stay "frozen"), rather than only aggregate counts.
  final Map<String, Map<String, String>> _callCandidatePairStatesBySid = {};
  // Remote ICE candidates received before the remote SDP has been applied
  // to the peer connection, keyed by call sid. Applying addCandidate() too
  // early can race with setRemoteDescription() on some WebRTC backends, so
  // these are queued and flushed once the remote description is set.
  final Set<String> _callRemoteDescriptionSetBySid = {};
  final Map<String, List<RTCIceCandidate>> _pendingRemoteCandidatesBySid = {};
  final Map<String, String> _callPeerFullJidBySid = {};
  ISentrySpan? _connectTransaction;
  ISentrySpan? _connectAwaitSpan;
  ISentrySpan? _rosterSpan;
  ISentrySpan? _bookmarksSpan;
  ISentrySpan? _mamSyncTransaction;
  final Map<String, ISentrySpan> _mucJoinTransactions = {};
  final Map<String, ISentrySpan> _jingleSetupTransactions = {};
  final Map<String, ISentrySpan> _fileTransferTransactions = {};
  final Map<String, String> _fileTransferStateBySid = {};
  final Set<String> _pendingRecentReactionRequests = {};
  final List<String> _recentReactionEmojis = [];
  final Map<String, Timer> _callTimeoutTimers = {};
  final Map<String, Timer> _callStatsTimers = {};
  final Map<String, CallQualitySample> _callQualityBySid = {};
  // Full human-readable WebRTC/ICE diagnostics text per call sid, refreshed
  // each stats interval; backs the in-app call diagnostics overlay.
  final Map<String, String> _callDiagnosticsTextBySid = {};
  final Map<String, _CallStatsTracker> _callStatsBySid = {};
  final CallQualityController _callQualityController =
      const CallQualityController();
  final Map<String, Jid> _jmiProceedTargetBySid = {};
  final Set<String> _jmiIncomingPending = {};
  final Set<String> _jmiAutoAcceptBySid = {};
  final Map<String, Set<String>> _jmiProposedMediaBySid = {};
  final Map<String, List<RTCIceCandidate>> _pendingIceCandidatesBySid = {};
  final Map<String, String> _jingleInitiatedTargets = {};
  List<Map<String, dynamic>> _iceServers = const [];
  bool _speakerphoneOn = false;
  String? _preferredAudioInputId;
  String? _preferredVideoInputId;
  StreamSubscription<JingleSessionEvent>? _jingleSubscription;
  StreamSubscription<IbbOpen>? _ibbOpenSubscription;
  StreamSubscription<IbbData>? _ibbDataSubscription;
  StreamSubscription<IbbClose>? _ibbCloseSubscription;

  // Retry timer: when an initial connection attempt fails entirely, we wait
  // [KeepaliveTuning.connectRetryDelay] before automatically retrying with
  // the same args.
  Timer? _connectRetryTimer;
  _ConnectArgs? _lastConnectArgs;

  static const int _ibbDefaultBlockSize = 4096;
  static const String _fileTransferStateOffered = 'offered';
  static const String _fileTransferStateAccepted = 'accepted';
  static const String _fileTransferStateInProgress = 'in_progress';
  static const String _fileTransferStateCompleted = 'completed';
  static const String _fileTransferStateFailed = 'failed';
  static const String _fileTransferStateDeclined = 'declined';
  static const String _recentReactionsNode =
      'https://cridland.io/wimsy/reactions/recent/0';
  static const int _maxRecentReactionEmojis = 10;

  XmppStatus get status => _status;

  String? get errorMessage => _errorMessage;

  String? get currentUserBareJid => _currentUserBareJid;

  /// A TLS certificate awaiting a trust decision from the user, or null.
  /// The login UI should show its details (subject, issuer, fingerprint)
  /// and call [trustPendingCertificateAndRetry] or [rejectPendingCertificate].
  PendingCertificateTrust? get pendingCertificate => _pendingCertificate;

  /// Password used by the active session, exposed for the explicit web-to-APK
  /// test-account export flow. It is never persisted by this getter.
  String get activeLoginPassword => _lastConnectArgs?.password ?? '';

  /// The explicitly configured profile name, without the JID fallback used by
  /// contact labels.
  String get activeProfileDisplayName {
    final jid = _currentUserBareJid;
    return jid == null ? '' : (_vcardDisplayNames[_bareJid(jid)] ?? '').trim();
  }

  List<String> get recentReactionEmojis =>
      List.unmodifiable(_recentReactionEmojis);

  XmppConnectionState? get lastConnectionState => _lastConnectionState;

  bool get hasConnectedSession => _hasConnectedSession;

  /// Room invitations awaiting accept/decline. Never persisted.
  List<PendingRoomInvite> get pendingRoomInvites =>
      List.unmodifiable(_pendingRoomInvites.values);

  List<ContactEntry> get contacts {
    final combined = <ContactEntry>[
      ..._bookmarks,
      ..._contacts.where((entry) => !_isGhostInviteOnlyContact(entry)),
    ];
    combined.sort(_contactSort);
    return List.unmodifiable(combined);
  }

  /// A room invitation (mediated or direct) is "resolved" once its room has
  /// since actually been joined: the invite card it would otherwise show
  /// forever (there's no expiry tracked for [_pendingRoomInvites], which is
  /// in-memory only) no longer serves any purpose, since joining again is a
  /// no-op and the real room chat already exists separately. A bookmark
  /// alone isn't enough proof of acceptance (e.g. autojoin may have failed,
  /// or the room was bookmarked on another device) - see [_isJoinedRoom].
  bool _isResolvedInvite(ChatMessage message) {
    final roomJid = message.inviteRoomJid;
    if (roomJid == null || roomJid.isEmpty) {
      return false;
    }
    return _isJoinedRoom(_bareJid(roomJid));
  }

  /// Whether [message] has any content worth rendering: either a resolved
  /// invite always has nothing left to show (see [_isResolvedInvite]), or -
  /// independently of invite status - a message with no body, attachment,
  /// invite card, call card, webxdc widget or inline location is a
  /// placeholder with nothing to display at all. The latter mainly catches
  /// historical mediated-invite messages recorded before [_addMessage]
  /// correctly threaded `inviteRoomJid` through to brand-new messages (see
  /// its "new message" construction below): those were persisted with an
  /// empty body and no invite metadata, rendering as a bare empty bubble.
  bool _isDisplayableMessage(ChatMessage message) {
    if (_isResolvedInvite(message)) {
      return false;
    }
    return message.body.isNotEmpty ||
        message.retracted ||
        (message.oobUrl?.isNotEmpty ?? false) ||
        (message.inviteRoomJid?.isNotEmpty ?? false) ||
        (message.fileTransferId?.isNotEmpty ?? false) ||
        message.isWebxdcWidget ||
        (message.webxdcThreadId?.isNotEmpty ?? false) ||
        message.callSid != null ||
        message.location != null;
  }

  /// Public wrapper around [_isDisplayableMessage] for callers outside this
  /// class (e.g. notification dispatch in `main.dart`) that need to know
  /// whether a message has any content worth surfacing to the user - either
  /// in the chat UI or as a push notification. See [_isDisplayableMessage]
  /// and [_isResolvedInvite] for what "no content" covers.
  bool isDisplayableMessage(ChatMessage message) => _isDisplayableMessage(message);

  /// True for a non-roster contact (i.e. one that only exists because
  /// [_ensureContact] was called for a received message, not because it's a
  /// real roster entry) whose only stored messages are resolved room
  /// invites (see [_isResolvedInvite]). Once those are filtered out of
  /// [messagesFor], such a contact is left with an empty chat that serves
  /// no purpose - e.g. a long-since-accepted mediated MUC invitation whose
  /// inviter was never otherwise messaged - so it's hidden from the chat
  /// list entirely. Contacts that have any other content, or that are real
  /// roster entries, or that never had any messages (e.g. freshly added via
  /// "New Chat"), are left untouched.
  bool _isGhostInviteOnlyContact(ContactEntry contact) {
    if (contact.subscriptionType != null) {
      return false;
    }
    final raw = _messages[contact.jid];
    if (raw == null || raw.isEmpty) {
      return false;
    }
    return raw.every((m) => !_isDisplayableMessage(m));
  }

  String? get activeChatBareJid => _activeChatBareJid;

  String reactionSenderForChat(String bareJid, {required bool isRoom}) {
    final normalized = _bareJid(bareJid);
    return isRoom ? _roomNickFor(normalized) : (_currentUserBareJid ?? '');
  }

  RoomEntry? roomFor(String bareJid) => _rooms[_bareJid(bareJid)];

  String? roomOccupantRealJid(String roomJid, String nick) {
    return _roomOccupantRealJids['${_bareJid(roomJid)}/$nick'];
  }

  /// Our own MUC affiliation (e.g. `owner`, `admin`, `member`, `none`) in
  /// [roomJid], as last reported by the room's presence stanzas (XEP-0045
  /// §9), or `null` if unknown (e.g. we haven't joined, or no occupant
  /// details have been received yet).
  ///
  /// Used to gate room-administration UI (e.g. the "Configure room" button)
  /// since only owners (and, on some servers, admins) are allowed to
  /// configure a room via `muc#owner` (XEP-0045 §10.2).
  String? ownRoomAffiliation(String roomJid) {
    final normalized = _bareJid(roomJid);
    final nick = _roomNickFor(normalized).trim();
    if (nick.isEmpty) {
      return null;
    }
    final details = _roomOccupantDetails[normalized];
    return details?[nick]?.affiliation;
  }

  /// The MUC role (e.g. `moderator`, `participant`, `visitor`) last reported
  /// for the occupant with the given [nick] in [roomJid], or `null` if
  /// unknown (e.g. no presence has been received for that occupant yet).
  ///
  /// Used to show a "moderator" chip next to the sender's name in rendered
  /// messages, mirroring the chip already shown in the occupant list.
  String? roomOccupantRole(String roomJid, String nick) {
    final details = _roomOccupantDetails[_bareJid(roomJid)];
    return details?[nick]?.role;
  }

  /// Our own MUC role (e.g. `moderator`, `participant`, `visitor`) in
  /// [roomJid], as last reported by the room's presence stanzas (XEP-0045
  /// §9), or `null` if unknown.
  ///
  /// Used to gate the XEP-0425 "Moderate" action-card item, which (unlike
  /// retraction/affiliation changes) is only permitted for occupants
  /// holding the `moderator` role.
  String? ownRoomRole(String roomJid) {
    final normalized = _bareJid(roomJid);
    final nick = _roomNickFor(normalized).trim();
    if (nick.isEmpty) {
      return null;
    }
    return roomOccupantRole(normalized, nick);
  }

  /// Returns the current occupants of [roomJid], sorted by affiliation
  /// (owners, then admins, then members, then others, then outcasts) and
  /// alphabetically by nick within each group. Used by the room occupant
  /// list panel opened from the "N online" chat header banner.
  List<RoomOccupant> roomOccupantsFor(String roomJid) {
    final details = _roomOccupantDetails[_bareJid(roomJid)];
    if (details == null || details.isEmpty) {
      return const [];
    }
    final occupants = details.values.toList();
    occupants.sort((a, b) {
      final rankCompare = roomOccupantAffiliationRank(
        a.affiliation,
      ).compareTo(roomOccupantAffiliationRank(b.affiliation));
      if (rankCompare != 0) {
        return rankCompare;
      }
      return a.nick.toLowerCase().compareTo(b.nick.toLowerCase());
    });
    return occupants;
  }

  Duration? get lastPingLatency => _lastPingLatency;

  DateTime? get lastPingAt => _lastPingAt;

  bool get carbonsEnabled => _carbonsEnabled;

  bool isBlocked(String bareJid) => _blockedJids.contains(_bareJid(bareJid));

  CallSession? callSessionFor(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return null;
    }
    return _callSessions[key];
  }

  /// The first incoming call that is still ringing (awaiting accept/decline),
  /// if any. Used to surface a global "incoming call" banner across the app
  /// when that call doesn't belong to the chat the user currently has open
  /// (see [callSessionFor], which only returns a session for a specific
  /// chat).
  CallSession? get ringingIncomingCall {
    for (final session in _callSessions.values) {
      if (session.direction == CallDirection.incoming &&
          session.state == CallState.ringing) {
        return session;
      }
    }
    return null;
  }

  bool get hasOngoingCall => _callSessions.values.any(
    (session) =>
        session.state == CallState.ringing || session.state == CallState.active,
  );

  MediaStream? callLocalStreamFor(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return null;
    }
    return _callLocalPreviewStreamBySid[key] ?? _callLocalStreamBySid[key];
  }

  MediaStream? callRemoteStreamFor(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return null;
    }
    return _callRemoteStreamBySid[key];
  }

  CallQualitySample? callQualityFor(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return null;
    }
    return _callQualityBySid[key];
  }

  /// A full, human-readable snapshot of the current call's WebRTC/ICE
  /// diagnostics for [bareJid] (candidate types including whether TURN/relay
  /// is in use, candidate-pair states, bitrates, loss, jitter, RTT, etc.),
  /// refreshed every stats interval (see [_collectCallStats]). Intended for
  /// a debugging overlay; returns `null` if there's no active call or no
  /// stats have been collected yet.
  String? callDiagnosticsFor(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return null;
    }
    return _callDiagnosticsTextBySid[key];
  }

  bool isCallMuted(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return false;
    }
    return _callMutedBySid[key] ?? false;
  }

  bool isCallVideoEnabled(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return true;
    }
    return _callVideoEnabledBySid[key] ?? true;
  }

  bool isCallRemoteVideoEnabled(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return true;
    }
    return _callRemoteVideoEnabledBySid[key] ?? true;
  }

  /// Whether the call with [bareJid] currently has video actually flowing in
  /// at least one direction. A call negotiated with video (`session.video`)
  /// can still end up effectively audio-only once both sides' video has been
  /// switched off (we stopped sending our own video *and* asked the remote
  /// end to stop sending theirs, e.g. to save bandwidth). In that case the UX
  /// should look like a plain audio call, even though the video `m=` section
  /// is still negotiated under the hood so either side can resume video
  /// later without renegotiating from scratch.
  bool isCallEffectivelyVideo(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    final session = key == null ? null : _callSessions[key];
    if (key == null || session == null || !session.video) {
      return false;
    }
    final sendingVideo =
        (_callVideoEnabledBySid[key] ?? true) &&
        (_callRemoteAllowsVideoBySid[key] ?? true);
    final receivingVideo = _callRemoteVideoEnabledBySid[key] ?? true;
    return sendingVideo || receivingVideo;
  }

  int callLocalVideoRevisionFor(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    return key == null ? 0 : (_callLocalVideoRevisionBySid[key] ?? 0);
  }

  bool isCallLocalSpeaking(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return false;
    }
    return _callLocalSpeakingBySid[key] ?? false;
  }

  bool isCallRemoteSpeaking(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return false;
    }
    return _callRemoteSpeakingBySid[key] ?? false;
  }

  bool isCallRemoteAudioDisrupted(String bareJid) {
    final sample = callQualityFor(bareJid);
    return (sample?.packetLoss ?? 0) >= 0.08 || (sample?.rttMs ?? 0) >= 400;
  }

  bool get isSpeakerphoneOn => _speakerphoneOn;

  MujiSessionState? mujiSessionFor(String roomJid) {
    return _mujiSessions[_bareJid(roomJid)];
  }

  Future<List<MediaDeviceInfo>> listAudioOutputs() async {
    return Helper.audiooutputs;
  }

  Future<List<MediaDeviceInfo>> listAudioInputs() async {
    final devices = await navigator.mediaDevices.enumerateDevices();
    return devices
        .where(
          (device) => device.kind == 'audioinput' || device.kind == 'audio',
        )
        .toList();
  }

  Future<List<MediaDeviceInfo>> listVideoInputs() async {
    final devices = await navigator.mediaDevices.enumerateDevices();
    final videoDevices = devices.where(
      (device) => device.kind == 'videoinput' || device.kind == 'video',
    );
    // Some platforms/backends (observed on Linux with IR-capable webcams)
    // report the exact same deviceId twice in enumerateDevices(). Keeping
    // duplicates around makes the camera picker show the same entry twice
    // and makes both appear "selected" at once, so collapse them here.
    final seenDeviceIds = <String>{};
    final deduped = <MediaDeviceInfo>[];
    for (final device in videoDevices) {
      if (seenDeviceIds.add(device.deviceId)) {
        deduped.add(device);
      }
    }
    return deduped;
  }

  Future<void> selectAudioOutput(String deviceId) async {
    if (deviceId.isEmpty) {
      return;
    }
    await Helper.selectAudioOutput(deviceId);
  }

  void selectAudioInput(String deviceId) {
    final trimmed = deviceId.trim();
    _preferredAudioInputId = trimmed.isEmpty ? null : trimmed;
  }

  Future<bool> selectVideoInput(String deviceId) async {
    final trimmed = deviceId.trim();
    _preferredVideoInputId = trimmed.isEmpty ? null : trimmed;
    final activeVideoSessions = _callSessions.values.where(
      (session) => session.video && session.state == CallState.active,
    );
    if (activeVideoSessions.isEmpty) {
      return true;
    }
    try {
      for (final session in activeVideoSessions) {
        await _replaceCallVideoInput(session.sid);
      }
      return true;
    } catch (error) {
      Log.w('XmppService', 'Unable to change camera during call: $error');
      return false;
    }
  }

  Future<void> _replaceCallVideoInput(String sid) async {
    final pc = _callPeerConnections[sid];
    final localStream = _callLocalStreamBySid[sid];
    if (pc == null || localStream == null) {
      return;
    }
    final capture = await _mediaSession.createAdditionalStream(
      audio: false,
      video: true,
      videoDeviceId: _preferredVideoInputId,
    );
    if (capture is! WebRtcMediaStreamHandle ||
        capture.stream.getVideoTracks().isEmpty) {
      await capture.dispose();
      throw StateError('Selected camera produced no video track.');
    }
    final newTrack = capture.stream.getVideoTracks().first;
    final senders = await pc.getSenders();
    final videoSender = senders
        .where((sender) => sender.track?.kind == 'video')
        .firstOrNull;
    if (videoSender == null) {
      await capture.dispose();
      throw StateError('Active call has no video sender.');
    }
    newTrack.enabled =
        (_callVideoEnabledBySid[sid] ?? true) &&
        (_callRemoteAllowsVideoBySid[sid] ?? true);
    await videoSender.replaceTrack(newTrack);
    final oldTracks = localStream.getVideoTracks().toList(growable: false);
    for (final oldTrack in oldTracks) {
      await localStream.removeTrack(oldTrack);
      await oldTrack.stop();
    }
    // Render the stream that owns the replacement track. Re-parenting it into
    // the original stream works on Android but can leave Linux video textures
    // permanently black after a camera switch.
    _callLocalPreviewStreamBySid[sid] = capture.stream;
    _callLocalVideoRevisionBySid[sid] =
        (_callLocalVideoRevisionBySid[sid] ?? 0) + 1;
    final previousCapture = _replacementVideoCaptureBySid[sid];
    _replacementVideoCaptureBySid[sid] = capture;
    if (previousCapture != null) {
      await previousCapture.dispose();
    }
    notifyListeners();
  }

  String? get preferredAudioInputId => _preferredAudioInputId;

  String? get preferredVideoInputId => _preferredVideoInputId;

  /// Warms up the camera/microphone capture pipeline once per app session
  /// so the first real call doesn't pay the (platform-dependent) cost of
  /// the device's first-ever open. Runs in the background right after we
  /// reach a fresh `Ready` session; it's a no-op if a call is already using
  /// the camera/mic or if it already ran this session (see
  /// [WebRtcMediaSession.warmUp]), and any failure (e.g. permissions not
  /// yet granted) is swallowed so it can never affect connection or call
  /// setup.
  Future<void> _warmUpMediaSession() async {
    try {
      await _mediaSession.warmUp(
        audio: true,
        video: true,
        audioDeviceId: _preferredAudioInputId,
        videoDeviceId: _preferredVideoInputId,
      );
    } catch (error) {
      Log.w('XmppService', 'Media session warm-up failed: $error');
    }
  }

  Future<void> toggleSpeakerphone() async {
    _speakerphoneOn = !_speakerphoneOn;
    await Helper.setSpeakerphoneOn(_speakerphoneOn);
    notifyListeners();
  }

  void attachStorage(StorageService storage) {
    _storage = storage;
    _seedVcardAvatars(storage.loadVcardAvatars());
    _seedVcardAvatarState(storage.loadVcardAvatarState());
    _seedSecurityLabelPolicies(storage.loadSecurityLabelPolicies());
    _seedSecurityLabelCatalog(storage.loadSecurityLabelCatalog());
    _rosterVersion = storage.loadRosterVersion();
    _displayedStanzaIdByChat
      ..clear()
      ..addAll(storage.loadDisplayedSync());
    // Seed the persisted displayed-at timestamps so that on a sync miss
    // (the stanzaId's message was evicted from the cache) we can still
    // set _displayedAtByChat correctly without treating all messages as new.
    _displayedAtByChat
      ..clear()
      ..addAll(storage.loadDisplayedSyncTimestamps());
    debugPrint(
      'DisplayedSync[seed]: loaded ${_displayedStanzaIdByChat.length} stanzaIds, '
      '${_displayedAtByChat.length} timestamps from disk. '
      'stanzaIds=${_displayedStanzaIdByChat.keys.toList()} '
      'timestamps=${_displayedAtByChat.map((k, v) => MapEntry(k, v.toIso8601String()))}',
    );
    // R1.3: seed pending displayed-sync markers from disk so we can keep
    // trying to resolve them as messages arrive in this session.
    _displayedSyncPending
      ..clear()
      ..addAll(storage.loadDisplayedSyncPending());
    _controlMessageOutbox.restore(storage.loadControlMessageOutbox());
    // R2.1: seed the globally-newest MAM id anchor.
    _lastMamIdSeen = storage.loadLastMamIdSeen();
    // Seed the per-scope MAM cursor state so catch-up can resume from
    // exactly where the previous session left off after a disconnect or
    // crash (see _bumpScopeLastMamId).
    _scopeLastMamId
      ..clear()
      ..addAll(storage.loadMamLastIds());
    _scopeCatchUpComplete
      ..clear()
      ..addAll(storage.loadMamCatchUpCompleteScopes());
  }

  /// R2.1: returns the globally newest account-archive MAM id we have
  /// ingested, persisted across restarts. May be null on a fresh install.
  String? get lastMamIdSeen => _lastMamIdSeen;

  /// R2.1: update the global MAM-id anchor. We compare lexicographically
  /// because XEP-0359 stanza ids are unique, server-assigned strings; the
  /// MAM ids we get from a single archive are typically allocated in
  /// monotonic order, so a string-greater-than comparison is good enough
  /// to discard out-of-order updates without spurious disk writes.
  void _bumpLastMamIdSeen(String? mamId) {
    if (mamId == null || mamId.isEmpty) {
      return;
    }
    final current = _lastMamIdSeen;
    if (current != null && current.compareTo(mamId) >= 0) {
      return;
    }
    _lastMamIdSeen = mamId;
    _storage?.storeLastMamIdSeen(mamId);
  }

  List<ChatMessage> messagesFor(String bareJid) {
    final raw = _messages[bareJid] ?? const [];
    return List.unmodifiable(raw.where(_isDisplayableMessage));
  }

  List<ChatMessage> roomMessagesFor(String roomJid) {
    return List.unmodifiable(_roomMessages[_bareJid(roomJid)] ?? const []);
  }

  DateTime? displayedAtFor(String bareJid) {
    return _displayedAtByChat[_bareJid(bareJid)];
  }

  bool isMamCatchUpCompleteFor(String bareJid) {
    final normalized = _bareJid(bareJid);
    final isRoom =
        _roomMessages.containsKey(normalized) || isBookmark(normalized);
    return _isMamCatchUpComplete(normalized, isRoom: isRoom);
  }

  bool isMessageUnseen(String bareJid, ChatMessage message) {
    if (message.outgoing) {
      debugPrint(
        'NewMsg isMessageUnseen: chat=$bareJid messageId=${message.messageId} '
        '→ false (outgoing)',
      );
      return false;
    }
    // Primary check: per-message readByMe flag (set when user opens the chat).
    if (message.readByMe) {
      debugPrint(
        'NewMsg isMessageUnseen: chat=$bareJid messageId=${message.messageId} '
        '→ false (readByMe=true)',
      );
      return false;
    }
    // Fallback: timestamp-based check using the displayed-sync cutoff, used
    // for messages loaded from the archive before readByMe was persisted.
    final normalized = _bareJid(bareJid);
    final displayedAt = _displayedAtByChat[normalized];
    if (displayedAt == null) {
      debugPrint(
        'NewMsg isMessageUnseen: chat=$normalized messageId=${message.messageId} '
        'timestamp=${message.timestamp} displayedAt=null → true (no displayedAt)',
      );
      return true;
    }
    final result = message.timestamp.isAfter(displayedAt);
    debugPrint(
      'NewMsg isMessageUnseen: chat=$normalized messageId=${message.messageId} '
      'timestamp=${message.timestamp} displayedAt=$displayedAt → $result',
    );
    return result;
  }

  /// Marks all incoming messages in [bareJid]'s chat as read by the local
  /// user (sets [ChatMessage.readByMe] = true) and persists the updated list.
  /// Called whenever the user opens or views a chat.
  void markMessagesRead(String bareJid) {
    final normalized = _bareJid(bareJid);
    final isRoom = isBookmark(normalized);
    final list = isRoom ? _roomMessages[normalized] : _messages[normalized];
    if (list == null || list.isEmpty) {
      return;
    }
    var changed = false;
    for (var i = 0; i < list.length; i++) {
      final msg = list[i];
      if (!msg.outgoing && !msg.readByMe) {
        list[i] = msg.copyWith(readByMe: true);
        changed = true;
      }
    }
    if (changed) {
      if (isRoom) {
        _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
      } else {
        _messagePersistor?.call(normalized, List.unmodifiable(list));
      }
    }
  }

  String displayNameFor(String bareJid) {
    final normalized = _bareJid(bareJid);
    final contact = _findContact(normalized);
    if (contact != null) {
      return contact.displayName;
    }
    final vcardName = _vcardDisplayNames[normalized]?.trim();
    if (vcardName != null && vcardName.isNotEmpty) {
      return vcardName;
    }
    return normalized;
  }

  /// The nickname used for a new room when the user does not specify one.
  String get defaultRoomNick {
    final accountJid = _currentUserBareJid ?? '';
    return defaultRoomNickname(
      accountJid: accountJid,
      profileDisplayName: _vcardDisplayNames[accountJid],
    );
  }

  bool isBookmark(String bareJid) {
    final normalized = _bareJid(bareJid);
    return _bookmarks.any((entry) => entry.jid == normalized);
  }

  bool isServerNotFound(String bareJid) {
    return _serverNotFound.contains(_bareJid(bareJid));
  }

  ContactEntry? _findContact(String bareJid) {
    final normalized = _bareJid(bareJid);
    final bookmark = _bookmarks.firstWhere(
      (entry) => entry.jid == normalized,
      orElse: () => ContactEntry(jid: ''),
    );
    if (bookmark.jid.isNotEmpty) {
      return bookmark;
    }
    final contact = _contacts.firstWhere(
      (entry) => entry.jid == normalized,
      orElse: () => ContactEntry(jid: ''),
    );
    return contact.jid.isNotEmpty ? contact : null;
  }

  String? oldestMamIdFor(String bareJid) {
    final messages = _messages[_bareJid(bareJid)];
    if (messages == null || messages.isEmpty) {
      return null;
    }
    return oldestMamIdByTimestamp(messages);
  }

  String? _oldestRoomMamIdFor(String roomJid) {
    final normalized = _bareJid(roomJid);
    final messages = _roomMessages[normalized];
    String? bestId;
    DateTime? bestTimestamp;
    if (messages != null && messages.isNotEmpty) {
      for (final message in messages) {
        final mamId = message.mamId;
        if (mamId == null || mamId.isEmpty) {
          continue;
        }
        if (bestTimestamp == null || message.timestamp.isBefore(bestTimestamp)) {
          bestTimestamp = message.timestamp;
          bestId = mamId;
        }
      }
    }
    // Also consider archive ids observed via `_bumpOldestRoomMamId` that
    // never produced a visible ChatMessage (e.g. marker-only MAM entries;
    // see `MucArchiveCursor`). Without this, a page consisting solely of
    // such entries would never move the cursor and the same page would be
    // re-requested forever.
    final cursorId = _oldestRoomMamIdCursor[normalized];
    final cursorTimestamp = _oldestRoomMamTimestamp[normalized];
    if (cursorId != null &&
        cursorTimestamp != null &&
        (bestTimestamp == null || cursorTimestamp.isBefore(bestTimestamp))) {
      bestId = cursorId;
    }
    return bestId;
  }

  /// Records that an archived MAM stanza with id [mamId] was observed for
  /// [roomJid] at [timestamp], regardless of whether it produced a visible
  /// ChatMessage. Used to advance the backward-paging cursor past
  /// marker-only archive entries (see `_oldestRoomMamIdFor`).
  void _bumpOldestRoomMamId(String roomJid, String? mamId, DateTime timestamp) {
    if (mamId == null || mamId.isEmpty) {
      return;
    }
    final normalized = _bareJid(roomJid);
    final currentTimestamp = _oldestRoomMamTimestamp[normalized];
    if (currentTimestamp == null || timestamp.isBefore(currentTimestamp)) {
      _oldestRoomMamIdCursor[normalized] = mamId;
      _oldestRoomMamTimestamp[normalized] = timestamp;
    }
  }

  String? latestMamIdFor(String bareJid) {
    final messages = _messages[_bareJid(bareJid)];
    if (messages == null || messages.isEmpty) {
      return null;
    }
    return latestMamIdByTimestamp(messages);
  }

  String? _latestRoomMamIdFor(String roomJid) {
    final messages = _roomMessages[_bareJid(roomJid)];
    if (messages == null || messages.isEmpty) {
      return null;
    }
    return latestMamIdByTimestamp(messages);
  }

  PresenceData? presenceFor(String bareJid) {
    return _presenceByBareJid[_bareJid(bareJid)];
  }

  bool contactSupportsJingle(String bareJid) {
    final features = _pepCapsManager?.featuresForBareJid(_bareJid(bareJid));
    if (features == null || features.isEmpty) {
      return true;
    }
    return features.contains(_jingleNamespace) ||
        features.contains(jmiNamespace) ||
        features.contains(_jingleRtpNamespace);
  }

  String presenceLabelFor(String bareJid) {
    final presence = presenceFor(bareJid);
    if (presence == null) {
      return 'offline';
    }
    final status = presence.status?.toLowerCase();
    if (status == 'unavailable') {
      return 'offline';
    }
    final show = presence.showElement;
    if (show == null) {
      return 'online';
    }
    switch (show) {
      case PresenceShowElement.CHAT:
        return 'online';
      case PresenceShowElement.AWAY:
        return 'away';
      case PresenceShowElement.DND:
        return 'do not disturb';
      case PresenceShowElement.XA:
        return 'extended away';
    }
  }

  Future<bool> requestPresenceSubscription(String bareJid) async {
    final connection = _connection;
    if (connection == null) {
      return false;
    }
    final normalized = _bareJid(bareJid);
    if (normalized.isEmpty) {
      return false;
    }
    final presenceManager = PresenceManager.getInstance(connection);
    presenceManager.subscribe(Jid.fromFullJid(normalized));
    return true;
  }

  Future<bool> preauthorizePresenceSubscription(String bareJid) async {
    final connection = _connection;
    if (connection == null) {
      return false;
    }
    final normalized = _bareJid(bareJid);
    if (normalized.isEmpty) {
      return false;
    }
    final presenceManager = PresenceManager.getInstance(connection);
    presenceManager.acceptSubscription(Jid.fromFullJid(normalized));
    return true;
  }

  Future<JidDiscoveryResult> discoverJidKind(
    String jid, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final connection = _connection;
    if (connection == null) {
      return const JidDiscoveryResult(kind: DiscoveredJidKind.unknown);
    }
    final normalized = _bareJid(jid);
    if (normalized.isEmpty) {
      return const JidDiscoveryResult(kind: DiscoveredJidKind.unknown);
    }
    if (!_hasValidBareJidStructure(normalized)) {
      return const JidDiscoveryResult(kind: DiscoveredJidKind.unknown);
    }
    try {
      final discoInfo = await _requestDiscoInfo(normalized).timeout(timeout);
      final result = classifyJidFromDiscoInfo(discoInfo);
      if (result.kind != DiscoveredJidKind.unknown) {
        return result;
      }
      final domain = _domainFromBareJid(normalized);
      if (domain.isNotEmpty && domain != normalized) {
        final domainInfo = await _requestDiscoInfo(domain).timeout(timeout);
        final domainResult = classifyJidFromDiscoInfo(domainInfo);
        if (domainResult.kind != DiscoveredJidKind.unknown) {
          return domainResult;
        }
      }
      if (discoInfo != null &&
          discoInfo.type == IqStanzaType.ERROR &&
          _iqErrorCondition(discoInfo) == 'service-unavailable') {
        _requestVcardAvatar(normalized);
        return const JidDiscoveryResult(kind: DiscoveredJidKind.person);
      }
      return result;
    } catch (_) {
      return const JidDiscoveryResult(kind: DiscoveredJidKind.unknown);
    }
  }

  /// Suggests server-local contacts and rooms for an incomplete JID.
  ///
  /// Service discovery provides component/room JIDs. Components advertising
  /// XEP-0055 are queried as optional user directories. When
  /// [excludeRosterContacts] is true, roster JIDs are suppressed regardless
  /// of whether they also appear in local-domain or directory results.
  Future<List<JidSuggestion>> suggestLocalJids(
    String input, {
    Duration timeout = const Duration(seconds: 5),
    bool excludeRosterContacts = false,
  }) async {
    final connection = _connection;
    final self = _currentUserBareJid;
    final term = input.trim();
    if (connection == null || self == null || term.isEmpty) {
      return const [];
    }
    final serverDomain = Jid.fromFullJid(self).domain;
    final suggestions = <JidSuggestion>[];
    final fallbackSuggestions = <JidSuggestion>[
      JidSuggestion(
        jid: '$term@$serverDomain',
        kind: DiscoveredJidKind.person,
        isUnverified: true,
      ),
    ];
    final rosterJids = _contacts
        .map((contact) => contact.jid.toLowerCase())
        .toSet();
    final seen = excludeRosterContacts ? {...rosterJids} : <String>{};
    void add(JidSuggestion suggestion) {
      if (jidSuggestionMatches(suggestion, term) &&
          seen.add(suggestion.jid.toLowerCase())) {
        suggestions.add(suggestion);
      }
    }

    if (!excludeRosterContacts) {
      for (final contact in _contacts) {
        add(
          JidSuggestion(
            jid: contact.jid,
            kind: DiscoveredJidKind.person,
            name: contact.name,
          ),
        );
      }
    }

    if (term.contains('@')) return const [];
    try {
      final items = await _requestDiscoItems(serverDomain).timeout(timeout);
      for (final item in items) {
        final info = await _requestDiscoInfo(item).timeout(timeout);
        final classified = classifyJidFromDiscoInfo(info);
        if (classified.kind == DiscoveredJidKind.room) {
          fallbackSuggestions.add(
            JidSuggestion(
              jid: '$term@$item',
              kind: DiscoveredJidKind.room,
              isUnverified: true,
            ),
          );
          final rooms = await _requestDiscoItemSuggestions(
            item,
          ).timeout(timeout);
          for (final room in rooms) {
            final roomInfo = classifyJidFromDiscoInfo(
              await _requestDiscoInfo(room.jid).timeout(timeout),
            );
            if (roomInfo.kind == DiscoveredJidKind.room) {
              add(
                JidSuggestion(
                  jid: room.jid,
                  kind: DiscoveredJidKind.room,
                  name: discoveredRoomName(roomInfo, discoItemsName: room.name),
                ),
              );
            }
          }
        }
        if (classified.features.contains(jidSearchNamespace)) {
          final matches = await _requestJidSearch(item, term).timeout(timeout);
          for (final match in matches) {
            add(match);
          }
        }
      }
    } catch (_) {
      // Local-domain completion remains useful when optional discovery fails.
    }
    if (suggestions.isEmpty) {
      for (final fallback in fallbackSuggestions) {
        add(fallback);
      }
    }
    return suggestions.take(8).toList(growable: false);
  }

  ChatState? chatStateFor(String bareJid) {
    return _chatStates[_bareJid(bareJid)];
  }

  String chatStateLabelFor(String bareJid) {
    final state = chatStateFor(bareJid);
    switch (state) {
      case null:
        return '';
      case ChatState.COMPOSING:
        return 'typing...';
      case ChatState.PAUSED:
        return 'paused';
      case ChatState.ACTIVE:
        return 'active';
      case ChatState.INACTIVE:
        return 'inactive';
      case ChatState.GONE:
        return 'gone';
    }
  }

  PresenceData get selfPresence => _selfPresence;

  void setSelfPresence({required PresenceShowElement show, String? status}) {
    _selfPresence = PresenceData(show, status, null);
    _sendPresence(_selfPresence);
    notifyListeners();
  }

  bool get isConnected => _status == XmppStatus.connected;

  bool get isConnecting => _status == XmppStatus.connecting;

  bool get isBackgroundMode => _backgroundMode;

  bool get isCsiInactive => _csiInactive;

  CsiOverrideMode get csiOverrideMode => _csiOverrideMode;

  bool get lowBandwidthMode => _lowBandwidthMode;

  /// Keeps CSI inactive and suppresses avatar lookups while retaining cached
  /// avatar bytes for display.
  void setLowBandwidthMode(bool enabled) {
    final target = enabled ? CsiOverrideMode.inactive : CsiOverrideMode.auto;
    if (_lowBandwidthMode == enabled && _csiOverrideMode == target) return;
    _lowBandwidthMode = enabled;
    _csiOverrideMode = target;
    _applyClientState();
    if (!enabled) {
      final pepManager = _pepManager;
      final selfJid = _currentUserBareJid;
      if (pepManager != null && selfJid != null) {
        pepManager.requestMetadataIfMissing(selfJid);
        for (final contact in _contacts) {
          pepManager.requestMetadataIfMissing(contact.jid);
        }
      }
    }
    notifyListeners();
  }

  bool get pushNotificationsEnabled => _pushNotificationsEnabled;

  /// Enables/disables XEP-0357 push notifications. Flipping this to `true`
  /// discovers a push component and, by default, uses
  /// [FirebasePushTokenProvider] to obtain a token -- but that provider
  /// only initializes Firebase (and therefore only ever returns a
  /// non-null token) once the discovered component hands us its own
  /// server-supplied Firebase project config, so this remains a no-op
  /// against servers that don't offer one unless a different
  /// [PushTokenProvider] is configured via [setPushTokenProvider]. If
  /// already connected, immediately attempts to enable/disable with the
  /// push component.
  void setPushNotificationsEnabled(bool enabled) {
    if (_pushNotificationsEnabled == enabled) return;
    _pushNotificationsEnabled = enabled;
    if (enabled) {
      unawaited(_maybeEnablePush());
    } else {
      unawaited(_maybeDisablePush());
    }
    notifyListeners();
  }

  /// Configures the backend used to obtain push tokens. Defaults to
  /// [FirebasePushTokenProvider], which only initializes Firebase once a
  /// discovered push component hands us its own server-supplied Firebase
  /// project config; pass [NoopPushTokenProvider] (or a custom backend) to
  /// override this, e.g. to keep push notifications always inert.
  void setPushTokenProvider(PushTokenProvider provider) {
    _pushTokenProvider = provider;
  }

  PushNotificationManager? _pushManager;
  String? _lastEnabledPushJid;

  PushNotificationManager _pushNotificationManager() {
    return _pushManager ??= PushNotificationManager(
      sendIq: _sendIqAndAwait,
      tokenProvider: _pushTokenProvider,
    );
  }

  /// Discovers a XEP-0357 push-capable component on the account's own
  /// server, optionally fetches that component's own public Firebase
  /// project config (via an XEP-0050 Ad-Hoc Command — see
  /// `doc/openfire-fcm-push-plugin.md`) so a self-hosted server can hand
  /// out its own Firebase project instead of requiring the client to
  /// bundle one, and, if a non-null token is available, sends `<enable/>`.
  /// Guarded by [_pushNotificationsEnabled] so this is always safe to call
  /// speculatively after connecting; a no-op when push is disabled, not
  /// connected, or no real token provider is configured.
  Future<void> _maybeEnablePush() async {
    final selfJid = _currentUserBareJid;
    if (!_pushNotificationsEnabled || selfJid == null || !isConnected) {
      return;
    }
    final manager = _pushNotificationManager();
    final candidate = await manager.discoverPushService(selfJid);
    if (candidate == null) return;
    final firebaseConfig = await manager.fetchFirebaseConfig(candidate.jid);
    final token = await _pushTokenProvider.getToken(firebaseConfig);
    if (token == null || token.isEmpty) return;
    final response = await _sendIqAndAwait(
      buildEnablePushIq(pushJid: candidate.jid, node: manager.node, token: token),
    );
    if (response != null && response.type == IqStanzaType.RESULT) {
      _lastEnabledPushJid = candidate.jid;
    }
  }

  /// Sends `<disable/>` to the last push component we successfully
  /// `<enable/>`d, if any.
  Future<void> _maybeDisablePush() async {
    final pushJid = _lastEnabledPushJid;
    if (pushJid == null || !isConnected) {
      return;
    }
    await _pushNotificationManager().disable(pushJid);
    _lastEnabledPushJid = null;
  }

  void setCsiOverrideMode(CsiOverrideMode mode) {
    if (_csiOverrideMode == mode) {
      return;
    }
    _csiOverrideMode = mode;
    _lowBandwidthMode = mode == CsiOverrideMode.inactive;
    _applyClientState();
    notifyListeners();
  }

  void setBackgroundMode(bool enabled) {
    if (_backgroundMode == enabled) {
      return;
    }
    _backgroundMode = enabled;
    Log.i('XmppService', 'Background mode changed to $enabled');
    _applyClientState();
    _applyLivenessTuningToController();
    _connection?.setKeepaliveBackgroundMode(_backgroundMode);
    _connection?.setReconnectContext(
      networkOnline: _networkOnline,
      allowAutoReconnect: true,
    );
    Log.i('XmppService', 'Background mode change complete');
  }

  String _networkIdentity = 'unknown';
  static final Map<String, TransportAcquisitionHealth> _transportHealth = {};

  void handleConnectivityChange(bool online, {String? networkIdentity}) {
    resetDnsCache();
    resetSrvCache();
    if (networkIdentity != null && networkIdentity.isNotEmpty) {
      _networkIdentity = networkIdentity;
    }
    _networkOnline = online;
    _connection?.setReconnectContext(
      networkOnline: online,
      allowAutoReconnect: true,
    );
    if (!_networkOnline) {
      _connectivityDebounceTimer?.cancel();
      _connection?.cancelSocketAcquisition();
      return;
    }
    _connectivityDebounceTimer?.cancel();
    _connectivityDebounceTimer = Timer(const Duration(milliseconds: 750), () {
      if (_networkOnline) _handleUsableNetworkChange();
    });
  }

  void _handleUsableNetworkChange() {
    _connection?.cancelSocketAcquisition();
    // Attempt QUIC connection migration before falling back to a full reconnect.
    // If the active socket is QUIC-capable, rebind the UDP socket so Quinn can
    // send a PATH_CHALLENGE on the new network path (RFC 9000 §9).  Only on
    // migration failure (or non-QUIC transport) do we tear down the session.
    final socket = _connection?.socket;
    if (socket is QuicCapableXmppSocket) {
      final connection = _connection;
      debugPrint(
        'QUIC migration: attempting migration after connectivity change',
      );
      socket.attemptMigration().then((result) {
        // Connectivity notifications and reconnects are asynchronous. Ignore
        // a result belonging to a socket that has since been replaced.
        if (!identical(_connection, connection) ||
            !identical(_connection?.socket, socket)) {
          debugPrint('QUIC migration: ignoring stale migration result');
          return;
        }
        if (result == MigrationResult.success) {
          debugPrint('QUIC migration: success — keeping XMPP session');
          // attemptMigration() only succeeds after traffic arrives on the
          // rebound UDP socket. That is stronger evidence than an XMPP ping
          // here, and avoids a false timeout because QUIC IQ replies can be
          // delivered on a different XEP-0467 stream.
        } else {
          debugPrint('QUIC migration: failed — falling back to full reconnect');
          _connection?.requestReconnect(
            reason: ReconnectionReason.networkChanged,
            immediate: true,
          );
        }
      });
    } else {
      _connection?.probeKeepalive(shortTimeout: true);
      _connection?.requestReconnect(
        reason: ReconnectionReason.networkChanged,
        immediate: true,
      );
    }
  }

  void noteUserActivity() {
    if (_csiOverrideMode != CsiOverrideMode.auto) {
      return;
    }
    if (_backgroundMode) {
      return;
    }
    if (_csiInactive) {
      _sendClientState(active: true);
    }
    _scheduleCsiIdle();
  }

  void simulateServerDisconnect() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    connection.simulateForcefulClose();
  }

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
    final generation = ++_connectGeneration;
    await _disconnecting;
    if (generation != _connectGeneration) return;
    try {
      final enteredJid = jid.trim();
      final parsedEnteredJid = Jid.fromFullJid(enteredJid);
      final normalizedJid = parsedEnteredJid.isValid()
          ? parsedEnteredJid.fullJid!
          : enteredJid;
      final effectiveConnectionUrl = kIsWeb && defaultWebTransportUrl.isNotEmpty
          ? defaultWebTransportUrl
          : connectionUrl;
      final effectiveServerCertificateHash =
          kIsWeb && defaultServerCertificateHash.isNotEmpty
          ? defaultServerCertificateHash
          : serverCertificateHash;
      // Cancel any pending retry so we don't double-connect.
      _connectRetryTimer?.cancel();
      _connectRetryTimer = null;
      // Persist args so the retry timer can call connect() with the same params.
      _lastConnectArgs = _ConnectArgs(
        jid: normalizedJid,
        password: password,
        displayName: displayName,
        resource: resource,
        host: host,
        port: port,
        useWebSocket: useWebSocket,
        directTls: directTls,
        connectionUrl: effectiveConnectionUrl,
        serverCertificateHash: effectiveServerCertificateHash,
        useQuic: useQuic,
        useTcp: useTcp,
      );
      final quicTransportAvailable =
          !kIsWeb &&
          (Platform.isAndroid ||
              Platform.isIOS ||
              Platform.isLinux ||
              Platform.isMacOS ||
              Platform.isWindows);
      final shouldUseWebSocket = kIsWeb || useWebSocket;
      WsEndpointConfig? wsConfig;
      if (shouldUseWebSocket) {
        wsConfig = parseWsEndpoint(effectiveConnectionUrl ?? '');
      }
      // Derive transport type from the URL scheme: https/http → WebTransport,
      // wss/ws → WebSocket.  This is re-evaluated after auto-discovery below.
      var useWebTransport = wsConfig?.isWebTransport ?? false;

      final normalized = normalizedJid;
      if (!_looksLikeJid(normalized)) {
        _setError('Enter a full JID like user@domain.');
        return;
      }

      final bareJid = _bareJid(normalized);
      Log.i(
        'XmppService',
        'Starting connection for $bareJid; discovering available transports',
      );
      final fullJid = normalized.contains('/')
          ? normalized
          : '$bareJid/$resource';
      final manualHost = host?.trim() ?? '';
      final hasManualHost = manualHost.isNotEmpty;
      var resolvedHost = hasManualHost ? manualHost : '';
      var resolvedPort = port;
      var resolvedDirectTls = directTls;
      List<XmppSrvTarget> quicSrvCandidates = const [];
      List<XmppSrvTarget> tcpSrvCandidates = const [];

      _finishSpan(_connectTransaction);
      _connectTransaction = _startTransaction(
        name: 'xmpp.connect',
        operation: 'xmpp.connect',
        tags: {
          'xmpp.domain': _domainFromBareJid(bareJid),
          'xmpp.transport': shouldUseWebSocket ? 'websocket' : 'tcp',
          'xmpp.direct_tls': resolvedDirectTls.toString(),
        },
      );

      _status = XmppStatus.connecting;
      _errorMessage = null;
      _pendingCertificate = null;
      notifyListeners();
      await startBackgroundService?.call();
      if (generation != _connectGeneration) return;

      if (!kIsWeb && resolvedHost.isEmpty) {
        final domain = _domainFromBareJid(bareJid);
        Log.i('XmppService', 'Looking up XMPP services for $domain');
        final srvSpan = _startSpan(
          _connectTransaction,
          'xmpp.srv_lookup',
          description: domain,
        );
        // Fetch QUIC, Direct-TLS TCP, and StartTLS TCP SRV records in parallel.
        final srvResults = await resolveAllSrvCandidates(
          domain,
          includeQuic: quicTransportAvailable && useQuic,
        );
        if (generation != _connectGeneration) return;
        quicSrvCandidates = srvResults.quic;
        tcpSrvCandidates = srvResults.tcp;
        // Filter SRV candidates by the user's transport allow-flags.
        // - When Direct TLS is off, drop _xmpps-client._tcp records.
        // - When Plain TCP is off, drop _xmpp-client._tcp records.
        // The two flags act as independent allow-lists; the user is only
        // allowed to actually connect via a transport they've enabled.
        final filteredTcpSrv = filterTcpSrvCandidatesByTransport(
          tcpSrvCandidates,
          allowDirectTls: directTls,
          allowPlainTcp: useTcp,
        );
        if (filteredTcpSrv.length != tcpSrvCandidates.length) {
          debugPrint(
            'XMPP SRV: filtered TCP candidates by user flags '
            '(directTls=$directTls useTcp=$useTcp): '
            '${tcpSrvCandidates.length} -> ${filteredTcpSrv.length}',
          );
        }
        tcpSrvCandidates = filteredTcpSrv;
        Log.i(
          'XmppService',
          'Service discovery found ${quicSrvCandidates.length} QUIC and '
              '${tcpSrvCandidates.length} TCP candidate(s)',
        );
        _finishSpan(srvSpan);
        if (quicTransportAvailable && quicSrvCandidates.isNotEmpty) {
          final first = quicSrvCandidates.first;
          resolvedHost = first.host;
          resolvedPort = first.port;
          resolvedDirectTls = false;
        } else if (tcpSrvCandidates.isNotEmpty) {
          final first = tcpSrvCandidates.first;
          resolvedHost = first.host;
          resolvedPort = first.port;
          resolvedDirectTls = first.directTls;
        } else if (resolvedPort == 0 || resolvedPort == 5222) {
          resolvedPort = directTls ? 5223 : 5222;
        }
        // If after filtering we have no usable transport at all (no QUIC,
        // no surviving TCP SRV records, and the user has disabled the
        // transport that the fallback port would use), bail out with a
        // clear error rather than silently falling through.
        final hasQuic = quicTransportAvailable && quicSrvCandidates.isNotEmpty;
        final hasTcp = tcpSrvCandidates.isNotEmpty;
        final fallbackAllowed = directTls || useTcp;
        if (!hasQuic && !hasTcp && !fallbackAllowed) {
          throw StateError(
            'No transport enabled: both Direct TLS and Plain TCP are '
            'disabled and no QUIC/WebSocket endpoint is available.',
          );
        }
      }

      if (shouldUseWebSocket && wsConfig == null) {
        final domain = _domainFromBareJid(bareJid);
        Log.i(
          'XmppService',
          'Discovering WebTransport or WebSocket endpoint for $domain',
        );
        final wsSpan = _startSpan(
          _connectTransaction,
          'xmpp.ws_discovery',
          description: domain,
        );
        // Try WebTransport first; fall back to WebSocket if not advertised.
        final discoveredWt = await discoverWebTransportEndpoint(domain);
        if (generation != _connectGeneration) return;
        _finishSpan(wsSpan);
        if (discoveredWt != null) {
          // WebTransport uses https:// URIs; store the URI directly and mark
          // the transport so Connection.dart routes through XmppWebTransportHtml.
          final wtUri = discoveredWt.scheme == 'wss'
              ? discoveredWt.replace(scheme: 'https')
              : discoveredWt;
          wsConfig = WsEndpointConfig(
            uri: wtUri,
            host: wtUri.host,
            port: wtUri.hasPort ? wtUri.port : 443,
            path: wtUri.path.isEmpty ? '/webtransport' : wtUri.path,
            scheme: wtUri.scheme,
          );
          useWebTransport = true;
        } else {
          final discoveredWs = await discoverWebSocketEndpoint(domain);
          if (generation != _connectGeneration) return;
          if (discoveredWs != null) {
            wsConfig = parseWsEndpoint(discoveredWs.toString());
          }
        }
        if (wsConfig == null) {
          throw StateError(
            'Enter a connection URL like wss://host/path or https://host/path.',
          );
        }
        Log.i(
          'XmppService',
          'Discovered ${useWebTransport ? 'WebTransport' : 'WebSocket'} endpoint',
        );
      }

      await _safeClose(preserveCache: true);
      if (generation != _connectGeneration) return;

      _status = XmppStatus.connecting;
      _errorMessage = null;
      _currentUserBareJid = bareJid;
      _primeSelfVcardHash();
      notifyListeners();

      final normalizedHost = resolvedHost.isNotEmpty ? resolvedHost : 'auto';
      debugPrint(
        'XMPP TLS: directTls=$resolvedDirectTls useWebSocket=$shouldUseWebSocket',
      );
      debugPrint(
        'XMPP connect: bareJid=$bareJid host=$normalizedHost port=$resolvedPort resource=$resource',
      );
      Log.i(
        'XmppService',
        'Opening connection via '
            '${useWebTransport
                ? 'WebTransport'
                : shouldUseWebSocket
                ? 'WebSocket'
                : useQuic && hasManualHost
                ? 'QUIC'
                : quicSrvCandidates.isNotEmpty
                ? 'QUIC (with TCP fallback)'
                : resolvedDirectTls
                ? 'direct TLS'
                : 'TCP with StartTLS'}',
      );
      final account = XmppAccountSettings.fromJid(fullJid, password);
      account.host = resolvedHost.isNotEmpty ? resolvedHost : null;
      account.port = resolvedPort;
      account.resource = resource;
      account.useWebSocket = shouldUseWebSocket;
      account.useWebTransport = useWebTransport;
      account.serverCertificateHash = effectiveServerCertificateHash?.trim();
      account.directTls = resolvedDirectTls;
      // TLS trust-on-first-use (StartTLS and Direct TLS only; QUIC uses
      // standard CA validation plus optional fingerprint pinning via
      // [serverCertificateHash]-style config, not this callback pair). A
      // certificate is trusted only once the user has explicitly accepted
      // it via [trustPendingCertificateAndRetry]; see [pendingCertificate].
      account.isCertificateTrusted = (certHost, certPort, certificate) {
        return _storage?.isCertificateTrusted(
              certHost,
              certPort,
              certificateSha256Fingerprint(certificate),
            ) ??
            false;
      };
      account.onUntrustedCertificate = (certHost, certPort, certificate) {
        if (generation != _connectGeneration) return;
        _pendingCertificate = PendingCertificateTrust(
          host: certHost,
          port: certPort,
          subject: certificate.subject,
          issuer: certificate.issuer,
          sha256Fingerprint: certificateSha256Fingerprint(certificate),
        );
        notifyListeners();
      };
      account.sasl2Software = 'Wimsy';
      account.sasl2UserAgentId = await _storage?.saslUserAgentId(bareJid);
      if (generation != _connectGeneration) return;
      account.sasl2Device = resource;
      account.quicExclusiveHeadStart = _transportHealth
          .putIfAbsent(_networkIdentity, TransportAcquisitionHealth.new)
          .quicHeadStart;
      // XEP-0484: seed any FAST token persisted from a previous session so we
      // can authenticate without the password on this first connect, and keep
      // the stored copy in sync with the tokens the server issues/revokes.
      _seedFastToken(account, bareJid);
      _seedIapCache(account, bareJid);
      if (!shouldUseWebSocket) {
        account.quicEndpoints = (quicTransportAvailable && useQuic)
            ? buildQuicEndpointPlan(
                domain: account.domain,
                resolvedHost: hasManualHost ? resolvedHost : '',
                resolvedPort: resolvedPort,
                srvCandidates: quicSrvCandidates,
              )
            : const [];
        account.tcpEndpoints = useTcp || resolvedDirectTls
            ? buildTcpEndpointPlan(
                domain: account.domain,
                resolvedHost: resolvedHost,
                resolvedPort: resolvedPort,
                directTls: resolvedDirectTls,
                srvCandidates: tcpSrvCandidates,
              )
            : const [];
        if (!hasManualHost) {
          account.refreshEndpoints = () async {
            final refreshed = await resolveAllSrvCandidates(
              account.domain,
              includeQuic: quicTransportAvailable && useQuic,
            );
            final tcp = filterTcpSrvCandidatesByTransport(
              refreshed.tcp,
              allowDirectTls: directTls,
              allowPlainTcp: useTcp,
            );
            return XmppEndpointRefreshResult(
              quic: quicTransportAvailable && useQuic
                  ? buildQuicEndpointPlan(
                      domain: account.domain,
                      srvCandidates: refreshed.quic,
                    )
                  : const <XmppQuicEndpoint>[],
              tcp: useTcp || directTls
                  ? buildTcpEndpointPlan(
                      domain: account.domain,
                      resolvedHost: resolvedHost,
                      resolvedPort: resolvedPort,
                      directTls: resolvedDirectTls,
                      srvCandidates: tcp,
                    )
                  : const <XmppTcpEndpoint>[],
            );
          };
        }
      }
      if (wsConfig != null) {
        account.wsUrl = wsConfig.uri.toString();
        account.wsHost = wsConfig.host;
        account.wsPort = wsConfig.port;
        account.wsPath = wsConfig.path;
      }

      final connection =
          quicTransportAvailable && (account.quicEndpoints?.isNotEmpty ?? false)
          ? Connection.getInstance(
              account,
              socketFactory: () => QuicCapableXmppSocket(
                sessionStorageSettings: _storage?.quicSessionStorageSettings,
              ),
            )
          : Connection.getInstance(account);
      _connection = connection;
      // Seed the ServiceDiscoveryNegotiator caps cache from persistent
      // storage so that if the server advertises a caps hash we already
      // verified in a previous session, we can skip the disco#info IQ
      // entirely on connect.
      final storage = _storage;
      if (storage != null) {
        ServiceDiscoveryNegotiator.seedCapsCache(storage.loadEntityCaps());
      }
      // Persist newly discovered server caps so future connects can elide
      // the disco#info IQ for the same server version.
      ServiceDiscoveryNegotiator.onCapsResult = (capsKey, features) {
        _storage?.storeEntityCaps(capsKey, features);
      };
      connection.setReconnectPolicy(
        const ReconnectionPolicy(
          baseDelay: Duration(seconds: 5),
          maxDelay: Duration(minutes: 10),
          jitterRatio: 0.25,
          unboundedRetries: true,
        ),
      );
      connection.setReconnectContext(
        networkOnline: _networkOnline,
        allowAutoReconnect: true,
      );
      _reconnectStateSubscription?.cancel();
      _reconnectStateSubscription = connection.reconnectStateStream.listen((
        state,
      ) {
        if (state.phase == ReconnectionPhase.scheduled ||
            state.phase == ReconnectionPhase.reconnecting) {
          if (_status != XmppStatus.disconnected) {
            _status = XmppStatus.connecting;
            _errorMessage = null;
            notifyListeners();
          }
          return;
        }
        if (state.phase == ReconnectionPhase.terminal) {
          _setError(state.message ?? 'Reconnection halted.');
        }
      });

      final completer = Completer<void>();
      _connectCompletion = completer;
      var displayNamePublished = false;
      _connectionStateSubscription = connection.connectionStateStream.listen((
        state,
      ) {
        if (generation != _connectGeneration) return;
        final previousState = _lastConnectionState;
        debugPrint('XMPP state: $state');
        Log.i('XmppService', 'Connection state: $state');
        _lastConnectionState = state;
        if (state != XmppConnectionState.Ready &&
            state != XmppConnectionState.Resumed) {
          _suspendConnectionScopedWork();
        }
        if (state == XmppConnectionState.Reconnecting ||
            state == XmppConnectionState.ForcefullyClosed) {
          if (state == XmppConnectionState.ForcefullyClosed &&
              previousState != null &&
              acquisitionPhaseTimeout(previousState) != null) {
            if (!completer.isCompleted) {
              completer.completeError('Connection acquisition failed.');
            } else {
              unawaited(
                _recoverFailedConnection(
                  generation,
                  'Connection acquisition failed.',
                ),
              );
            }
            return;
          }
          _unackedMessageRecovery.capture(_messages, _roomMessages);
          // Any in-flight carbons enable request is tied to the old stream.
          _carbonsRequestId = null;
          _carbonsEnabled = false;
          // A new stream must always get a fresh MAM catch-up, even when the
          // reconnect happens within the normal duplicate-sync guard window.
          _lastGlobalMamSyncAt = null;
          _status = XmppStatus.connecting;
          _errorMessage = null;
          notifyListeners();
          return;
        }
        if (state == XmppConnectionState.Resumed) {
          // Resumed stream may have lost prior client-state assumptions.
          _carbonsRequestId = null;
          _carbonsEnabled = false;
          _csiInactive = false;
          _status = XmppStatus.connected;
          _hasConnectedSession = true;
          _errorMessage = null;
          _flushPendingMessages(connection);
          notifyListeners();
          _setupLiveness(connection);
          _recoveryWork.reset();
          _recoveryWork.resume();
          _setupKeepalive();
          _setupQuicStats();
          _setupDeliveryTracking();
          _setupJingle();
          _setupIbb();
          // Stream management normally replays queued stanzas, but the
          // account archive is the authoritative source for anything the
          // server could not retain on the resumed stream.
          _scheduleMamRecovery();
          _applyClientState();
          unawaited(_maybeEnablePush());
          return;
        }
        if (state == XmppConnectionState.Ready) {
          _transportHealth
              .putIfAbsent(_networkIdentity, TransportAcquisitionHealth.new)
              .recordWinner(connection.socket?.isQuic ?? false);
          _persistIapCache(account, bareJid);
          if (!completer.isCompleted) {
            completer.complete();
          }
          _finishSpan(_connectAwaitSpan);
          _connectAwaitSpan = null;
          _finishSpan(_connectTransaction);
          _connectTransaction = null;
          _status = XmppStatus.connected;
          _hasConnectedSession = true;
          _errorMessage = null;
          _flushPendingMessages(connection);
          _setupLiveness(connection);
          _recoveryWork.reset();
          _recoveryWork.resume();
          notifyListeners();
          unawaited(_warmUpMediaSession());
          _pepVcardConversionSupported = connection.getSupportedFeatures().any(
            (feature) => feature.xmppVar == 'urn:xmpp:pep-vcard-conversion:0',
          );
          _blockingSupported = connection.getSupportedFeatures().any(
            (feature) => feature.xmppVar == blockingNamespace,
          );
          // R6: Re-seed the vCard avatar caches from disk on every Ready
          // event, not just at startup. The disconnect handler clears these
          // maps so that stale in-memory state doesn't survive a resource
          // rebind, but without re-seeding the R4.1 cache-guard sees an
          // empty cache and re-fetches every vCard on reconnect.
          final storage = _storage;
          if (storage != null) {
            _seedVcardAvatars(storage.loadVcardAvatars());
            _seedVcardAvatarState(storage.loadVcardAvatarState());
          }
          _setupRoster();
          _setupChatManager();
          _setupMuc();
          // The `Ready` state only fires for a freshly-bound session (a
          // resumed stream instead reports `Resumed`, handled above), which
          // means the server has forgotten any MUC occupancy we previously
          // held. Our in-memory `_rooms` map, however, still marks those
          // rooms as `joined` from before the disconnect. Left uncorrected,
          // `_sendInitialPresence()` below would send plain directed
          // presence updates to those rooms instead of a real join request;
          // servers reject that as invalid, and the rejection is
          // misinterpreted as a failed join, which disables autojoin even
          // though the room can still be joined normally. Explicitly
          // re-send a full join for every room we believe we were in.
          _rejoinRoomsAfterReconnect();
          _setupMessageSignals();
          _setupJingle();
          _setupIbb();
          _setupPresence();
          // If carbons were enabled inline during Bind2 (XEP-0280 + XEP-0386),
          // mark them as already enabled so _requestCarbons() skips the
          // redundant IQ round-trip.
          if (connection.carbons2EnabledInline) {
            _carbonsEnabled = true;
          }
          _setupKeepalive();
          _setupQuicStats();
          _setupDeliveryTracking();
          _replayControlMessageOutbox();
          _setupPep();
          _setupBookmarks();
          _setupBlocking();
          _setupDisplayedSync();
          _refreshExternalServices();
          _refreshSecurityLabelPolicies();
          _refreshSecurityLabelCatalog();
          _scheduleMamRecovery();
          _scheduleVcardRecovery(_currentUserBareJid!);
          _sendInitialPresence();
          _applyClientState();
          unawaited(_maybeEnablePush());
          if (!displayNamePublished && displayName.trim().isNotEmpty) {
            displayNamePublished = true;
            unawaited(updateSelfVcard(displayName: displayName));
          }
        } else if (_isTerminalError(state)) {
          final message = _connectionErrorMessage(state);
          debugPrint('XMPP error: $message');
          if (!completer.isCompleted) {
            completer.completeError(message);
          }
          _finishSpan(
            _connectAwaitSpan,
            status: const SpanStatus.internalError(),
          );
          _connectAwaitSpan = null;
          _finishSpan(
            _connectTransaction,
            status: const SpanStatus.internalError(),
          );
          _connectTransaction = null;
          _setError(message);
          connection.setReconnectTerminal(message);
          if (_hasConnectedSession) {
            unawaited(_recoverFailedConnection(generation, message));
          }
        } else if (_status == XmppStatus.connecting) {
          notifyListeners();
        }
      });

      _connectAwaitSpan = _startSpan(
        _connectTransaction,
        'xmpp.connect.await_ready',
      );
      connection.connect();

      // Allow enough time for the full XMPP negotiation sequence on high-latency
      // paths: QUIC handshake + stream open + features + SASL exchange + resource
      // bind can each take one RTT, so 20 s is too tight when latency is high.
      // 120 s gives a realistic budget while still bounding a truly stuck connect.
      await completer.future.timeout(const Duration(seconds: 120));
    } catch (error) {
      if (generation != _connectGeneration) return;
      _finishSpan(
        _connectAwaitSpan,
        status: const SpanStatus.deadlineExceeded(),
      );
      _connectAwaitSpan = null;
      _finishSpan(
        _connectTransaction,
        status: const SpanStatus.internalError(),
      );
      _connectTransaction = null;
      if (_status != XmppStatus.error) {
        _setError('Connection failed: $error');
      }
      await _recoverFailedConnection(
        generation,
        _errorMessage ?? 'Connection failed: $error',
      );
    }
  }

  /// Schedules an automatic reconnect attempt after
  /// [KeepaliveTuning.connectRetryDelay] if we have stored connect args and
  /// no retry is already pending.
  void _scheduleConnectRetry({bool immediate = false}) {
    final args = _lastConnectArgs;
    if (args == null) return;
    _connectRetryTimer?.cancel();
    final retryDelay = immediate
        ? Duration.zero
        : _keepaliveTuning.connectRetryDelay;
    debugPrint('XMPP connect: scheduling retry in $retryDelay');
    _connectRetryTimer = Timer(retryDelay, () {
      _connectRetryTimer = null;
      debugPrint('XMPP connect: retrying after failure');
      connect(
        jid: args.jid,
        password: args.password,
        displayName: args.displayName,
        resource: args.resource,
        host: args.host,
        port: args.port,
        useWebSocket: args.useWebSocket,
        directTls: args.directTls,
        connectionUrl: args.connectionUrl,
        serverCertificateHash: args.serverCertificateHash,
        useQuic: args.useQuic,
        useTcp: args.useTcp,
      );
    });
  }

  /// Accepts [pendingCertificate], remembering the decision (so future
  /// connections to the same server are not re-prompted) and immediately
  /// retrying the connection.
  Future<void> trustPendingCertificateAndRetry() async {
    final pending = _pendingCertificate;
    if (pending == null) return;
    await _storage?.trustCertificate(
      pending.host,
      pending.port,
      pending.sha256Fingerprint,
    );
    _pendingCertificate = null;
    notifyListeners();
    triggerImmediateReconnect();
  }

  /// Rejects [pendingCertificate]. The current connection attempt is left
  /// to fail/report its error as normal and no automatic retry is
  /// scheduled, since retrying would simply hit the same untrusted
  /// certificate again.
  void rejectPendingCertificate() {
    if (_pendingCertificate == null) return;
    _pendingCertificate = null;
    _connectRetryTimer?.cancel();
    _connectRetryTimer = null;
    _setError('Certificate rejected; connection cancelled.');
  }

  /// Triggers an immediate reconnect attempt, even if one is already in
  /// progress. This is intended for the user to manually kick a stuck or
  /// slow reconnect loop. It force-closes the current connection (if any)
  /// and schedules a new attempt with no delay.
  void triggerImmediateReconnect() {
    unawaited(
      _recoverFailedConnection(
        _connectGeneration,
        'Retrying connection',
        immediate: true,
      ),
    );
  }

  /// Rebuild the entire connection after acquisition has exhausted its
  /// endpoints or negotiation deadline, retaining the account and chat cache.
  Future<void> _recoverFailedConnection(
    int generation,
    String message, {
    bool immediate = false,
  }) async {
    if (generation != _connectGeneration) return;
    final args = _lastConnectArgs;
    final reset = disconnect();
    final resetGeneration = _connectGeneration;
    try {
      await reset;
    } catch (error) {
      message = '$message (connection reset failed: $error)';
    }
    if (_connectGeneration != resetGeneration || args == null) return;
    try {
      await startBackgroundService?.call();
    } catch (error) {
      message = '$message (background service restart failed: $error)';
    }
    if (_connectGeneration != resetGeneration) return;
    _lastConnectArgs = args;
    _setError(message);
    _scheduleConnectRetry(immediate: immediate);
  }

  /// A hard stop invalidates asynchronous discovery before closing transports.
  /// Saved credentials and chat history survive; network/session state does not.
  Future<void> disconnect() {
    _connectGeneration++;
    _lastConnectArgs = null;
    return _disconnecting ??= _disconnectAndReset().whenComplete(() {
      _disconnecting = null;
    });
  }

  Future<void> _disconnectAndReset() async {
    final completion = _connectCompletion;
    _connectCompletion = null;
    if (completion != null && !completion.isCompleted) completion.complete();
    _connectivityDebounceTimer?.cancel();
    _connectivityDebounceTimer = null;
    _connectRetryTimer?.cancel();
    _connectRetryTimer = null;
    _connection?.setReconnectContext(allowAutoReconnect: false);
    resetDnsCache();
    resetSrvCache();
    QuicCapableXmppSocket.resetAddressHealth();
    _transportHealth.clear();
    await _safeClose(preserveCache: true);
    try {
      try {
        await _storage?.clearIapCaches();
      } finally {
        await stopBackgroundService?.call();
      }
    } finally {
      _finishSpan(_connectAwaitSpan, status: const SpanStatus.cancelled());
      _connectAwaitSpan = null;
      _finishSpan(_connectTransaction, status: const SpanStatus.cancelled());
      _connectTransaction = null;
      _status = XmppStatus.disconnected;
      _errorMessage = null;
      // Note: deliberately does NOT clear _pendingCertificate here. The
      // normal connection-failure path (_recoverFailedConnection) calls
      // disconnect() right after onUntrustedCertificate has populated it,
      // so clearing it here would wipe the prompt before the user ever
      // sees it. It is cleared explicitly at the start of connect() and by
      // [trustPendingCertificateAndRetry]/[rejectPendingCertificate].
      notifyListeners();
    }
  }

  /// Clears recoverable local data as well as connection state. Account
  /// settings and saved passwords remain available for the next login.
  Future<void> emptyCache() async {
    await disconnect();
    final storage = _storage;
    if (storage != null) {
      await storage.clearRoster();
      await storage.clearBookmarks();
      await storage.storeMessagesForJid('', const []);
      await storage.clearRoomMessages();
      await storage.clearAvatars();
      await storage.clearVcardAvatars();
      await storage.clearEntityCaps();
      await storage.clearFastTokens();
      await storage.clearIapCaches();
    }
    clearCache(persist: false);
    await storage?.storeRosterVersion(null);
    await storage?.clearDisplayedSync();
  }

  /// XEP-0484: primes [account] with the FAST credentials persisted for
  /// [bareJid] (if any) and installs the callback that keeps the persisted
  /// copy up to date.
  ///
  /// Seeding lets the very first connection of a session authenticate with the
  /// token instead of the password. If the server rejects the token the SASL
  /// layer clears it and falls back to SCRAM, and the callback removes the
  /// stale token from storage as well.
  void _seedFastToken(XmppAccountSettings account, String bareJid) {
    final storage = _storage;
    if (storage == null) {
      return;
    }
    final stored = storage.loadFastToken(bareJid);
    if (stored != null && stored.mechanism != null) {
      account.fastToken = stored.token;
      account.fastTokenCount = stored.count;
      account.fastTokenExpiry = stored.expiry;
      account.fastMechanism = stored.mechanism;
      debugPrint(
        'XMPP FAST: using stored token for $bareJid '
        '(mechanism=${stored.mechanism} expiry=${stored.expiry})',
      );
    }
    account.persistFastCounter = (updated) async {
      final token = updated.fastToken;
      if (token == null) throw StateError('No FAST token');
      await storage.storeFastToken(
        bareJid,
        FastTokenRecord(
          token: token,
          count: updated.fastTokenCount,
          expiry: updated.fastTokenExpiry,
          mechanism: updated.fastMechanism,
        ),
      );
    };
    account.onFastCredentialsChanged = (updated) {
      final token = updated.fastToken;
      if (token == null || token.isEmpty) {
        unawaited(storage.clearFastToken(bareJid));
        return;
      }
      unawaited(
        storage.storeFastToken(
          bareJid,
          FastTokenRecord(
            token: token,
            count: updated.fastTokenCount,
            expiry: updated.fastTokenExpiry,
            mechanism: updated.fastMechanism,
          ),
        ),
      );
    };
  }

  void _seedIapCache(XmppAccountSettings account, String bareJid) {
    final cached = _storage?.loadIapCache(bareJid);
    if (cached == null) return;
    account
      ..iapConfigVersionScheme = cached.configVersionScheme
      ..iapConfigVersionValue = cached.configVersion
      ..sasl2CachedMechanisms = cached.sasl2Mechanisms
      ..sasl2LastMechanism = cached.lastMechanism
      ..sasl2CachedBind2Features = cached.bind2Features
      ..sasl2CachedFastMechanisms = cached.fastMechanisms
      ..sasl2CachedFastTls0Rtt = cached.fastTls0Rtt;
    debugPrint('XMPP IAP: restored cached config-version for $bareJid');
  }

  void _persistIapCache(XmppAccountSettings account, String bareJid) {
    final value = account.iapConfigVersionValue;
    final mechanisms = account.sasl2CachedMechanisms;
    final lastMechanism = account.sasl2LastMechanism;
    if (value == null || mechanisms == null || lastMechanism == null) return;
    unawaited(
      _storage?.storeIapCache(
        bareJid,
        IapCacheRecord(
          configVersion: value,
          configVersionScheme: account.iapConfigVersionScheme,
          sasl2Mechanisms: mechanisms,
          lastMechanism: lastMechanism,
          bind2Features: account.sasl2CachedBind2Features ?? const [],
          fastMechanisms: account.sasl2CachedFastMechanisms ?? const [],
          fastTls0Rtt: account.sasl2CachedFastTls0Rtt,
        ),
      ),
    );
  }

  void clearCache({bool persist = true}) {
    _locationTracker = LocationEventTracker();
    _contacts.clear();
    _bookmarks.clear();
    _messages.clear();
    _roomMessages.clear();
    _oldestRoomMamIdCursor.clear();
    _oldestRoomMamTimestamp.clear();
    _seededMessageJids.clear();
    _seededRoomMessageJids.clear();
    _rooms.clear();
    _roomOccupants.clear();
    _roomOccupantRealJids.clear();
    _roomOccupantDetails.clear();
    _roomSelfOccupantIds.clear();
    _mucDefaultConfigSent.clear();
    _mujiSessions.clear();
    _mujiSessions.clear();
    _presenceByBareJid.clear();
    _presenceByFullJid.clear();
    _lastSeenAt.clear();
    _serverNotFound.clear();
    _chatStates.clear();
    _roomHistoryCutoffAt.clear();
    _rosterVersion = null;
    _pepManager?.clearCache();
    _bookmarksManager?.clearCache();
    _vcardAvatarBytes.clear();
    _vcardAvatarState.clear();
    _vcardDisplayNames.clear();
    _vcardRequests.clear();
    _vcardUnavailable.clear();
    _mamCursorStore.clear();
    for (final timer in _mamCatchUpTimers.values) {
      timer.cancel();
    }
    _mamCatchUpTimers.clear();
    _roomJoinMamCursor.clear();
    _scopeLastMamId.clear();
    _scopeCatchUpComplete.clear();
    if (persist) {
      _messagePersistor?.call('', const []);
      _roomMessagePersistor?.call('', const []);
      _rosterPersistor?.call(const []);
      _bookmarkPersistor?.call(const []);
      _storage?.storeRosterVersion(null);
      _storage?.clearMamCursors();
    }
    _displayedStanzaIdByChat.clear();
    _displayedSyncPending.clear();
    _displayedAtByChat.clear();
    _controlMessageOutbox.clear();
    if (persist) _storage?.clearDisplayedSync();
    notifyListeners();
  }

  void selectChat(String? bareJid) {
    _activeChatBareJid = bareJid;
    if (bareJid != null && !isBookmark(bareJid)) {
      setMyChatState(bareJid, ChatState.ACTIVE);
      _requestMamOnOpen(bareJid);
      _sendDisplayedForChat(bareJid);
      _publishDisplayedState(bareJid);
    }
    if (bareJid != null && isBookmark(bareJid)) {
      // MAM catch-up for rooms is handled when we join the room (see
      // joinRoom), since a joined room already receives every message sent
      // since it joined. Re-requesting MAM here (i.e. on every UI switch to
      // an already-joined room) would be redundant and wasteful.
      final normalizedRoom = _bareJid(bareJid);
      _ensureRoom(normalizedRoom);
      // If we open a room chat that we haven't joined yet, try to join it
      // immediately. On success this also re-enables autojoin for the
      // bookmark (see the self-presence handling in _listenToMucEvents).
      if (_rooms[normalizedRoom]?.joined != true) {
        joinRoom(bareJid);
      }
      _publishDisplayedState(bareJid);
    }
    notifyListeners();
  }

  void requestOlderMessages(String bareJid) {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final mam = connection.getMamModule();
    if (!mam.enabled) {
      return;
    }
    final normalized = _bareJid(bareJid);
    _mamCoordinator.requestOlder(
      bareJid: normalized,
      isRoom: isBookmark(normalized),
      seeded: isBookmark(normalized)
          ? _seededRoomMessageJids.contains(normalized)
          : _seededMessageJids.contains(normalized),
      oldestMamId: isBookmark(normalized)
          ? _oldestRoomMamIdFor(normalized)
          : oldestMamIdFor(normalized),
      onDmInitialFallback: () => _requestMamInitial(normalized),
    );
  }

  void setRosterPersistor(void Function(List<ContactEntry> roster)? persistor) {
    _rosterPersistor = persistor;
  }

  void setIncomingMessageHandler(
    void Function(String bareJid, ChatMessage message)? handler,
  ) {
    _incomingMessageHandler = handler;
  }

  void setIncomingRoomMessageHandler(
    void Function(String roomJid, ChatMessage message)? handler,
  ) {
    _incomingRoomMessageHandler = handler;
  }

  void setIncomingCallHandler(void Function(CallSession session)? handler) {
    _incomingCallHandler = handler;
  }

  void setCallSessionEndedHandler(void Function(CallSession session)? handler) {
    _callSessionEndedHandler = handler;
  }

  void setBookmarkPersistor(
    void Function(List<ContactEntry> bookmarks)? persistor,
  ) {
    _bookmarkPersistor = persistor;
  }

  void setMessagePersistor(
    void Function(String bareJid, List<ChatMessage> messages)? persistor,
  ) {
    _messagePersistor = persistor;
  }

  void setRoomMessagePersistor(
    void Function(String roomJid, List<ChatMessage> messages)? persistor,
  ) {
    _roomMessagePersistor = persistor;
  }

  void seedRoster(List<ContactEntry> roster) {
    for (final entry in roster) {
      _ensureContact(
        entry.jid,
        name: entry.name,
        groups: entry.groups,
        subscriptionType: entry.subscriptionType,
      );
    }
  }

  void seedBookmarks(List<ContactEntry> bookmarks) {
    _bookmarks
      ..clear()
      ..addAll(
        bookmarks.map(
          (entry) =>
              entry.isBookmark ? entry : entry.copyWith(isBookmark: true),
        ),
      );
    notifyListeners();
  }

  void seedMessages(Map<String, List<ChatMessage>> messages) {
    for (final entry in messages.entries) {
      final bareJid = _bareJid(entry.key);
      _messages[bareJid] = List<ChatMessage>.from(entry.value);
      _seededMessageJids.add(bareJid);
      _ensureContact(bareJid);
      _applyDisplayedStateForChat(bareJid);
    }
    notifyListeners();
  }

  void seedRoomMessages(Map<String, List<ChatMessage>> messages) {
    for (final entry in messages.entries) {
      final roomJid = _bareJid(entry.key);
      _roomMessages[roomJid] = List<ChatMessage>.from(entry.value);
      _seededRoomMessageJids.add(roomJid);
      _ensureRoom(roomJid);
      _applyDisplayedStateForChat(roomJid);
    }
    notifyListeners();
  }

  Uint8List? avatarBytesFor(String bareJid) {
    final normalized = _bareJid(bareJid);
    final pepBytes = _pepManager?.avatarBytesFor(normalized);
    if (pepBytes != null) {
      return pepBytes;
    }
    // For MUC occupant JIDs (full JIDs with a resource/nick), check the full
    // JID first in the vCard cache — anonymous rooms cache avatars under the
    // full occupant JID because no real JID is available.
    final inputHasResource = bareJid != normalized;
    if (inputHasResource) {
      final occupantBytes = _vcardAvatarBytes[bareJid];
      if (occupantBytes != null) {
        return occupantBytes;
      }
      final occupantState = _vcardAvatarState[bareJid];
      if (occupantState == _vcardNoAvatar) {
        return null;
      }
      if (_lowBandwidthMode) return null;
      // Don't fall through to the bare-JID path — for MUC occupants the
      // bare JID is the room JID, not the occupant's identity.
      if (!_vcardRequests.contains(bareJid)) {
        _requestVcardAvatar(bareJid);
      }
      return null;
    }
    final vcardBytes = _vcardAvatarBytes[normalized];
    if (vcardBytes != null) {
      return vcardBytes;
    }
    final state = _vcardAvatarState[normalized];
    if (state == _vcardNoAvatar) {
      return null;
    }
    if (_lowBandwidthMode) return null;
    if (!_vcardRequests.contains(normalized)) {
      _requestVcardAvatar(normalized);
    }
    return null;
  }

  /// Sends a direct message with an optional inline XEP-0080 location.
  /// Locations cannot currently be sent when encryption is enabled.
  void sendMessage({
    required String toBareJid,
    required String text,
    ReplyReference? reply,
    GeoLocation? location,
  }) {
    if (isBookmark(toBareJid)) {
      _setError('Joining bookmarked rooms is not supported yet.');
      return;
    }
    final trimmed = text.trim().isEmpty && location != null
        ? locationMessageBody(location)
        : text.trim();
    if (trimmed.isEmpty && location == null) {
      return;
    }
    final connection = _connection;
    if (connection == null && _currentUserBareJid == null) {
      _setError('Not connected.');
      return;
    }
    final messageId = AbstractStanza.getRandomId();
    // XEP-0258: capture the staged label (if any) before building the
    // stanza, then clear it after sending - labels are per-outgoing-
    // message, not sticky.
    final pendingLabel = _pendingSecurityLabel[_bareJid(toBareJid)];
    final encryptionManager = _encryptionManager;
    if (encryptionManager != null &&
        encryptionManager.isEncryptionEnabled(_bareJid(toBareJid))) {
      if (location != null) {
        _setError('Sending locations in encrypted messages is not supported.');
        return;
      }
      // Encryption requires an async round-trip through the OMEMO2 backend
      // (X3DH/session setup can involve fetching peer bundles over PEP), so
      // this path is handled separately from the plaintext fast path below.
      unawaited(
        _sendEncryptedMessage(
          toBareJid: toBareJid,
          trimmed: trimmed,
          messageId: messageId,
          reply: reply,
          pendingLabel: pendingLabel,
          connection: connection,
          encryptionManager: encryptionManager,
        ),
      );
      return;
    }
    final stanza = _buildChatMessageStanza(
      toBareJid: toBareJid,
      messageId: messageId,
      body: trimmed,
      reply: reply,
    );
    if (location != null) {
      stanza.addChild(location.toXmppElement());
    }
    _writeOrQueueMessage(stanza);
    if (pendingLabel != null) {
      setPendingSecurityLabel(toBareJid, null);
    }
    final sender =
        _currentUserBareJid ?? connection?.fullJid.userAtDomain ?? '';
    if (sender.isNotEmpty) {
      _addMessage(
        bareJid: toBareJid,
        from: sender,
        to: toBareJid,
        body: trimmed,
        rawXml: _serializeStanza(stanza),
        outgoing: true,
        timestamp: DateTime.now(),
        messageId: messageId,
        replyToId: reply?.id,
        replyToJid: reply?.toJid,
        replyFallback: reply?.fallback,
        securityLabelText: pendingLabel?.info.text,
        securityLabelFgColor: pendingLabel?.info.fgColor,
        securityLabelBgColor: pendingLabel?.info.bgColor,
        securityLabelIsFallback: false,
        locallyOriginated: true,
      );
    }
    final chatManager = _chatManager;
    if (chatManager != null) {
      final jid = Jid.fromFullJid(toBareJid);
      final chat = chatManager.getChat(jid);
      _ensureChatSubscription(chat);
      chat.myState = ChatState.ACTIVE;
    }
  }

  /// OMEMO2 (or future E2EE protocol) send path for [sendMessage]: encrypts
  /// [trimmed] via [encryptionManager], attaches the resulting `<encrypted/>`
  /// element (plus a XEP-0420 fallback `<body/>` for non-supporting clients)
  /// to the outgoing stanza, then records the message locally with its
  /// plaintext body (since we already know it) tagged with the protocol id.
  Future<void> _sendEncryptedMessage({
    required String toBareJid,
    required String trimmed,
    required String messageId,
    required ReplyReference? reply,
    required ({XmppElement element, SecurityLabelInfo info})? pendingLabel,
    required Connection? connection,
    required EncryptionManager encryptionManager,
  }) async {
    String? protocolId;
    EncryptedPayload? payload;
    String? encryptError;
    try {
      payload = await encryptionManager.encryptForSend(
        _bareJid(toBareJid),
        trimmed,
      );
      protocolId = encryptionProtocolId(
        encryptionManager.protocolFor(_bareJid(toBareJid)),
      );
    } catch (error) {
      encryptError = '$error';
      Log.w('XmppService', 'Failed to encrypt outgoing message: $error');
    }
    if (payload == null) {
      // Encryption is turned on for this conversation, so the user
      // explicitly asked for this message to be protected. Previously we
      // fell back to sending `trimmed` as a plaintext <body/> whenever
      // encryption failed (e.g. no trusted/enabled device known for the
      // recipient) -- silently defeating the user's choice and leaking
      // the message in the clear. Instead, surface the failure locally
      // (as an "undecryptable"-style placeholder with encryptionError
      // set) and do not write anything to the wire at all.
      final sender =
          _currentUserBareJid ?? connection?.fullJid.userAtDomain ?? '';
      if (sender.isNotEmpty) {
        _addMessage(
          bareJid: toBareJid,
          from: sender,
          to: toBareJid,
          body: trimmed,
          rawXml: '',
          outgoing: true,
          timestamp: DateTime.now(),
          messageId: messageId,
          replyToId: reply?.id,
          replyToJid: reply?.toJid,
          replyFallback: reply?.fallback,
          securityLabelText: pendingLabel?.info.text,
          securityLabelFgColor: pendingLabel?.info.fgColor,
          securityLabelBgColor: pendingLabel?.info.bgColor,
          securityLabelIsFallback: false,
          locallyOriginated: true,
          encryptionProtocol: null,
          encryptionError:
              'Failed to encrypt outgoing message, not sent: '
              '${encryptError ?? 'unknown error'}',
        );
      }
      // Deliberately not calling _setError here: that flips the app's
      // global connection status to XmppStatus.error, which would
      // misleadingly suggest the whole connection/session is broken (and
      // could trip reconnect logic) just because a single message to one
      // contact couldn't be encrypted. The failure is instead surfaced
      // locally on the message itself (via encryptionError above) and in
      // the log.
      Log.w(
        'XmppService',
        'Not sending message to $toBareJid in the clear after encryption '
            'failure (encryption is enabled for this conversation).',
      );
      return;
    }
    final stanza = _buildChatMessageStanza(
      toBareJid: toBareJid,
      messageId: messageId,
      body: payload.fallbackBody ?? trimmed,
      reply: reply,
    );
    stanza.addChild(payload.element);
    _writeOrQueueMessage(stanza);
    if (pendingLabel != null) {
      setPendingSecurityLabel(toBareJid, null);
    }
    final sender =
        _currentUserBareJid ?? connection?.fullJid.userAtDomain ?? '';
    if (sender.isNotEmpty) {
      _addMessage(
        bareJid: toBareJid,
        from: sender,
        to: toBareJid,
        body: trimmed,
        rawXml: _serializeStanza(stanza),
        outgoing: true,
        timestamp: DateTime.now(),
        messageId: messageId,
        replyToId: reply?.id,
        replyToJid: reply?.toJid,
        replyFallback: reply?.fallback,
        securityLabelText: pendingLabel?.info.text,
        securityLabelFgColor: pendingLabel?.info.fgColor,
        securityLabelBgColor: pendingLabel?.info.bgColor,
        securityLabelIsFallback: false,
        locallyOriginated: true,
        encryptionProtocol: protocolId,
        encryptionError: null,
        // We composed this message ourselves, so the plaintext is already
        // known with certainty. Recording it separately from [body] means
        // a later MAM catch-up/carbon replay of this exact outgoing
        // stanza -- which never re-attempts decryption and only ever sees
        // the wire-level XEP-0380 fallback body -- cannot clobber it (see
        // the merge logic in [_addMessage]), fixing outgoing messages
        // reverting to that fallback text after an app restart.
        plaintext: trimmed,
      );
    }
    final chatManager = _chatManager;
    if (chatManager != null) {
      final jid = Jid.fromFullJid(toBareJid);
      final chat = chatManager.getChat(jid);
      _ensureChatSubscription(chat);
      chat.myState = ChatState.ACTIVE;
    }
  }

  void _writeOrQueueMessage(MessageStanza stanza) {
    final connection = _connection;
    if (isConnected && connection != null) {
      connection.writeStanza(stanza);
      return;
    }
    _pendingMessages.add(stanza);
    Log.i('XmppService', 'Queued message while reconnecting id=${stanza.id}');
  }

  void _flushPendingMessages(Connection connection) {
    if (_pendingMessages.isEmpty) return;
    final pending = List<MessageStanza>.of(_pendingMessages);
    _pendingMessages.clear();
    for (final stanza in pending) {
      stanza.fromJid ??= connection.fullJid;
      connection.writeStanza(stanza);
    }
    Log.i(
      'XmppService',
      'Sent ${pending.length} message(s) queued during reconnection',
    );
  }

  void editMessage({
    required String toBareJid,
    required String replaceId,
    required String text,
  }) {
    final connection = _connection;
    if (connection == null) {
      _setError('Not connected.');
      return;
    }
    final trimmed = text.trim();
    if (trimmed.isEmpty || replaceId.isEmpty) {
      return;
    }
    final stanza = MessageStanza(
      AbstractStanza.getRandomId(),
      MessageStanzaType.CHAT,
    );
    stanza.toJid = Jid.fromFullJid(toBareJid);
    stanza.fromJid = connection.fullJid;
    stanza.body = trimmed;
    stanza.addChild(_buildReplaceElement(replaceId));
    final receiptRequest = XmppElement()..name = 'request';
    receiptRequest.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:receipts'));
    stanza.addChild(receiptRequest);
    final markable = XmppElement()..name = 'markable';
    markable.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:chat-markers:0'));
    stanza.addChild(markable);
    connection.writeStanza(stanza);
    final sender = _currentUserBareJid ?? connection.fullJid.userAtDomain;
    if (sender.isNotEmpty) {
      _applyMessageCorrection(
        bareJid: toBareJid,
        sender: sender,
        replaceId: replaceId,
        newBody: trimmed,
        oobUrl: null,
        rawXml: _serializeStanza(stanza),
        timestamp: DateTime.now(),
      );
    }
  }

  // XEP-0424: a placeholder body shown to clients that don't support
  // message retraction, per the "legacy clients" fallback recommended by
  // the spec, alongside the XEP-0428 `<fallback/>` marker so compliant
  // clients know to hide it.
  static const String _retractionFallbackBody =
      'This person attempted to retract a previous message, but it is '
      'unsupported by your client.';

  // XEP-0424: sends an outgoing retraction for our own 1:1 message
  // [retractId] (its origin-id/messageId), then immediately applies it
  // locally so the UI reflects the retraction without waiting for a
  // server echo/carbon.
  void retractMessage({required String toBareJid, required String retractId}) {
    final connection = _connection;
    if (connection == null) {
      _setError('Not connected.');
      return;
    }
    if (retractId.isEmpty) {
      return;
    }
    final stanza = MessageStanza(
      AbstractStanza.getRandomId(),
      MessageStanzaType.CHAT,
    );
    stanza.toJid = Jid.fromFullJid(toBareJid);
    stanza.fromJid = connection.fullJid;
    stanza.body = _retractionFallbackBody;
    stanza.addChild(_buildRetractElement(retractId));
    stanza.addChild(
      _buildFallbackElement(
        start: 0,
        end: _retractionFallbackBody.runes.length,
        forNamespace: _retractNamespace,
      ),
    );
    connection.writeStanza(stanza);
    final sender = _currentUserBareJid ?? connection.fullJid.userAtDomain;
    if (sender.isNotEmpty) {
      _applyMessageRetraction(
        bareJid: toBareJid,
        sender: sender,
        retractId: retractId,
        timestamp: DateTime.now(),
      );
    }
  }

  // XEP-0424: sends an outgoing retraction for our own message [retractId]
  // in room [roomJid], then immediately applies it locally, mirroring
  // [retractMessage]. Callers (see main.dart) pass the message's
  // XEP-0359 stanza-id here, as the spec requires for MUC, falling back
  // to the stanza id attribute only when no stanza-id is known yet.
  void retractRoomMessage({
    required String roomJid,
    required String retractId,
  }) {
    final connection = _connection;
    if (connection == null) {
      _setError('Not connected.');
      return;
    }
    if (retractId.isEmpty) {
      return;
    }
    final normalized = _bareJid(roomJid);
    final stanza = MessageStanza(
      AbstractStanza.getRandomId(),
      MessageStanzaType.GROUPCHAT,
    );
    stanza.toJid = Jid.fromFullJid(normalized);
    stanza.body = _retractionFallbackBody;
    stanza.addChild(_buildRetractElement(retractId));
    stanza.addChild(
      _buildFallbackElement(
        start: 0,
        end: _retractionFallbackBody.runes.length,
        forNamespace: _retractNamespace,
      ),
    );
    connection.writeStanza(stanza);
    final nick = _roomNickFor(normalized);
    _applyRoomMessageRetraction(
      roomJid: normalized,
      sender: nick,
      retractId: retractId,
      timestamp: DateTime.now(),
      senderOccupantId: _roomSelfOccupantIds[normalized],
    );
  }

  void setMyChatState(String bareJid, ChatState state) {
    final chatManager = _chatManager;
    if (chatManager == null) {
      return;
    }
    final chat = chatManager.getChat(Jid.fromFullJid(bareJid));
    chat.myState = state;
  }

  void addManualContact(String bareJid) {
    final normalized = _bareJid(bareJid);
    if (normalized.isEmpty) {
      return;
    }
    upsertRosterContact(normalized);
    selectChat(normalized);
  }

  Future<bool> upsertRosterContact(
    String bareJid, {
    String? name,
    List<String>? groups,
  }) async {
    final connection = _connection;
    if (connection == null) {
      return false;
    }
    final normalized = _bareJid(bareJid);
    if (normalized.isEmpty) {
      return false;
    }
    final buddy = Buddy(Jid.fromFullJid(normalized));
    if (name != null && name.trim().isNotEmpty) {
      buddy.name = name.trim();
    }
    if (groups != null && groups.isNotEmpty) {
      buddy.groups = groups;
    }
    final rosterManager = RosterManager.getInstance(connection);
    final result = await rosterManager.addRosterItem(buddy);
    if (result.type == IqStanzaType.ERROR) {
      return false;
    }
    final existingIndex = _contacts.indexWhere(
      (entry) => entry.jid == normalized,
    );
    if (existingIndex == -1) {
      _contacts.add(
        ContactEntry(
          jid: normalized,
          name: buddy.name,
          groups: buddy.groups,
          subscriptionType: null,
        ),
      );
    } else {
      final existing = _contacts[existingIndex];
      _contacts[existingIndex] = existing.copyWith(
        name: buddy.name ?? existing.name,
        groups: buddy.groups.isNotEmpty ? buddy.groups : existing.groups,
      );
    }
    _contacts.sort((a, b) => a.displayName.compareTo(b.displayName));
    notifyListeners();
    _rosterPersistor?.call(List.unmodifiable(_contacts));
    _requestVcardDetails(
      normalized,
      preferName: name == null || name.trim().isEmpty,
    );
    return true;
  }

  Future<bool> removeRosterContact(String bareJid) async {
    final connection = _connection;
    if (connection == null) {
      return false;
    }
    final normalized = _bareJid(bareJid);
    if (normalized.isEmpty) {
      return false;
    }
    final buddy = Buddy(Jid.fromFullJid(normalized));
    final rosterManager = RosterManager.getInstance(connection);
    final result = await rosterManager.removeRosterItem(buddy);
    if (result.type == IqStanzaType.ERROR) {
      return false;
    }
    _contacts.removeWhere((entry) => entry.jid == normalized);
    _expungeDirectContactData(normalized);
    notifyListeners();
    _rosterPersistor?.call(List.unmodifiable(_contacts));
    return true;
  }

  /// Drops all local state associated with a removed one-to-one contact.
  ///
  /// Room history is deliberately stored separately and is not touched. This
  /// lets an address entered as a person by mistake later become a room
  /// without reviving the old direct conversation.
  void _expungeDirectContactData(String bareJid) {
    final normalized = _bareJid(bareJid);
    _messages.remove(normalized);
    _seededMessageJids.remove(normalized);
    _messagePersistor?.call(normalized, const []);
    if (_activeChatBareJid == normalized) {
      _activeChatBareJid = null;
    }
    _presenceByBareJid.remove(normalized);
    _presenceByFullJid.removeWhere((jid, _) => _bareJid(jid) == normalized);
    _lastSeenAt.remove(normalized);
    _serverNotFound.remove(normalized);
    _chatStates.remove(normalized);
    _lastDisplayedMarkerIdByChat.remove(normalized);
    _displayedStanzaIdByChat.remove(normalized);
    _displayedAtByChat.remove(normalized);
    _displayedSyncPending.remove(normalized);
    _storage?.storeDisplayedSync(Map.from(_displayedStanzaIdByChat));
    _storage?.storeDisplayedSyncTimestamps(Map.from(_displayedAtByChat));
    _storage?.storeDisplayedSyncPending(Map.from(_displayedSyncPending));
    _vcardAvatarBytes.remove(normalized);
    _vcardAvatarState.remove(normalized);
    _vcardDisplayNames.remove(normalized);
    _storage?.removeVcardAvatar(normalized);
    _storage?.removeVcardAvatarState(normalized);
    _pepManager?.removeContact(normalized);
    final dmScope = _mamScopeKey(normalized, isRoom: false);
    _mamCatchUpTimers.remove(dmScope)?.cancel();
    _mamCursorStore.remove(dmScope);
  }

  @visibleForTesting
  void expungeDirectContactDataForTesting(String bareJid) {
    _contacts.removeWhere((entry) => entry.jid == _bareJid(bareJid));
    _expungeDirectContactData(bareJid);
    notifyListeners();
  }

  Future<bool> upsertBookmark(ContactEntry bookmark) async {
    final manager = _bookmarksManager;
    if (manager == null) {
      return false;
    }
    await manager.upsertBookmark(bookmark);
    return true;
  }

  Future<bool> removeBookmark(String roomJid) async {
    final manager = _bookmarksManager;
    if (manager == null) {
      return false;
    }
    await manager.removeBookmark(_bareJid(roomJid));
    return true;
  }

  /// Updates the MUC notification settings for [roomJid]'s bookmark and
  /// republishes it via PEP so it is synchronized to the user's other
  /// clients.
  Future<bool> setMucNotifySettings(
    String roomJid,
    MucNotifySettings settings,
  ) async {
    final manager = _bookmarksManager;
    if (manager == null) {
      return false;
    }
    await manager.setMucNotifySettings(_bareJid(roomJid), settings);
    return true;
  }

  Future<bool> blockContact(String bareJid) async {
    final normalized = _bareJid(bareJid);
    if (normalized.isEmpty) {
      return false;
    }
    if (_blockingSupported) {
      final success = await _sendBlock(normalized);
      if (success) {
        _blockedJids.add(normalized);
        notifyListeners();
      }
      return success;
    }
    _blockedJids.add(normalized);
    return _applyBlockList();
  }

  Future<bool> unblockContact(String bareJid) async {
    final normalized = _bareJid(bareJid);
    if (normalized.isEmpty) {
      return false;
    }
    if (_blockingSupported) {
      final success = await _sendUnblock(normalized);
      if (success) {
        _blockedJids.remove(normalized);
        notifyListeners();
      }
      return success;
    }
    _blockedJids.remove(normalized);
    return _applyBlockList();
  }

  // Only an already-joined room should suppress a new invite: a bookmark
  // without an active join (e.g. autojoin failed, or the room was bookmarked
  // on another device) still warrants surfacing the invite to the user.
  bool _isJoinedRoom(String roomJid) {
    return _rooms[roomJid]?.joined ?? false;
  }

  void _notePendingRoomInvite({
    required String roomJid,
    String? inviterJid,
    String? reason,
    String? password,
    required bool mediated,
  }) {
    final normalized = _bareJid(roomJid);
    if (normalized.isEmpty ||
        _isJoinedRoom(normalized) ||
        _pendingRoomInvites.containsKey(normalized)) {
      return;
    }
    _pendingRoomInvites[normalized] = PendingRoomInvite(
      roomJid: normalized,
      inviterJid: inviterJid,
      reason: reason,
      password: password,
      mediated: mediated,
    );
    notifyListeners();
  }

  // Handles an incoming XEP-0249 direct invite, whether observed live,
  // replayed from a XEP-0313 MAM catch-up, or mirrored by a XEP-0280
  // Carbon - none of those sources are filtered out, so an invite received
  // while this device was offline is still surfaced once MAM catch-up
  // replays it.
  void _handleDirectInvite(String inviterJid, MucDirectInvite invite) {
    _notePendingRoomInvite(
      roomJid: invite.roomJid,
      inviterJid: inviterJid,
      reason: invite.reason,
      password: invite.password,
      mediated: false,
    );
  }

  @visibleForTesting
  void handleDirectInviteForTesting(String inviterJid, MucDirectInvite invite) {
    _handleDirectInvite(inviterJid, invite);
  }

  @visibleForTesting
  void markRoomJoinedForTesting(String roomJid) {
    final normalized = _bareJid(roomJid);
    final existing = _rooms[normalized] ?? RoomEntry(roomJid: normalized);
    _rooms[normalized] = existing.copyWith(joined: true);
  }

  @visibleForTesting
  void handleMediatedInviteForTesting(
    MessageStanza stanza,
    MucMediatedInvite invite,
  ) {
    _handleMediatedInvite(stanza, invite);
  }

  /// Accepts a pending invitation: bookmarks the room (XEP-0402), joins it
  /// with the invite password if any, and drops the temporary entry.
  Future<bool> acceptRoomInvite(String roomJid) async {
    final normalized = _bareJid(roomJid);
    final invite = _pendingRoomInvites[normalized];
    if (invite == null) {
      return false;
    }
    final bookmark = ContactEntry(
      jid: normalized,
      name: invite.roomName,
      isBookmark: true,
      bookmarkNick: _roomNickFor(normalized),
      bookmarkPassword: invite.password,
      bookmarkAutoJoin: true,
    );
    if (!await upsertBookmark(bookmark)) {
      _setError('Failed to save bookmark.');
      return false;
    }
    _pendingRoomInvites.remove(normalized);
    joinRoom(normalized, password: invite.password);
    notifyListeners();
    return true;
  }

  /// Discards a pending invitation without bookmarking or joining. For
  /// mediated invites a XEP-0045 decline is relayed back via the room.
  void declineRoomInvite(String roomJid) {
    final normalized = _bareJid(roomJid);
    final invite = _pendingRoomInvites.remove(normalized);
    if (invite == null) {
      return;
    }
    final connection = _connection;
    final inviter = invite.inviterJid;
    if (invite.mediated &&
        connection != null &&
        inviter != null &&
        inviter.isNotEmpty) {
      final stanza = MessageStanza(
        AbstractStanza.getRandomId(),
        MessageStanzaType.NORMAL,
      )..toJid = Jid.fromFullJid(normalized);
      final mucUser = XmppElement()..name = 'x';
      mucUser.addAttribute(
        XmppAttribute('xmlns', 'http://jabber.org/protocol/muc#user'),
      );
      final decline = XmppElement()..name = 'decline';
      decline.addAttribute(XmppAttribute('to', inviter));
      mucUser.addChild(decline);
      stanza.addChild(mucUser);
      connection.writeStanza(stanza);
    }
    notifyListeners();
  }

  void joinRoom(String roomJid, {String? nick, String? password}) {
    final muc = _mucManager;
    if (muc == null || _currentUserBareJid == null) {
      _setError('Not connected.');
      return;
    }
    final normalized = _bareJid(roomJid);
    final resolvedNick = (nick != null && nick.trim().isNotEmpty)
        ? nick.trim()
        : _roomNickFor(normalized);
    final resolvedPassword = (password != null && password.trim().isNotEmpty)
        ? password.trim()
        : _roomPasswordFor(normalized);
    final mucSpan = _startLinkedTransaction(
      'xmpp.muc.join',
      'xmpp.muc',
      _connectTransaction,
    );
    if (mucSpan != null) {
      mucSpan.setTag('xmpp.room', normalized);
      _mucJoinTransactions[normalized] = mucSpan;
    }
    // Snapshot the last known mam-id *before* sending the join stanza, so
    // the MAM catch-up cursor is anchored to what we knew prior to joining
    // and is unaffected by any live messages that arrive while the join
    // is in flight. Any such live messages are still safely merged into
    // cache by the normal de-dupe logic if they overlap the catch-up
    // results (see doc/mam-sync.md, "De-duplication strategy").
    final latestRoomMamId = _latestRoomMamIdFor(normalized);
    if (latestRoomMamId != null && latestRoomMamId.isNotEmpty) {
      _roomJoinMamCursor[normalized] = latestRoomMamId;
    }
    muc.joinRoom(
      Jid.fromFullJid(normalized),
      resolvedNick,
      password: resolvedPassword,
      // Suppress server-side MUC history on join; MAM is used for catch-up.
      suppressHistory: true,
    );
    final existing = _rooms[normalized] ?? RoomEntry(roomJid: normalized);
    // Clear any prior join error when a new join attempt starts.
    _rooms[normalized] = existing.copyWith(
      joined: true,
      nick: resolvedNick,
      clearJoinError: true,
    );
    notifyListeners();
    final latestRoomTs = _latestRoomTimestamp(normalized);
    _roomHistoryCutoffAt[normalized] = latestRoomTs ?? DateTime.now();
    if (latestRoomMamId != null && latestRoomMamId.isNotEmpty) {
      _startMamCatchUp(normalized, isRoom: true);
    } else {
      _requestRoomMam(normalized, max: 25, before: '');
    }
    _roomLastTrafficAt[normalized] = DateTime.now();
    _roomLastPingAt.remove(normalized);
    _sendDirectedPresenceToRoom(normalized, resolvedNick);
  }

  void joinMujiRoom(String roomJid, {String? nick, String? password}) {
    joinRoom(roomJid, nick: nick, password: password);
    final normalized = _bareJid(roomJid);
    _mujiSessions.putIfAbsent(normalized, () => MujiSessionState());
    notifyListeners();
  }

  void leaveRoom(String roomJid) {
    final muc = _mucManager;
    final entry = _rooms[_bareJid(roomJid)];
    if (muc == null || entry == null || entry.nick == null) {
      return;
    }
    muc.leaveRoom(Jid.fromFullJid(entry.roomJid), entry.nick!);
    _rooms[entry.roomJid] = entry.copyWith(joined: false);
    _roomOccupants.remove(entry.roomJid);
    _roomOccupantDetails.remove(entry.roomJid);
    _roomOccupantRealJids.removeWhere(
      (occupantJid, _) => occupantJid.startsWith('${entry.roomJid}/'),
    );
    _roomSelfOccupantIds.remove(entry.roomJid);
    notifyListeners();
  }

  void leaveMujiRoom(String roomJid) {
    leaveRoom(roomJid);
    _mujiSessions.remove(_bareJid(roomJid));
    notifyListeners();
  }

  /// Sends a room message with an optional inline XEP-0080 location.
  void sendRoomMessage(
    String roomJid,
    String text, {
    ReplyReference? reply,
    GeoLocation? location,
  }) {
    if (_mucManager == null && _currentUserBareJid == null) {
      _setError('Not connected.');
      return;
    }
    final trimmed = text.trim().isEmpty && location != null
        ? locationMessageBody(location)
        : text.trim();
    if (trimmed.isEmpty && location == null) {
      return;
    }
    final normalized = _bareJid(roomJid);
    final messageId = AbstractStanza.getRandomId();
    final payloadBody = _buildReplyBody(reply, trimmed);
    final stanza = MessageStanza(messageId, MessageStanzaType.GROUPCHAT);
    stanza.toJid = Jid.fromFullJid(normalized);
    stanza.body = payloadBody;
    if (location != null) {
      stanza.addChild(location.toXmppElement());
    }
    if (reply != null) {
      stanza.addChild(_buildReplyElement(reply));
      stanza.addChild(
        _buildFallbackElement(
          start: 0,
          end: reply.fallback.runes.length,
          forNamespace: _replyNamespace,
        ),
      );
    }
    // XEP-0258: attach a deep copy of the staged label (if any), then
    // clear it after sending - labels are per-outgoing-message, not
    // sticky.
    final pendingLabel = _pendingSecurityLabel[normalized];
    if (pendingLabel != null) {
      stanza.addChild(_deepCopyElement(pendingLabel.element));
    }
    _writeOrQueueMessage(stanza);
    if (pendingLabel != null) {
      setPendingSecurityLabel(normalized, null);
    }
    final rawXml = _serializeStanza(stanza);
    final nick = _roomNickFor(normalized);
    final now = DateTime.now();
    final existingRoom = _rooms[normalized] ?? RoomEntry(roomJid: normalized);
    _rooms[normalized] = existingRoom.copyWith(lastOwnMessageAt: now);
    _addRoomMessage(
      roomJid: normalized,
      from: nick,
      body: trimmed,
      rawXml: rawXml,
      outgoing: true,
      timestamp: now,
      messageId: messageId,
      replyToId: reply?.id,
      replyToJid: reply?.toJid,
      replyFallback: reply?.fallback,
      securityLabelText: pendingLabel?.info.text,
      securityLabelFgColor: pendingLabel?.info.fgColor,
      securityLabelBgColor: pendingLabel?.info.bgColor,
      securityLabelIsFallback: false,
      locallyOriginated: true,
    );
  }

  void editRoomMessage({
    required String roomJid,
    required String replaceId,
    required String text,
  }) {
    final connection = _connection;
    if (connection == null) {
      _setError('Not connected.');
      return;
    }
    final trimmed = text.trim();
    if (trimmed.isEmpty || replaceId.isEmpty) {
      return;
    }
    final normalized = _bareJid(roomJid);
    final stanza = MessageStanza(
      AbstractStanza.getRandomId(),
      MessageStanzaType.GROUPCHAT,
    );
    stanza.toJid = Jid.fromFullJid(normalized);
    stanza.body = trimmed;
    stanza.addChild(_buildReplaceElement(replaceId));
    connection.writeStanza(stanza);
    final rawXml = _serializeStanza(stanza);
    final nick = _roomNickFor(normalized);
    _applyRoomMessageCorrection(
      roomJid: normalized,
      sender: nick,
      replaceId: replaceId,
      newBody: trimmed,
      oobUrl: null,
      rawXml: rawXml,
      timestamp: DateTime.now(),
      senderOccupantId: _roomSelfOccupantIds[normalized],
    );
  }

  Future<String?> inviteToRoom({
    required String roomJid,
    required String inviteeJid,
    String? reason,
  }) async {
    final connection = _connection;
    if (connection == null || _currentUserBareJid == null) {
      return 'Not connected.';
    }
    final normalizedRoom = _bareJid(roomJid);
    final normalizedInvitee = _bareJid(inviteeJid);
    if (normalizedRoom.isEmpty || normalizedInvitee.isEmpty) {
      return 'Invalid JID.';
    }
    final inviteReason = reason?.trim();
    final invitePassword = _roomPasswordFor(normalizedRoom);

    final directId = AbstractStanza.getRandomId();
    final directStanza = buildMucDirectInviteStanza(
      id: directId,
      inviteeJid: normalizedInvitee,
      roomJid: normalizedRoom,
      reason: inviteReason,
      password: invitePassword,
    );
    connection.writeStanza(directStanza);

    final rawXml = _serializeStanza(directStanza);
    _addMessage(
      bareJid: normalizedInvitee,
      from: _currentUserBareJid ?? '',
      to: normalizedInvitee,
      body: '',
      rawXml: rawXml,
      outgoing: true,
      timestamp: DateTime.now(),
      messageId: directId,
      inviteRoomJid: normalizedRoom,
      inviteReason: inviteReason,
      invitePassword: invitePassword,
      locallyOriginated: true,
    );

    final roomEntry = _rooms[normalizedRoom];
    if (roomEntry != null && roomEntry.joined) {
      final mediatedId = AbstractStanza.getRandomId();
      final mediated = MessageStanza(mediatedId, MessageStanzaType.NORMAL);
      mediated.toJid = Jid.fromFullJid(normalizedRoom);
      final mucUser = XmppElement()..name = 'x';
      mucUser.addAttribute(
        XmppAttribute('xmlns', 'http://jabber.org/protocol/muc#user'),
      );
      final invite = XmppElement()..name = 'invite';
      invite.addAttribute(XmppAttribute('to', normalizedInvitee));
      if (inviteReason != null && inviteReason.isNotEmpty) {
        final reasonElement = XmppElement()..name = 'reason';
        reasonElement.textValue = inviteReason;
        invite.addChild(reasonElement);
      }
      if (invitePassword != null && invitePassword.isNotEmpty) {
        final password = XmppElement()..name = 'password';
        password.textValue = invitePassword;
        invite.addChild(password);
      }
      mucUser.addChild(invite);
      mediated.addChild(mucUser);
      connection.writeStanza(mediated);
    }

    return null;
  }

  Future<String?> sendFile({
    required String toBareJid,
    required Uint8List bytes,
    required String fileName,
    String? contentType,
  }) async {
    return _sendFileInternal(
      targetJid: toBareJid,
      bytes: bytes,
      fileName: fileName,
      contentType: contentType,
      isRoom: false,
    );
  }

  Future<String?> sendRoomFile({
    required String roomJid,
    required Uint8List bytes,
    required String fileName,
    String? contentType,
  }) async {
    return _sendFileInternal(
      targetJid: roomJid,
      bytes: bytes,
      fileName: fileName,
      contentType: contentType,
      isRoom: true,
    );
  }

  Future<String?> sendPhotoMessage({
    required String toBareJid,
    required Uint8List bytes,
    required String fileName,
    String? contentType,
    String? body,
  }) async {
    return _sendHttpUploadMessage(
      targetJid: toBareJid,
      bytes: bytes,
      fileName: fileName,
      contentType: contentType,
      isRoom: false,
      body: body,
      disposition: 'inline',
    );
  }

  Future<String?> sendRoomPhotoMessage({
    required String roomJid,
    required Uint8List bytes,
    required String fileName,
    String? contentType,
    String? body,
  }) async {
    return _sendHttpUploadMessage(
      targetJid: roomJid,
      bytes: bytes,
      fileName: fileName,
      contentType: contentType,
      isRoom: true,
      body: body,
      disposition: 'inline',
    );
  }

  Future<String?> _sendFileInternal({
    required String targetJid,
    required Uint8List bytes,
    required String fileName,
    required bool isRoom,
    String? contentType,
  }) async {
    if (bytes.isEmpty) {
      return 'File is empty.';
    }
    final connection = _connection;
    if (connection == null || _currentUserBareJid == null) {
      return 'Not connected.';
    }
    if (!isRoom && isBookmark(targetJid)) {
      return 'Not connected to the room.';
    }
    if (!isRoom) {
      final result = await _sendJingleFile(
        toBareJid: targetJid,
        bytes: bytes,
        fileName: fileName,
        contentType: contentType,
      );
      if (result.status == _JingleFileSendStatus.ok) {
        return null;
      }
      if (result.status == _JingleFileSendStatus.unsupported) {
        return _sendHttpUploadMessage(
          targetJid: targetJid,
          bytes: bytes,
          fileName: fileName,
          contentType: contentType,
          isRoom: false,
        );
      }
      return result.error ?? 'File transfer failed.';
    }
    return _sendHttpUploadMessage(
      targetJid: targetJid,
      bytes: bytes,
      fileName: fileName,
      contentType: contentType,
      isRoom: true,
    );
  }

  Future<String?> _sendHttpUploadMessage({
    required String targetJid,
    required Uint8List bytes,
    required String fileName,
    required bool isRoom,
    String? contentType,
    String? body,
    String disposition = 'attachment',
  }) async {
    if (bytes.isEmpty) {
      return 'File is empty.';
    }
    final connection = _connection;
    if (connection == null || _currentUserBareJid == null) {
      return 'Not connected.';
    }
    if (!isRoom && isBookmark(targetJid)) {
      return 'Not connected to the room.';
    }
    final uploadService = await _resolveHttpUploadServiceJid();
    if (uploadService == null) {
      return 'Server does not advertise HTTP upload.';
    }
    final slot = await _requestHttpUploadSlot(
      uploadService: uploadService,
      fileName: fileName,
      size: bytes.length,
      contentType: contentType,
    );
    if (slot == null) {
      return 'Unable to request an upload slot.';
    }
    final uploaded = await _uploadToSlot(
      slot: slot,
      bytes: bytes,
      contentType: contentType,
    );
    if (!uploaded) {
      return 'Upload failed.';
    }
    final normalized = _bareJid(targetJid);
    final messageId = AbstractStanza.getRandomId();
    final url = slot.getUrl.toString();
    final description = fileName.trim();
    final bodyText = (body != null && body.trim().isNotEmpty)
        ? body.trim()
        : url;
    // XEP-0300: sha-256 content hash of the uploaded bytes, carried in the
    // XEP-0446 file metadata so recipients can verify integrity.
    final hashBase64 = base64Encode(crypto.sha256.convert(bytes).bytes);
    final stanza = _buildOobMessageStanza(
      targetJid: normalized,
      messageId: messageId,
      url: url,
      description: description.isEmpty ? null : description,
      isRoom: isRoom,
      body: bodyText,
      mimeType: contentType,
      fileSize: bytes.length,
      disposition: disposition,
      hashBase64: hashBase64,
    );
    connection.writeStanza(stanza);
    final rawXml = _serializeStanza(stanza);
    final now = DateTime.now();
    if (isRoom) {
      final nick = _roomNickFor(normalized);
      _addRoomMessage(
        roomJid: normalized,
        from: nick,
        body: bodyText,
        rawXml: rawXml,
        outgoing: true,
        timestamp: now,
        messageId: messageId,
        oobUrl: url,
        oobDescription: description.isEmpty ? null : description,
        locallyOriginated: true,
      );
      return null;
    }

    final chatManager = _chatManager;
    if (chatManager == null) {
      return 'Not connected.';
    }
    final chat = chatManager.getChat(Jid.fromFullJid(normalized));
    _ensureChatSubscription(chat);
    _addMessage(
      bareJid: normalized,
      from: _currentUserBareJid ?? '',
      to: normalized,
      body: bodyText,
      rawXml: rawXml,
      oobUrl: url,
      oobDescription: description.isEmpty ? null : description,
      outgoing: true,
      timestamp: now,
      messageId: messageId,
      locallyOriginated: true,
    );
    chat.myState = ChatState.ACTIVE;
    return null;
  }

  // XEP-0491: share a new WebXDC widget (.xdc zip) as an OOB file offer
  // carrying a fresh <thread/> id that later state updates will reuse.
  Future<String?> sendWebxdcWidget({
    required String toBareJid,
    required Uint8List bytes,
    required String fileName,
    String? body,
    bool isRoom = false,
  }) async {
    if (bytes.isEmpty) {
      return 'File is empty.';
    }
    final connection = _connection;
    if (connection == null || _currentUserBareJid == null) {
      return 'Not connected.';
    }
    if (!isRoom && isBookmark(toBareJid)) {
      return 'Not connected to the room.';
    }
    final uploadService = await _resolveHttpUploadServiceJid();
    if (uploadService == null) {
      return 'Server does not advertise HTTP upload.';
    }
    final slot = await _requestHttpUploadSlot(
      uploadService: uploadService,
      fileName: fileName,
      size: bytes.length,
      contentType: webxdcMediaType,
    );
    if (slot == null) {
      return 'Unable to request an upload slot.';
    }
    final uploaded = await _uploadToSlot(
      slot: slot,
      bytes: bytes,
      contentType: webxdcMediaType,
    );
    if (!uploaded) {
      return 'Upload failed.';
    }
    final normalized = _bareJid(toBareJid);
    final messageId = AbstractStanza.getRandomId();
    final threadId = AbstractStanza.getRandomId();
    final url = slot.getUrl.toString();
    final description = fileName.trim();
    final bodyText = (body != null && body.trim().isNotEmpty)
        ? body.trim()
        : url;
    // XEP-0300: sha-256 content hash of the uploaded bytes, carried in the
    // XEP-0446 file metadata so recipients can verify integrity.
    final hashBase64 = base64Encode(crypto.sha256.convert(bytes).bytes);
    final stanza = _buildOobMessageStanza(
      targetJid: normalized,
      messageId: messageId,
      url: url,
      description: description.isEmpty ? null : description,
      isRoom: isRoom,
      body: bodyText,
      threadId: threadId,
      mimeType: webxdcMediaType,
      fileSize: bytes.length,
      // WebXDC widgets are shared "inline" - rendered as a mini-app
      // widget rather than offered as a downloadable attachment.
      disposition: 'inline',
      hashBase64: hashBase64,
    );
    connection.writeStanza(stanza);
    final rawXml = _serializeStanza(stanza);
    final now = DateTime.now();
    _webxdcBytesCache[threadId] = bytes;
    _webxdcBytesCache[url] = bytes;
    if (isRoom) {
      final nick = _roomNickFor(normalized);
      _addRoomMessage(
        roomJid: normalized,
        from: nick,
        body: bodyText,
        rawXml: rawXml,
        outgoing: true,
        timestamp: now,
        messageId: messageId,
        oobUrl: url,
        oobDescription: description.isEmpty ? null : description,
        webxdcThreadId: threadId,
        isWebxdcWidget: true,
        locallyOriginated: true,
      );
      return null;
    }
    final chatManager = _chatManager;
    if (chatManager == null) {
      return 'Not connected.';
    }
    final chat = chatManager.getChat(Jid.fromFullJid(normalized));
    _ensureChatSubscription(chat);
    _addMessage(
      bareJid: normalized,
      from: _currentUserBareJid ?? '',
      to: normalized,
      body: bodyText,
      rawXml: rawXml,
      oobUrl: url,
      oobDescription: description.isEmpty ? null : description,
      outgoing: true,
      timestamp: now,
      messageId: messageId,
      webxdcThreadId: threadId,
      isWebxdcWidget: true,
      locallyOriginated: true,
    );
    chat.myState = ChatState.ACTIVE;
    return null;
  }

  // XEP-0491: open (or reuse) a live hosted WebXDC session for [threadId].
  // Downloads the .xdc zip from [oobUrl] when not already cached.
  Future<WebxdcSession?> openWebxdcSession({
    required String threadId,
    required String oobUrl,
    required String chatBareJid,
    bool isRoom = false,
  }) async {
    if (threadId.isEmpty) {
      return null;
    }
    final existing = _webxdcSessions[threadId];
    if (existing != null) {
      return existing;
    }
    FlutterWebxdc.ensureInitialized();
    var bytes = _webxdcBytesCache[threadId] ?? _webxdcBytesCache[oobUrl];
    if (bytes == null || bytes.isEmpty) {
      try {
        final response = await http.get(Uri.parse(oobUrl));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          return null;
        }
        bytes = response.bodyBytes;
      } catch (_) {
        return null;
      }
      if (bytes.isEmpty) {
        return null;
      }
      _webxdcBytesCache[threadId] = bytes;
      _webxdcBytesCache[oobUrl] = bytes;
    }
    final selfBare = _currentUserBareJid ?? chatBareJid;
    final selfName =
        webxdcSelfName(
          nickname: selfBare.isEmpty ? null : displayNameFor(selfBare),
        ) ??
        '';
    final selfAddr = _webxdcSelfAddrFor(
      chatBareJid: chatBareJid,
      isRoom: isRoom,
      selfBare: selfBare,
    );
    try {
      final session = await WebxdcSession.open(
        xdcBytes: bytes,
        instanceId: threadId,
        selfAddr: selfAddr,
        selfName: selfName,
      );
      _webxdcSessions[threadId] = session;
      _webxdcSessionChatBareJids[threadId] = _bareJid(chatBareJid);
      _webxdcSessionIsRoom[threadId] = isRoom;
      _webxdcPeerSerials.putIfAbsent(threadId, () => <int>{});
      _webxdcUpdateSubs[threadId] = session.updates.listen((update) {
        _onLocalWebxdcUpdate(threadId: threadId, update: update);
      });
      _replayStoredWebxdcUpdates(
        threadId: threadId,
        chatBareJid: chatBareJid,
        isRoom: isRoom,
        session: session,
      );
      return session;
    } catch (_) {
      return null;
    }
  }

  // XEP-0491/XEP-0421: computes the `selfAddr` to inject into a hosted
  // widget - our occupant-id when [isRoom] and the room disclosed one via
  // presence, else the 1:1 `xmpp:<bare jid>` form.
  String _webxdcSelfAddrFor({
    required String chatBareJid,
    required bool isRoom,
    required String selfBare,
  }) {
    final occupantId = isRoom
        ? _roomSelfOccupantIds[_bareJid(chatBareJid)]
        : null;
    return webxdcSelfAddr(bareJid: selfBare, occupantId: occupantId);
  }

  // XEP-0491: dispose a hosted session opened via [openWebxdcSession].
  Future<void> closeWebxdcSession(String threadId) async {
    final sub = _webxdcUpdateSubs.remove(threadId);
    await sub?.cancel();
    final session = _webxdcSessions.remove(threadId);
    _webxdcSessionChatBareJids.remove(threadId);
    _webxdcSessionIsRoom.remove(threadId);
    _webxdcPeerSerials.remove(threadId);
    if (session != null) {
      try {
        await session.dispose();
      } catch (_) {}
    }
  }

  Future<String?> fallbackFileTransferToHttpUpload({
    required String transferId,
  }) async {
    final session = _fileTransfers[transferId];
    if (session == null || session.incoming) {
      return 'File transfer not available.';
    }
    final bytes = session.bytes;
    if (bytes == null || bytes.isEmpty) {
      return 'Original file bytes are no longer available.';
    }
    final result = await _sendHttpUploadMessage(
      targetJid: session.peerBareJid,
      bytes: bytes,
      fileName: session.fileName,
      contentType: session.fileMime,
      isRoom: false,
    );
    return result;
  }

  Future<_JingleFileSendResult> _sendJingleFile({
    required String toBareJid,
    required Uint8List bytes,
    required String fileName,
    String? contentType,
  }) async {
    final connection = _connection;
    final jingle = _jingleManager;
    if (connection == null || jingle == null || _currentUserBareJid == null) {
      return const _JingleFileSendResult(
        _JingleFileSendStatus.failed,
        'Not connected.',
      );
    }
    final normalized = _bareJid(toBareJid);
    if (normalized.isEmpty) {
      return const _JingleFileSendResult(
        _JingleFileSendStatus.failed,
        'Invalid JID.',
      );
    }
    final sid = AbstractStanza.getRandomId();
    final ibbSid = AbstractStanza.getRandomId();
    final offer = JingleFileTransferOffer(
      fileName: fileName,
      fileSize: bytes.length,
      mediaType: contentType,
    );
    final content = JingleContent(
      name: 'file',
      creator: 'initiator',
      fileOffer: offer,
      ibbTransport: JingleIbbTransport(
        sid: ibbSid,
        blockSize: _ibbDefaultBlockSize,
        stanza: 'iq',
      ),
    );
    final iq = jingle.buildSessionInitiate(
      to: Jid.fromFullJid(normalized),
      sid: sid,
      content: content,
      ibbSid: ibbSid,
      blockSize: _ibbDefaultBlockSize,
    );
    final session = _FileTransferSession.outgoing(
      sid: sid,
      peerBareJid: normalized,
      ibbSid: ibbSid,
      blockSize: _ibbDefaultBlockSize,
      fileName: fileName,
      fileSize: bytes.length,
      fileMime: contentType,
      bytes: bytes,
    );
    _fileTransfers[sid] = session;
    final transferSpan = _startLinkedTransaction(
      'xmpp.file_transfer',
      'xmpp.file',
      _connectTransaction,
    );
    if (transferSpan != null) {
      transferSpan.setTag('xmpp.direction', 'outgoing');
      _fileTransferTransactions[sid] = transferSpan;
    }
    _addFileTransferMessage(
      bareJid: normalized,
      session: session,
      outgoing: true,
      rawXml: _serializeStanza(iq),
      state: _fileTransferStateOffered,
    );
    final result = await _sendIqAndAwait(iq);
    if (result == null || result.type != IqStanzaType.RESULT) {
      _updateFileTransferMessage(
        bareJid: normalized,
        transferId: sid,
        state: _fileTransferStateFailed,
      );
      if (result != null && result.type == IqStanzaType.ERROR) {
        final condition = _iqErrorCondition(result);
        if (_isJingleUnsupportedError(condition)) {
          return const _JingleFileSendResult(_JingleFileSendStatus.unsupported);
        }
      }
      return const _JingleFileSendResult(
        _JingleFileSendStatus.failed,
        'Jingle session-initiate failed.',
      );
    }
    return const _JingleFileSendResult(_JingleFileSendStatus.ok);
  }

  Future<void> acceptFileTransfer({
    required String transferId,
    required String savePath,
  }) async {
    final session = _fileTransfers[transferId];
    if (session == null || !session.incoming) {
      return;
    }
    if (savePath.isEmpty) {
      await declineFileTransfer(transferId: transferId);
      return;
    }
    try {
      session.savePath = savePath;
      session.sink = File(savePath).openWrite();
    } catch (_) {
      _updateFileTransferMessage(
        bareJid: session.peerBareJid,
        transferId: transferId,
        state: _fileTransferStateFailed,
      );
      return;
    }
    final jingle = _jingleManager;
    if (jingle == null) {
      return;
    }
    final content = JingleContent(
      name: 'file',
      creator: 'initiator',
      fileOffer: JingleFileTransferOffer(
        fileName: session.fileName,
        fileSize: session.fileSize,
        mediaType: session.fileMime,
      ),
      ibbTransport: JingleIbbTransport(
        sid: session.ibbSid,
        blockSize: session.blockSize,
        stanza: 'iq',
      ),
    );
    final iq = jingle.buildSessionAccept(
      to: Jid.fromFullJid(session.peerBareJid),
      sid: session.sid,
      content: content,
      ibbSid: session.ibbSid,
      blockSize: session.blockSize,
    );
    final result = await _sendIqAndAwait(iq);
    if (result == null || result.type != IqStanzaType.RESULT) {
      _updateFileTransferMessage(
        bareJid: session.peerBareJid,
        transferId: transferId,
        state: _fileTransferStateFailed,
      );
      return;
    }
    _updateFileTransferMessage(
      bareJid: session.peerBareJid,
      transferId: transferId,
      state: _fileTransferStateAccepted,
    );
  }

  Future<void> declineFileTransfer({required String transferId}) async {
    final session = _fileTransfers[transferId];
    if (session == null) {
      return;
    }
    _updateFileTransferMessage(
      bareJid: session.peerBareJid,
      transferId: transferId,
      state: _fileTransferStateDeclined,
    );
    await _sendJingleTerminate(
      Jid.fromFullJid(session.peerBareJid),
      session.sid,
      'decline',
    );
    _finalizeTransfer(session);
  }

  void sendReaction({
    required String bareJid,
    required ChatMessage message,
    required String emoji,
    required bool isRoom,
  }) {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final trimmed = emoji.trim();
    if (trimmed.isEmpty) {
      return;
    }
    if (!_isLikelyEmoji(trimmed)) {
      return;
    }
    final targetId = reactionTargetIdForMessage(message, isRoom: isRoom);
    if (targetId == null || targetId.isEmpty) {
      return;
    }
    final normalizedJid = _bareJid(bareJid);
    final sender = isRoom
        ? _roomNickFor(normalizedJid)
        : (_currentUserBareJid ?? '');
    if (sender.isEmpty) {
      return;
    }
    final currentOwn = _ownReactionsFor(message, sender);
    final nextOwn = <String>{...currentOwn};
    final added = !nextOwn.remove(trimmed);
    if (added) {
      nextOwn.add(trimmed);
      _rememberRecentReactionEmoji(trimmed);
    }
    final outgoingReactions = nextOwn.toList()..sort();

    final stanza = MessageStanza(
      AbstractStanza.getRandomId(),
      isRoom ? MessageStanzaType.GROUPCHAT : MessageStanzaType.CHAT,
    );
    stanza.toJid = Jid.fromFullJid(normalizedJid);
    final reactions = XmppElement()..name = 'reactions';
    reactions.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:reactions:0'));
    reactions.addAttribute(XmppAttribute('id', targetId));
    for (final value in outgoingReactions) {
      final reaction = XmppElement()..name = 'reaction';
      reaction.textValue = value;
      reactions.addChild(reaction);
    }
    stanza.addChild(reactions);
    connection.writeStanza(stanza);

    if (isRoom) {
      _applyRoomReactionUpdate(
        normalizedJid,
        sender,
        targetId,
        outgoingReactions,
      );
    } else {
      _applyReactionUpdate(
        normalizedJid,
        sender,
        ReactionUpdate(targetId, outgoingReactions),
      );
    }
  }

  ReplyReference? buildReplyReference({
    required String chatJid,
    required ChatMessage message,
    required bool isRoom,
  }) {
    // For MUC rooms, XEP-0461 requires the stanza-id applied by the chatroom
    // (XEP-0359), not the stanza's own id attribute. Live groupchat messages
    // carry an explicit <stanza-id/> child, but messages delivered via MAM
    // catch-up (XEP-0313) often omit it because the MAM <result id="..."/>
    // *is* defined by XEP-0313 to equal the room's XEP-0359 stanza-id for a
    // MUC archive, so fall back to that id when the dedicated element is
    // missing. If neither is available we cannot build a valid reference.
    // For 1:1 chats, XEP-0461 requires the origin-id when present or the
    // stanza's id attribute otherwise. ChatMessage.messageId contains that
    // stanza attribute; a server-applied stanza-id is private to this user's
    // archive and must not be exposed to the peer.
    final candidateIds = isRoom
        ? [message.stanzaId, message.mamId]
        : [message.messageId];
    final targetId = candidateIds.whereType<String>().firstWhere(
      (id) => id.isNotEmpty,
      orElse: () => '',
    );
    if (targetId.isEmpty) {
      return null;
    }
    final normalized = _bareJid(chatJid);
    final toJid = isRoom
        ? '$normalized/${message.from}'
        : (message.outgoing
              ? (_currentUserBareJid ?? normalized)
              : _bareJid(message.from));
    final fallbackQuote = _buildReplyFallbackQuote(message.body);
    return ReplyReference(
      id: targetId,
      toJid: toJid,
      fallback: '$fallbackQuote\n\n',
    );
  }

  /// Resolves the stable message id required by XEP-0444 reactions.
  String? reactionTargetIdForMessage(
    ChatMessage message, {
    required bool isRoom,
  }) {
    // A MUC MAM result id is the room-assigned XEP-0359 stanza id, so it is
    // the correct target when an archived message omits an explicit
    // <stanza-id/>. A personal archive id does not have that property.
    final targetId = isRoom
        ? (message.stanzaId ?? message.mamId)
        : message.messageId;
    return targetId == null || targetId.isEmpty ? null : targetId;
  }

  String _buildReplyFallbackQuote(String body) {
    final normalized = body.trim().replaceAll('\r\n', '\n');
    if (normalized.isEmpty) {
      return '> …';
    }
    final maxLength = 280;
    final clipped = normalized.runes.length > maxLength
        ? '${String.fromCharCodes(normalized.runes.take(maxLength))}…'
        : normalized;
    final lines = clipped.split('\n');
    final firstLines = lines.take(3).toList();
    if (lines.length > 3) {
      firstLines.add('…');
    }
    return firstLines.map((line) => '> $line').join('\n');
  }

  Set<String> _ownReactionsFor(ChatMessage message, String sender) {
    final reactions = message.reactions ?? const {};
    final own = <String>{};
    reactions.forEach((emoji, senders) {
      if (emoji.isNotEmpty && senders.contains(sender)) {
        own.add(emoji);
      }
    });
    return own;
  }

  bool _isLikelyEmoji(String value) {
    if (value.isEmpty || value.contains(RegExp(r'\s'))) {
      return false;
    }
    return RegExp(
      r'[\u00A9\u00AE\u203C-\u3299\u{1F000}-\u{1FAFF}]',
      unicode: true,
    ).hasMatch(value);
  }

  void _rememberRecentReactionEmoji(String emoji) {
    if (!_isLikelyEmoji(emoji)) {
      return;
    }
    final existing = _recentReactionEmojis.indexOf(emoji);
    if (existing == 0) {
      return;
    }
    if (existing > 0) {
      _recentReactionEmojis.removeAt(existing);
    }
    _recentReactionEmojis.insert(0, emoji);
    if (_recentReactionEmojis.length > _maxRecentReactionEmojis) {
      _recentReactionEmojis.removeRange(
        _maxRecentReactionEmojis,
        _recentReactionEmojis.length,
      );
    }
    _publishRecentReactionEmojis();
    notifyListeners();
  }

  void _setupRoster() {
    final connection = _connection;
    if (connection == null) {
      return;
    }

    final rosterManager = RosterManager.getInstance(connection);
    rosterManager.setRosterVersion(_rosterVersion);

    _rosterSubscription?.cancel();
    _rosterSubscription = rosterManager.rosterStream.listen((buddies) {
      if (_rosterSpan != null) {
        _finishSpan(_rosterSpan);
        _rosterSpan = null;
      }
      for (final buddy in buddies) {
        final jid = buddy.jid?.userAtDomain;
        if (jid != null && jid.isNotEmpty) {
          final subscriptionType = buddy.subscriptionType
              ?.toString()
              .split('.')
              .last
              .toLowerCase();
          _ensureContact(
            jid,
            name: buddy.name,
            groups: buddy.groups,
            subscriptionType: subscriptionType,
          );
          _pepManager?.requestMetadataIfMissing(jid);
          _requestVcardDetails(
            jid,
            preferName: buddy.name == null || buddy.name!.trim().isEmpty,
          );
        }
      }
      final nextVersion = rosterManager.rosterVersion;
      if (nextVersion != null && nextVersion != _rosterVersion) {
        _rosterVersion = nextVersion;
        _storage?.storeRosterVersion(nextVersion);
      }
    });

    _rosterSpan = _startSpan(_connectTransaction, 'xmpp.roster.fetch');
    rosterManager.queryForRoster();
  }

  void _setupChatManager() {
    final connection = _connection;
    if (connection == null) {
      return;
    }

    final chatManager = ChatManager.getInstance(connection);
    _chatManager = chatManager;

    _chatListSubscription?.cancel();
    _chatListSubscription = chatManager.chatListStream.listen((chats) {
      for (final chat in chats) {
        _ensureChatSubscription(chat);
      }
    });
  }

  void _setupMessageSignals() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final handler = MessageHandler.getInstance(connection);
    _messageStanzaSubscription?.cancel();
    _messageStanzaSubscription = handler.messagesStream.listen((stanza) {
      if (stanza == null) {
        return;
      }
      final mediatedInvite = parseMucMediatedInvite(stanza);
      if (mediatedInvite != null) {
        _handleMediatedInvite(stanza, mediatedInvite);
        return;
      }
      _handleMessageStanza(stanza);
    });
  }

  void _setupJingle() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    _jingleManager = JingleManager.getInstance(connection);
    _jingleSubscription?.cancel();
    _jingleSubscription = _jingleManager!.sessionStream.listen(
      _handleJingleEvent,
    );
  }

  void _setupIbb() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    _ibbManager = IbbManager.getInstance(connection);
    _ibbOpenSubscription?.cancel();
    _ibbDataSubscription?.cancel();
    _ibbCloseSubscription?.cancel();
    _ibbOpenSubscription = _ibbManager!.openStream.listen(_handleIbbOpen);
    _ibbDataSubscription = _ibbManager!.dataStream.listen(_handleIbbData);
    _ibbCloseSubscription = _ibbManager!.closeStream.listen(_handleIbbClose);
  }

  void _setupDeliveryTracking() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    _quicWriteSubscription?.cancel();
    final socket = connection.socket;
    if (socket is QuicCapableXmppSocket && socket.isQuic) {
      _quicWriteSubscription = socket.quicWriteEvents.listen((event) {
        final previous = _quicAcknowledgedByWrite[event.writeId] ?? 0;
        if (event.acknowledgedBytes > previous) {
          _quicNewlyAcknowledgedBytes += event.acknowledgedBytes - previous;
          _quicAcknowledgedByWrite[event.writeId] = event.acknowledgedBytes;
          _livenessController?.observeProgress();
        }
        if (event.phase == QuicWritePhase.transportDelivered &&
            event.messageId != null) {
          _controlMessageOutbox.acknowledgeStanza(event.messageId!);
          _applyAckByMessageId(event.messageId!);
          _applyRoomAckByMessageId(event.messageId!);
        }
      });
    }
    final streamManagement = connection.streamManagementModule;
    if (streamManagement == null) return;
    _smDeliveredSubscription?.cancel();
    _smDeliveredSubscription = streamManagement.deliveredStanzasStream.listen((
      stanza,
    ) {
      final stanzaId = stanza.id;
      if (stanzaId != null && stanzaId.isNotEmpty) {
        _controlMessageOutbox.acknowledgeStanza(stanzaId);
      }
      if (stanza is! MessageStanza) {
        return;
      }
      final id = stanza.id;
      if (id == null || id.isEmpty) {
        return;
      }
      if (stanza.type == MessageStanzaType.CHAT) {
        _applyAckByMessageId(id);
        return;
      }
      if (stanza.type == MessageStanzaType.GROUPCHAT) {
        _applyRoomAckByMessageId(id);
      }
    });
  }

  @visibleForTesting
  void handleRoomMessageForTesting(MucMessage message) {
    _handleRoomMessage(message);
  }

  void _handleRoomMessage(MucMessage message) {
    _noteRoomTraffic(message.roomJid);
    final mujiSession = _mujiSessions[_bareJid(message.roomJid)];
    if (mujiSession != null && message.nick.isNotEmpty) {
      mujiSession.setActiveSpeaker(message.nick);
    }
    if (message.retractionTombstoneStamp != null ||
        message.isModerationTombstone) {
      final tombstoneMessageId = message.messageId ?? message.stanzaId;
      if (tombstoneMessageId != null && tombstoneMessageId.isNotEmpty) {
        final timestamp = message.retractionTombstoneStamp ?? message.timestamp;
        final tombstone = RetractionTombstone(
          stamp: timestamp,
          isModeration: message.isModerationTombstone,
          moderatedBy: message.tombstoneModeratedBy,
          reason: message.tombstoneReason,
        );
        _addRoomMessage(
          roomJid: message.roomJid,
          from: message.nick,
          body: _tombstoneBody(tombstone),
          rawXml: message.rawXml ?? _buildIncomingGroupFallbackXml(message),
          outgoing: _isRoomSelfReflection(message.roomJid, message.nick),
          receivedFromRoom: true,
          timestamp: timestamp,
          messageId: tombstoneMessageId,
          mamId: message.mamResultId ?? message.stanzaId,
          stanzaId: message.stanzaId,
          fromMamResult:
              message.mamResultId != null && message.mamResultId!.isNotEmpty,
          source: message.source,
          senderOccupantId: message.occupantId,
        );
        _markRoomTombstone(
          roomJid: message.roomJid,
          messageId: tombstoneMessageId,
          timestamp: timestamp,
          isModeration: tombstone.isModeration,
          reason: tombstone.reason,
        );
      }
      return;
    }
    if (message.moderateApplyToId != null &&
        message.moderateApplyToId!.isNotEmpty) {
      final applied = _applyRoomMessageModeration(
        roomJid: message.roomJid,
        applyToId: message.moderateApplyToId!,
        timestamp: message.timestamp,
        reason: message.moderationReason,
      );
      if (applied) {
        return;
      }
    }
    if (message.retractId != null && message.retractId!.isNotEmpty) {
      final applied = _applyRoomMessageRetraction(
        roomJid: message.roomJid,
        sender: message.nick,
        retractId: message.retractId!,
        timestamp: message.timestamp,
        senderOccupantId: message.occupantId,
      );
      if (applied) {
        return;
      }
    }
    if (message.replaceId != null && message.replaceId!.isNotEmpty) {
      final applied = _applyRoomMessageCorrection(
        roomJid: message.roomJid,
        sender: message.nick,
        replaceId: message.replaceId!,
        newBody: message.body,
        oobUrl: message.oobUrl,
        rawXml: message.rawXml ?? _buildIncomingGroupFallbackXml(message),
        timestamp: message.timestamp,
        senderOccupantId: message.occupantId,
      );
      if (applied) {
        return;
      }
    }
    if (message.reactionTargetId != null) {
      _applyRoomReactionUpdate(
        message.roomJid,
        message.nick,
        message.reactionTargetId!,
        message.reactions,
      );
      return;
    }
    final isSelfReflection = _isRoomSelfReflection(
      message.roomJid,
      message.nick,
    );
    final securityLabel = message.rawStanza == null
        ? null
        : _messageStanzaParser.extractSecurityLabel(message.rawStanza!);
    // XEP-0491: recognise widget offers/updates arriving in a room the
    // same way 1:1 chats do, before falling back to a plain text message.
    final rawStanza = message.rawStanza;
    final webxdcThreadId = rawStanza == null
        ? null
        : _messageStanzaParser.extractThread(rawStanza);
    final webxdcUpdate = rawStanza == null
        ? null
        : _messageStanzaParser.extractWebxdcUpdate(rawStanza);
    final isWebxdcOffer =
        rawStanza != null &&
        _messageStanzaParser.isWebxdcWidgetOffer(
          rawStanza,
          oobUrl: message.oobUrl,
        );
    final isWebxdcMessage =
        webxdcUpdate != null || (webxdcThreadId != null && isWebxdcOffer);
    if (isWebxdcMessage && webxdcThreadId != null) {
      if (isWebxdcOffer) {
        _addRoomMessage(
          roomJid: message.roomJid,
          from: message.nick,
          body: message.body,
          oobUrl: message.oobUrl,
          oobDescription: _deriveRoomWebxdcFileName(message.oobUrl),
          rawXml: message.rawXml ?? _buildIncomingGroupFallbackXml(message),
          outgoing: isSelfReflection,
          receivedFromRoom: true,
          timestamp: message.timestamp,
          messageId: message.messageId ?? message.stanzaId,
          // XEP-0359 guarantees the archive assigns the same id it stamps
          // on the live stanza-id, so a room-scoped stanza-id can be
          // trusted as the mam-id immediately, without waiting for a MAM
          // <result> to confirm it. If the room isn't MAM-capable there is
          // no stanza-id to begin with, so this has no effect there.
          mamId: message.mamResultId ?? message.stanzaId,
          stanzaId: message.stanzaId,
          // Only a real MAM <result> id may advance the persisted cursor
          // while catch-up is in flight; see _bumpScopeLastMamId.
          fromMamResult:
              message.mamResultId != null && message.mamResultId!.isNotEmpty,
          replyToId: message.replyToId,
          replyToJid: message.replyToJid,
          replyFallback: message.replyFallback,
          securityLabelText: securityLabel?.text,
          securityLabelFgColor: securityLabel?.fgColor,
          securityLabelBgColor: securityLabel?.bgColor,
          securityLabelIsFallback: securityLabel?.isFallback ?? false,
          webxdcThreadId: webxdcThreadId,
          isWebxdcWidget: true,
          webxdcDocument: webxdcUpdate?.document,
          webxdcSummary: webxdcUpdate?.summary,
          webxdcJsonPayload: webxdcUpdate?.json,
          source: message.source,
          senderOccupantId: message.occupantId,
        );
        return;
      }
      _applyWebxdcUpdateToChat(
        bareJid: message.roomJid,
        isRoom: true,
        threadId: webxdcThreadId,
        document: webxdcUpdate?.document,
        summary: webxdcUpdate?.summary,
        jsonPayload: webxdcUpdate?.json,
      );
      _deliverPeerUpdateToOpenSession(
        threadId: webxdcThreadId,
        update: webxdcUpdate ?? const WebxdcUpdatePayload(),
        info: message.body.isEmpty ? null : message.body,
      );
      if (message.body.trim().isNotEmpty) {
        _addRoomMessage(
          roomJid: message.roomJid,
          from: message.nick,
          body: message.body,
          rawXml: message.rawXml ?? _buildIncomingGroupFallbackXml(message),
          outgoing: isSelfReflection,
          receivedFromRoom: true,
          timestamp: message.timestamp,
          messageId: message.messageId ?? message.stanzaId,
          // See the mamId note above: a room-scoped stanza-id is trusted
          // as the mam-id per XEP-0359, no MAM result required.
          mamId: message.mamResultId ?? message.stanzaId,
          stanzaId: message.stanzaId,
          fromMamResult:
              message.mamResultId != null && message.mamResultId!.isNotEmpty,
          source: message.source,
          senderOccupantId: message.occupantId,
        );
      }
      return;
    }
    _addRoomMessage(
      roomJid: message.roomJid,
      from: message.nick,
      body: message.body,
      oobUrl: message.oobUrl,
      rawXml: message.rawXml ?? _buildIncomingGroupFallbackXml(message),
      outgoing: isSelfReflection,
      receivedFromRoom: true,
      timestamp: message.timestamp,
      messageId: message.messageId ?? message.stanzaId,
      // See the mamId note above: a room-scoped stanza-id is trusted
      // as the mam-id per XEP-0359, no MAM result required.
      mamId: message.mamResultId ?? message.stanzaId,
      stanzaId: message.stanzaId,
      fromMamResult:
          message.mamResultId != null && message.mamResultId!.isNotEmpty,
      replyToId: message.replyToId,
      replyToJid: message.replyToJid,
      replyFallback: message.replyFallback,
      securityLabelText: securityLabel?.text,
      securityLabelFgColor: securityLabel?.fgColor,
      securityLabelBgColor: securityLabel?.bgColor,
      securityLabelIsFallback: securityLabel?.isFallback ?? false,
      source: message.source,
      senderOccupantId: message.occupantId,
    );
  }

  void _setupMuc() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    _mucManager = connection.getMucModule();
    _mucPresenceSubscription?.cancel();
    _mucPresenceSubscription = connection.inStanzasStream.listen((stanza) {
      if (stanza is! PresenceStanza) {
        return;
      }
      _handleMucRoomCreatedPresence(stanza);
    });
    _roomSubscriptions['message']?.cancel();
    _roomSubscriptions['message'] = _mucManager!.roomMessageStream.listen(
      _handleRoomMessage,
    );
    _roomSubscriptions['archiveCursor']?.cancel();
    _roomSubscriptions['archiveCursor'] = _mucManager!.roomArchiveCursorStream
        .listen((cursor) {
      _bumpOldestRoomMamId(cursor.roomJid, cursor.mamId, cursor.timestamp);
    });
    _roomSubscriptions['presence']?.cancel();
    _roomSubscriptions['presence'] = _mucManager!.roomPresenceStream.listen((
      presence,
    ) {
      _noteRoomTraffic(presence.roomJid);
      final roomJid = _bareJid(presence.roomJid);
      if (presence.isSelf &&
          presence.statusCodes.contains('201') &&
          !_mucDefaultConfigSent.contains(roomJid)) {
        _mucDefaultConfigSent.add(roomJid);
        _sendMucDefaultConfig(roomJid);
      }
      final occupants = _roomOccupants.putIfAbsent(roomJid, () => <String>{});
      final occupantDetails = _roomOccupantDetails.putIfAbsent(
        roomJid,
        () => <String, RoomOccupant>{},
      );
      final occupantKey = '$roomJid/${presence.nick}';
      if (presence.unavailable) {
        occupants.remove(presence.nick);
        _roomOccupantRealJids.remove(occupantKey);
        occupantDetails.remove(presence.nick);
        if (presence.isSelf) {
          _roomSelfOccupantIds.remove(roomJid);
        }
      } else {
        occupants.add(presence.nick);
        final realJid = presence.realJid;
        if (realJid != null && realJid.isNotEmpty) {
          _roomOccupantRealJids[occupantKey] = _bareJid(realJid);
        }
        occupantDetails[presence.nick] = RoomOccupant(
          nick: presence.nick,
          role: presence.role,
          affiliation: presence.affiliation,
          realJid: (realJid != null && realJid.isNotEmpty)
              ? _bareJid(realJid)
              : null,
          status: presence.status,
          occupantId: presence.occupantId,
          isSelf: presence.isSelf,
          show: presence.show,
        );
        // XEP-0421: track our own occupant-id, used as the WebXDC
        // selfAddr for occupant-id-capable rooms.
        final occupantId = presence.occupantId;
        if (presence.isSelf && occupantId != null && occupantId.isNotEmpty) {
          _roomSelfOccupantIds[roomJid] = occupantId;
        }
      }
      if (presence.isSelf && !presence.unavailable) {
        final joinSpan = _mucJoinTransactions.remove(roomJid);
        _finishSpan(joinSpan);
        // We successfully joined the room; enable autojoin in the bookmark
        // (if not already enabled) so we automatically rejoin it on the
        // next connection, then persist the change to the server.
        final bookmarkIndex = _bookmarks.indexWhere((b) => b.jid == roomJid);
        if (bookmarkIndex >= 0 && !_bookmarks[bookmarkIndex].bookmarkAutoJoin) {
          final updated = _bookmarks[bookmarkIndex].copyWith(
            bookmarkAutoJoin: true,
          );
          _bookmarks[bookmarkIndex] = updated;
          _bookmarkPersistor?.call(List.unmodifiable(_bookmarks));
          unawaited(upsertBookmark(updated));
        }
      }
      final mujiSession = _mujiSessions[roomJid];
      if (mujiSession != null && presence.nick.isNotEmpty) {
        final participantJid = Jid.fromFullJid('$roomJid/${presence.nick}');
        if (presence.unavailable) {
          mujiSession.removeParticipant(participantJid);
        } else {
          mujiSession.addParticipant(
            MujiParticipant(jid: participantJid, nick: presence.nick),
          );
        }
      }
      final existing = _rooms[roomJid] ?? RoomEntry(roomJid: roomJid);
      final next = existing.copyWith(
        joined: existing.joined || presence.isSelf,
        occupantCount: occupants.length,
      );
      _rooms[roomJid] = next;
      notifyListeners();
    });
    _roomSubscriptions['subject']?.cancel();
    _roomSubscriptions['subject'] = _mucManager!.roomSubjectStream.listen((
      subject,
    ) {
      _noteRoomTraffic(subject.roomJid);
      final roomJid = _bareJid(subject.roomJid);
      final existing = _rooms[roomJid] ?? RoomEntry(roomJid: roomJid);
      _rooms[roomJid] = existing.copyWith(subject: subject.subject);
      notifyListeners();
    });
    _roomSubscriptions['joinError']?.cancel();
    _roomSubscriptions['joinError'] = _mucManager!.roomJoinErrorStream.listen((
      event,
    ) {
      _handleMucJoinError(event);
    });
    _startMucSelfPingTimer();
  }

  void _handleJingleEvent(JingleSessionEvent event) {
    Log.d(
      'XmppService',
      'Call ${event.sid} received Jingle ${event.action.name} from '
          '${event.from.fullJid ?? event.from.userAtDomain} '
          'with ${event.contents.length} content(s).',
    );
    switch (event.action) {
      case JingleAction.sessionInitiate:
        _handleJingleSessionInitiate(event);
        return;
      case JingleAction.sessionAccept:
        _handleJingleSessionAccept(event);
        return;
      case JingleAction.sessionTerminate:
        _handleJingleSessionTerminate(event);
        return;
      case JingleAction.contentModify:
        _handleJingleContentModify(event);
        return;
      case JingleAction.contentAdd:
        unawaited(_handleJingleContentAdd(event));
        return;
      case JingleAction.contentAccept:
        _handleJingleContentAccept(event);
        return;
      case JingleAction.contentReject:
        _handleJingleContentReject(event);
        return;
      case JingleAction.transportInfo:
        _handleJingleTransportInfo(event);
        return;
      case JingleAction.unknown:
        return;
    }
  }

  void _handleJingleSessionInitiate(JingleSessionEvent event) {
    final rtpContents = event.contents
        .where((content) => content.rtpDescription != null)
        .toList(growable: false);
    if (rtpContents.isNotEmpty) {
      final bundleGroup = extractBundleGroupNames(
        event.stanza,
        groupingNamespace: _jingleGroupingNamespace,
        groupingBundle: _jingleGroupingBundle,
      );
      if (bundleGroup.isNotEmpty) {
        _callRemoteBundleBySid[event.sid] = true;
        _callLocalBundleBySid[event.sid] = true;
        _callBundleTransportNameBySid[event.sid] = bundleGroup.first;
        _callRemoteBundleGroupOrderBySid[event.sid] = bundleGroup;
      } else {
        _callRemoteBundleBySid[event.sid] = false;
        _callLocalBundleBySid[event.sid] = false;
        _callBundleTransportNameBySid.remove(event.sid);
        _callRemoteBundleGroupOrderBySid.remove(event.sid);
      }
      if (_callSessions.containsKey(event.sid)) {
        _storeRemoteCallContents(event.sid, rtpContents);
        _updateIncomingCallMedia(event.sid, rtpContents);
        if (_jmiAutoAcceptBySid.remove(event.sid)) {
          final session = _callSessions[event.sid];
          if (session != null) {
            _jmiIncomingPending.remove(event.sid);
            unawaited(acceptCall(session));
          }
        }
        return;
      }
      _handleIncomingCall(event, rtpContents);
      return;
    }
    final offer = event.content?.fileOffer;
    final transport = event.content?.ibbTransport;
    if (offer == null || transport == null) {
      _sendJingleTerminate(event.from, event.sid, 'unsupported-applications');
      return;
    }
    final peerBare = event.from.userAtDomain;
    if (peerBare.isEmpty) {
      return;
    }
    if (_fileTransfers.containsKey(event.sid)) {
      return;
    }
    final session = _FileTransferSession.incoming(
      sid: event.sid,
      peerBareJid: peerBare,
      ibbSid: transport.sid,
      blockSize: transport.blockSize,
      fileName: offer.fileName,
      fileSize: offer.fileSize,
      fileMime: offer.mediaType,
    );
    _fileTransfers[event.sid] = session;
    final transferSpan = _startLinkedTransaction(
      'xmpp.file_transfer',
      'xmpp.file',
      _connectTransaction,
    );
    if (transferSpan != null) {
      transferSpan.setTag('xmpp.direction', 'incoming');
      _fileTransferTransactions[event.sid] = transferSpan;
    }
    _addFileTransferMessage(
      bareJid: peerBare,
      session: session,
      outgoing: false,
      rawXml: _serializeStanza(event.stanza),
      state: _fileTransferStateOffered,
    );
  }

  void _handleJingleContentModify(JingleSessionEvent event) {
    final session = _callSessions[event.sid];
    if (session == null) {
      return;
    }
    final videoNames = _callLocalDescriptionsBySid[event.sid]?.entries
        .where((entry) => entry.value.media.toLowerCase() == 'video')
        .map((entry) => entry.key)
        .toSet();
    for (final content in event.contents) {
      if (videoNames == null || !videoNames.contains(content.name)) {
        continue;
      }
      final localRole = session.direction == CallDirection.outgoing
          ? 'initiator'
          : 'responder';
      final senders = content.senders ?? 'both';
      _callRemoteAllowsVideoBySid[event.sid] =
          senders == 'both' || senders == localRole;
      _applyLocalVideoTrackEnabled(event.sid);
    }
    notifyListeners();
  }

  /// Handles an incoming Jingle `content-add` (XEP-0166 §7.2.6): the remote
  /// end wants to add a brand-new media section (video) to an
  /// already-established, audio-only call — e.g. because they're upgrading
  /// the call to video. We accept it by applying the offered video `m=`
  /// section to our peer connection and, if we have a working camera,
  /// answer with our own video too; if we have no camera (or anything else
  /// goes wrong), we still accept receive-only so the remote can send us
  /// video, falling back to a reject only if the SDP itself can't be
  /// negotiated.
  Future<void> _handleJingleContentAdd(JingleSessionEvent event) async {
    final session = _callSessions[event.sid];
    final pc = _callPeerConnections[event.sid];
    final jingle = _jingleManager;
    final content = event.content;
    final description = content?.rtpDescription;
    if (session == null ||
        pc == null ||
        jingle == null ||
        content == null ||
        description == null ||
        description.media.toLowerCase() != 'video' ||
        session.video) {
      return;
    }
    _storeRemoteCallContents(event.sid, [content]);
    final remoteDescriptions = _callRemoteDescriptionsBySid[event.sid] ?? {};
    final remoteTransports = _callRemoteTransportsBySid[event.sid] ?? {};
    final target = _callPeerJidForSid(event.sid, session.peerBareJid);
    try {
      final offerSdp = buildMinimalSdpFromJingleContents(
        contents: _buildCallContents(remoteDescriptions, remoteTransports),
        bundle: _callRemoteBundleBySid[event.sid] ?? false,
      );
      await pc.setRemoteDescription(RTCSessionDescription(offerSdp, 'offer'));
      _markRemoteDescriptionSet(event.sid, pc);
    } catch (error) {
      Log.w(
        'XmppService',
        'Call ${event.sid} unable to apply incoming video content-add: $error',
      );
      if (target != null) {
        unawaited(
          _sendIqAndAwait(
            jingle.buildContentReject(
              to: target,
              sid: event.sid,
              contentName: content.name,
              creator: content.creator,
            ),
          ),
        );
      }
      return;
    }
    WebRtcMediaStreamHandle? capture;
    try {
      final handle = await _mediaSession.createAdditionalStream(
        audio: false,
        video: true,
        videoDeviceId: _preferredVideoInputId,
      );
      if (handle is WebRtcMediaStreamHandle &&
          handle.stream.getVideoTracks().isNotEmpty) {
        capture = handle;
      } else {
        await handle.dispose();
      }
    } catch (error) {
      Log.w(
        'XmppService',
        'Call ${event.sid} no camera available to answer video upgrade: $error',
      );
    }
    if (capture != null) {
      await pc.addTrack(capture.stream.getVideoTracks().first, capture.stream);
      _callLocalPreviewStreamBySid[event.sid] = capture.stream;
    }
    final answer = await pc.createAnswer({
      'offerToReceiveAudio': true,
      'offerToReceiveVideo': true,
    });
    await pc.setLocalDescription(answer);
    final mappings = mapSdpToJingleContents(sdp: answer.sdp ?? '');
    final videoMapping = mappings
        .where((mapping) => mapping.description.media == 'video')
        .firstOrNull;
    if (videoMapping == null || target == null) {
      return;
    }
    final localDescriptions = Map<String, JingleRtpDescription>.from(
      _callLocalDescriptionsBySid[event.sid] ?? const {},
    );
    final localTransports = Map<String, JingleIceTransport>.from(
      _callLocalTransportsBySid[event.sid] ?? const {},
    );
    localDescriptions[videoMapping.contentName] = videoMapping.description;
    localTransports[videoMapping.contentName] = videoMapping.transport;
    _callLocalDescriptionsBySid[event.sid] = localDescriptions;
    _callLocalTransportsBySid[event.sid] = localTransports;
    _callContentNamesBySid[event.sid] = localDescriptions.keys.toList(
      growable: false,
    );
    unawaited(
      _sendIqAndAwait(
        jingle.buildContentAccept(
          to: target,
          sid: event.sid,
          content: JingleContent(
            name: videoMapping.contentName,
            creator: content.creator,
            rtpDescription: videoMapping.description,
            iceTransport: videoMapping.transport,
            senders: 'both',
          ),
        ),
      ),
    );
    _promoteCallSessionToVideo(event.sid);
  }

  /// Handles a Jingle `content-accept` (XEP-0166 §7.2.7): the remote
  /// accepted our earlier `content-add`, so we apply their answer for the
  /// new content and complete the matching [upgradeCallToVideo] call.
  void _handleJingleContentAccept(JingleSessionEvent event) {
    final completer = _pendingContentAddCompleters.remove(event.sid);
    final content = event.content;
    if (content?.rtpDescription != null) {
      _storeRemoteCallContents(event.sid, [content!]);
      final pc = _callPeerConnections[event.sid];
      if (pc != null) {
        final remoteDescriptions =
            _callRemoteDescriptionsBySid[event.sid] ?? {};
        final remoteTransports = _callRemoteTransportsBySid[event.sid] ?? {};
        final answerSdp = buildMinimalSdpFromJingleContents(
          contents: _buildCallContents(remoteDescriptions, remoteTransports),
          bundle: _callRemoteBundleBySid[event.sid] ?? false,
        );
        unawaited(
          pc
              .setRemoteDescription(RTCSessionDescription(answerSdp, 'answer'))
              .then((_) {
                _markRemoteDescriptionSet(event.sid, pc);
              }),
        );
      }
      _promoteCallSessionToVideo(event.sid);
    }
    completer?.complete(event);
  }

  /// Handles a Jingle `content-reject` (XEP-0166 §7.2.8): the remote
  /// declined our `content-add`, so we fail the matching
  /// [upgradeCallToVideo] call (it will roll back the local camera track).
  void _handleJingleContentReject(JingleSessionEvent event) {
    _pendingContentAddCompleters.remove(event.sid)?.complete(null);
  }

  /// Flips a call session that was negotiated audio-only over to video once
  /// a Jingle content-add for its video section has been accepted (by
  /// either side), updating all the related call-state maps the same way a
  /// call negotiated with video from the start would have been.
  void _promoteCallSessionToVideo(String sid) {
    final session = _callSessions[sid];
    if (session == null || session.video) {
      return;
    }
    _callSessions[sid] = CallSession(
      sid: session.sid,
      peerBareJid: session.peerBareJid,
      direction: session.direction,
      video: true,
      state: session.state,
    );
    _callMediaKindBySid[sid] = CallMediaKind.video;
    _callVideoEnabledBySid[sid] = true;
    _callRemoteVideoEnabledBySid[sid] = true;
    _callRemoteAllowsVideoBySid[sid] = true;
    _applyLocalVideoTrackEnabled(sid);
    notifyListeners();
  }

  void _handleJingleSessionAccept(JingleSessionEvent event) {
    final callSession = _callSessions[event.sid];
    if (callSession != null &&
        callSession.direction == CallDirection.outgoing) {
      if (_callAcceptedBySid.contains(event.sid)) {
        Log.d(
          'XmppService',
          'Call ${event.sid} ignoring duplicate Jingle session-accept.',
        );
        return;
      }
      final bundleGroup = extractBundleGroupNames(
        event.stanza,
        groupingNamespace: _jingleGroupingNamespace,
        groupingBundle: _jingleGroupingBundle,
      );
      if (bundleGroup.isNotEmpty) {
        _callRemoteBundleBySid[event.sid] = true;
        _callBundleTransportNameBySid.putIfAbsent(
          event.sid,
          () => bundleGroup.first,
        );
      } else {
        _callRemoteBundleBySid[event.sid] = false;
      }
      _callAcceptedBySid.add(event.sid);
      _flushPendingIceCandidates(event.sid);
      callSession.state = CallState.active;
      _markCallActive(callSession);
      _cancelCallTimeout(callSession.sid);
      _startCallStatsTimer(callSession.sid);
      _finishSpan(_jingleSetupTransactions.remove(event.sid));
      final rtpContents = event.contents
          .where((content) => content.rtpDescription != null)
          .toList(growable: false);
      unawaited(
        _applyRemoteDescriptionsForCall(
          sid: callSession.sid,
          contents: rtpContents,
          direction: callSession.direction,
          sdpType: 'answer',
        ),
      );
      notifyListeners();
      return;
    }
    final session = _fileTransfers[event.sid];
    if (session == null || session.incoming) {
      return;
    }
    _updateFileTransferMessage(
      bareJid: session.peerBareJid,
      transferId: session.sid,
      state: _fileTransferStateAccepted,
    );
    unawaited(_sendIbbData(session));
  }

  void _handleJingleSessionTerminate(JingleSessionEvent event) {
    final callSession = _callSessions[event.sid];
    if (callSession != null) {
      final reason = event.reason ?? '';
      if (reason == 'decline') {
        callSession.state = CallState.declined;
      } else if (reason.isNotEmpty && reason != 'success') {
        callSession.state = CallState.failed;
      } else {
        callSession.state = CallState.ended;
      }
      _removeCallSession(callSession);
      return;
    }
    final session = _fileTransfers[event.sid];
    if (session == null) {
      return;
    }
    final reason = event.reason ?? '';
    final nextState = reason == 'success'
        ? _fileTransferStateCompleted
        : (reason == 'decline'
              ? _fileTransferStateDeclined
              : _fileTransferStateFailed);
    _updateFileTransferMessage(
      bareJid: session.peerBareJid,
      transferId: session.sid,
      state: nextState,
    );
    _finalizeTransfer(session);
  }

  void _handleIncomingCall(
    JingleSessionEvent event,
    List<JingleContent> contents,
  ) {
    final peerJid = event.from.fullJid ?? event.from.userAtDomain;
    if (peerJid.isEmpty) {
      return;
    }
    _storeCallPeerFullJid(event.sid, event.from);
    if (_callSessions.containsKey(event.sid)) {
      return;
    }
    _storeRemoteCallContents(event.sid, contents);
    final hasVideo = contents.any(
      (content) =>
          (content.rtpDescription?.media.toLowerCase() ?? '') == 'video',
    );
    _callMediaKindBySid[event.sid] = hasVideo
        ? CallMediaKind.video
        : CallMediaKind.audio;
    final session = CallSession(
      sid: event.sid,
      peerBareJid: peerJid,
      direction: CallDirection.incoming,
      video: hasVideo,
      state: CallState.ringing,
    );
    _callSessions[event.sid] = session;
    _callSessionByPeerKey[_callPeerKeyForJid(peerJid)] = event.sid;
    _upsertCallMessage(session);
    _callContentNamesBySid[event.sid] = contentNamesFor(contents);
    _callMutedBySid[event.sid] = false;
    _callVideoEnabledBySid[event.sid] = session.video;
    _callRemoteVideoEnabledBySid[event.sid] = session.video;
    _callRemoteAllowsVideoBySid[event.sid] = true;
    _incomingCallHandler?.call(session);
    _startCallTimeout(
      sid: event.sid,
      duration: _keepaliveTuning.incomingCallTimeout,
      incoming: true,
    );
    notifyListeners();
  }

  void _updateIncomingCallMedia(String sid, List<JingleContent> contents) {
    final session = _callSessions[sid];
    if (session == null || session.direction != CallDirection.incoming) {
      return;
    }
    final hasVideo = contents.any(
      (content) =>
          (content.rtpDescription?.media.toLowerCase() ?? '') == 'video',
    );
    final nextVideo = hasVideo;
    if (session.video != nextVideo) {
      _callSessions[sid] = CallSession(
        sid: session.sid,
        peerBareJid: session.peerBareJid,
        direction: session.direction,
        video: nextVideo,
        state: session.state,
      );
    }
    _callMediaKindBySid[sid] = nextVideo
        ? CallMediaKind.video
        : CallMediaKind.audio;
    _callVideoEnabledBySid[sid] = nextVideo;
    _callRemoteVideoEnabledBySid[sid] = nextVideo;
    _callRemoteAllowsVideoBySid[sid] = true;
    _callContentNamesBySid[sid] = contentNamesFor(contents);
    notifyListeners();
  }

  bool _shouldBundleForPeer(String bareJid) {
    final normalized = _bareJid(bareJid);
    if (normalized.isEmpty) {
      return true;
    }
    final full = _selectJinglePeerFullJid(normalized);
    if (full == null || full.isEmpty) {
      return true;
    }
    final features = _pepCapsManager?.featuresForFullJid(full);
    if (features == null || features.isEmpty) {
      return true;
    }
    return features.contains(_jingleGroupingNamespace);
  }

  void _storeRemoteCallContents(String sid, List<JingleContent> contents) {
    // Once a media section (e.g. video) has been negotiated as part of a
    // BUNDLE group, WebRTC does not allow it to be removed from the SDP in a
    // later offer/answer ("Answer cannot remove m= section ... from
    // already-established BUNDLE group"). So instead of replacing the
    // previously stored descriptions/transports wholesale (which would drop
    // any content missing from this update, e.g. when the remote side stops
    // sending video), merge the new contents into the existing maps. A
    // content that should stop sending media is expressed via a Jingle
    // content-modify (senders attribute), not by removing its m= line.
    final descriptions = Map<String, JingleRtpDescription>.from(
      _callRemoteDescriptionsBySid[sid] ?? const {},
    );
    final transports = Map<String, JingleIceTransport>.from(
      _callRemoteTransportsBySid[sid] ?? const {},
    );
    for (final content in contents) {
      final description = content.rtpDescription;
      if (description == null) {
        continue;
      }
      final name = content.name.isEmpty ? description.media : content.name;
      descriptions[name] = description;
      final transport = content.iceTransport;
      if (transport != null) {
        transports[name] = transport;
      }
    }
    if (descriptions.isNotEmpty) {
      _callRemoteDescriptionsBySid[sid] = descriptions;
      _callContentNamesBySid[sid] = descriptions.keys.toList(growable: false);
    }
    if (transports.isNotEmpty) {
      _callRemoteTransportsBySid[sid] = transports;
    }
  }

  List<JingleContent> _buildCallContents(
    Map<String, JingleRtpDescription> descriptions,
    Map<String, JingleIceTransport> transports,
  ) {
    final contents = <JingleContent>[];
    for (final entry in descriptions.entries) {
      contents.add(
        JingleContent(
          name: entry.key,
          creator: 'initiator',
          rtpDescription: entry.value,
          iceTransport: transports[entry.key],
        ),
      );
    }
    return contents;
  }

  Future<String?> startCall({
    required String bareJid,
    bool video = false,
  }) async {
    final peerKey = _callPeerKeyForJid(bareJid);
    if (peerKey.isEmpty) {
      return 'Invalid JID.';
    }
    if (_callSessionByPeerKey.containsKey(peerKey)) {
      return 'Call already in progress.';
    }
    final jingle = _jingleManager;
    if (jingle == null) {
      return 'Not connected.';
    }
    final sid = AbstractStanza.getRandomId();
    final kind = video ? CallMediaKind.video : CallMediaKind.audio;
    _callMediaKindBySid[sid] = kind;
    final bundle = _shouldBundleForPeer(bareJid);
    _callLocalBundleBySid[sid] = bundle;
    final pc = await _createPeerConnection(
      sid: sid,
      peerBareJid: bareJid,
      kind: kind,
      bundle: bundle,
    );
    if (pc == null) {
      return 'Unable to initialize WebRTC.';
    }
    final offer = await pc.createOffer({
      'offerToReceiveAudio': true,
      'offerToReceiveVideo': video,
    });
    await pc.setLocalDescription(offer);
    var mappings = mapSdpToJingleContents(sdp: offer.sdp ?? '');
    if (!video) {
      mappings = mappings
          .where((mapping) => mapping.description.media == 'audio')
          .toList(growable: false);
    }
    if (mappings.isEmpty) {
      return 'Unable to parse local SDP.';
    }
    final localDescriptions = <String, JingleRtpDescription>{};
    final localTransports = <String, JingleIceTransport>{};
    for (final mapping in mappings) {
      localDescriptions[mapping.contentName] = mapping.description;
      localTransports[mapping.contentName] = mapping.transport;
    }
    _callLocalDescriptionsBySid[sid] = localDescriptions;
    _callLocalTransportsBySid[sid] = localTransports;
    _callContentNamesBySid[sid] = mappings
        .map((mapping) => mapping.contentName)
        .toList(growable: false);
    if (bundle) {
      final bundleName = bundleTransportNameForMappings(mappings);
      if (bundleName != null && bundleName.isNotEmpty) {
        _callBundleTransportNameBySid[sid] = bundleName;
      }
    }
    _flushPendingIceCandidates(sid);
    final session = CallSession(
      sid: sid,
      peerBareJid: bareJid,
      direction: CallDirection.outgoing,
      video: video,
      state: CallState.ringing,
    );
    _callSessions[sid] = session;
    _callSessionByPeerKey[peerKey] = sid;
    _upsertCallMessage(session);
    _callMutedBySid[sid] = false;
    _callVideoEnabledBySid[sid] = video;
    _callRemoteVideoEnabledBySid[sid] = video;
    _callRemoteAllowsVideoBySid[sid] = true;
    _startCallTimeout(
      sid: sid,
      duration: _keepaliveTuning.outgoingCallTimeout,
      incoming: false,
    );
    notifyListeners();
    final jingleSpan = _startLinkedTransaction(
      'xmpp.jingle.setup',
      'xmpp.jingle',
      _connectTransaction,
    );
    if (jingleSpan != null) {
      jingleSpan.setTag('xmpp.call.direction', 'outgoing');
      _jingleSetupTransactions[sid] = jingleSpan;
    }
    if (_isMujiParticipantJid(bareJid)) {
      unawaited(_sendPendingJingleInitiate(sid, Jid.fromFullJid(bareJid)));
    } else {
      final target = _bareJid(bareJid);
      final descriptions = _buildJmiProposeDescriptions(mappings);
      if (descriptions.isNotEmpty) {
        _jmiProposedMediaBySid[sid] = descriptions
            .map((desc) => desc.media)
            .toSet();
      }
      _sendJmiPropose(target, sid, descriptions);
      if (_peerKnownToLackJmiSupport(target)) {
        // Disco#info caps show the peer supports raw Jingle calls but not
        // Jingle Message Initiation (XEP-0353), so a `proceed` will never
        // arrive. Fall back to a classic Jingle session-initiate right
        // away instead of waiting for an answer that can't come.
        unawaited(_sendPendingJingleInitiate(sid, Jid.fromFullJid(target)));
      }
      // Otherwise (JMI support confirmed, or simply unknown because no caps
      // have been received yet) do NOT race a raw-Jingle fallback against
      // the real JMI handshake: a `<ringing/>` is optional per XEP-0353, so
      // its absence is not evidence the peer lacks JMI support. Let the
      // normal outgoing call timeout give up if nothing ever arrives.
    }
    return null;
  }

  Future<void> acceptCall(CallSession session) async {
    if (_jmiIncomingPending.contains(session.sid)) {
      if (_jmiAutoAcceptBySid.contains(session.sid)) {
        return;
      }
      final target = _jmiProceedTargetBySid[session.sid];
      if (target != null) {
        _sendJmiProceed(target, session.sid);
        _jmiAutoAcceptBySid.add(session.sid);
        return;
      }
    }
    if (session.state != CallState.ringing ||
        !_callAcceptingBySid.add(session.sid)) {
      return;
    }
    if (!_jingleSetupTransactions.containsKey(session.sid)) {
      final jingleSpan = _startLinkedTransaction(
        'xmpp.jingle.setup',
        'xmpp.jingle',
        _connectTransaction,
      );
      if (jingleSpan != null) {
        jingleSpan.setTag('xmpp.call.direction', 'incoming');
        _jingleSetupTransactions[session.sid] = jingleSpan;
      }
    }
    final jingle = _jingleManager;
    if (jingle == null) {
      return;
    }
    final kind = session.video ? CallMediaKind.video : CallMediaKind.audio;
    _callMediaKindBySid[session.sid] = kind;
    final bundle = _callRemoteBundleBySid[session.sid] ?? false;
    _callLocalBundleBySid[session.sid] = bundle;
    final pc = await _createPeerConnection(
      sid: session.sid,
      peerBareJid: session.peerBareJid,
      kind: kind,
      bundle: bundle,
    );
    if (pc == null) {
      session.state = CallState.failed;
      _removeCallSession(session);
      return;
    }
    final remoteDescriptions = _callRemoteDescriptionsBySid[session.sid] ?? {};
    final remoteTransports = _callRemoteTransportsBySid[session.sid] ?? {};
    if (remoteDescriptions.isNotEmpty && remoteTransports.isNotEmpty) {
      final sdp = buildMinimalSdpFromJingleContents(
        contents: _buildCallContents(remoteDescriptions, remoteTransports),
        bundle: bundle,
      );
      await pc.setRemoteDescription(RTCSessionDescription(sdp, 'offer'));
      _markRemoteDescriptionSet(session.sid, pc);
    }
    final answer = await pc.createAnswer({
      'offerToReceiveAudio': true,
      'offerToReceiveVideo': session.video,
    });
    await pc.setLocalDescription(answer);
    final mappings = mapSdpToJingleContents(sdp: answer.sdp ?? '');
    final localDescriptions = <String, JingleRtpDescription>{};
    final localTransports = <String, JingleIceTransport>{};
    for (final mapping in mappings) {
      localDescriptions[mapping.contentName] = mapping.description;
      localTransports[mapping.contentName] = mapping.transport;
    }
    _callLocalDescriptionsBySid[session.sid] = localDescriptions;
    _callLocalTransportsBySid[session.sid] = localTransports;
    _callContentNamesBySid[session.sid] = mappings
        .map((mapping) => mapping.contentName)
        .toList(growable: false);
    if (bundle && !_callBundleTransportNameBySid.containsKey(session.sid)) {
      final bundleName = bundleTransportNameForMappings(mappings);
      if (bundleName != null && bundleName.isNotEmpty) {
        _callBundleTransportNameBySid[session.sid] = bundleName;
      }
    }
    _flushPendingIceCandidates(session.sid);
    final toJid = _callPeerJidForSid(session.sid, session.peerBareJid);
    if (toJid == null) {
      session.state = CallState.failed;
      _removeCallSession(session);
      return;
    }
    final localContents = _buildCallContents(
      localDescriptions,
      localTransports,
    );
    final iq = jingle.buildRtpSessionAcceptMulti(
      to: toJid,
      sid: session.sid,
      contents: localContents,
    );
    if (bundle) {
      attachBundleGroup(
        iq,
        _bundleGroupNamesForAnswer(session.sid, localContents),
        groupingNamespace: _jingleGroupingNamespace,
        groupingBundle: _jingleGroupingBundle,
      );
    }
    final result = await _sendIqAndAwait(iq);
    if (result == null || result.type != IqStanzaType.RESULT) {
      session.state = CallState.failed;
      _removeCallSession(session);
      return;
    }
    session.state = CallState.active;
    _callAcceptingBySid.remove(session.sid);
    _markCallActive(session);
    _cancelCallTimeout(session.sid);
    _startCallStatsTimer(session.sid);
    _finishSpan(_jingleSetupTransactions.remove(session.sid));
    notifyListeners();
    await _mediaSession.start(audio: true, video: session.video);
  }

  /// Determines the BUNDLE group content-name order to use when answering
  /// an incoming call via `session-accept`, mirroring the remote offer's
  /// order whenever we captured one (see
  /// [reorderBundleGroupNamesToMatchRemote]).
  List<String> _bundleGroupNamesForAnswer(
    String sid,
    List<JingleContent> localContents,
  ) {
    return reorderBundleGroupNamesToMatchRemote(
      bundleGroupNamesForContents(localContents),
      _callRemoteBundleGroupOrderBySid[sid],
    );
  }

  Future<void> declineCall(CallSession session) async {
    if (_jmiIncomingPending.contains(session.sid)) {
      final target = _jmiProceedTargetBySid[session.sid];
      if (target != null) {
        _sendJmiReject(target, session.sid);
      }
      session.state = CallState.declined;
      _removeCallSession(session);
      return;
    }
    final toJid = _callPeerJidForSid(session.sid, session.peerBareJid);
    if (toJid != null) {
      await _sendJingleTerminate(toJid, session.sid, 'decline');
    }
    session.state = CallState.declined;
    _removeCallSession(session);
  }

  Future<void> endCall(CallSession session) async {
    if (_isJmiPendingOnly(session.sid)) {
      final target = Jid.fromFullJid(session.peerBareJid);
      _sendJmiRetract(target, session.sid);
      session.state = CallState.ended;
      _removeCallSession(session);
      return;
    }
    final toJid = _callPeerJidForSid(session.sid, session.peerBareJid);
    if (toJid != null) {
      await _sendJingleTerminate(toJid, session.sid, 'success');
    }
    session.state = CallState.ended;
    _removeCallSession(session);
  }

  void _startCallTimeout({
    required String sid,
    required Duration duration,
    required bool incoming,
  }) {
    _callTimeoutTimers.remove(sid)?.cancel();
    _callTimeoutTimers[sid] = Timer(duration, () {
      final session = _callSessions[sid];
      if (session == null || session.state != CallState.ringing) {
        return;
      }
      if (incoming) {
        if (_jmiIncomingPending.contains(sid)) {
          final target = _jmiProceedTargetBySid[sid];
          if (target != null) {
            _sendJmiReject(target, sid);
          }
        } else {
          final toJid = _callPeerJidForSid(session.sid, session.peerBareJid);
          if (toJid != null) {
            unawaited(_sendJingleTerminate(toJid, sid, 'timeout'));
          }
        }
        session.state = CallState.declined;
      } else {
        if (_isJmiPendingOnly(sid)) {
          _sendJmiRetract(Jid.fromFullJid(session.peerBareJid), sid);
        } else {
          final toJid = _callPeerJidForSid(session.sid, session.peerBareJid);
          if (toJid != null) {
            unawaited(_sendJingleTerminate(toJid, sid, 'timeout'));
          }
        }
        session.state = CallState.failed;
      }
      _removeCallSession(session);
    });
  }

  void _cancelCallTimeout(String sid) {
    _callTimeoutTimers.remove(sid)?.cancel();
  }

  void _failCallSession(String sid, CallState state) {
    final session = _callSessions[sid];
    if (session == null) {
      return;
    }
    _notifyCallAbortedLocally(sid, session.peerBareJid);
    session.state = state;
    _removeCallSession(session);
  }

  /// Tells the peer a call is being abandoned on our own end, so it doesn't
  /// sit forever as a half-open call on their side (e.g. Conversations'
  /// incoming-call message never getting cleaned up). Uses a JMI `retract`
  /// while we're still in the pure JMI propose/ringing phase (no Jingle
  /// session-initiate sent yet), otherwise a Jingle `session-terminate`.
  void _notifyCallAbortedLocally(String sid, String fallbackBareJid) {
    if (_isJmiPendingOnly(sid)) {
      _sendJmiRetract(Jid.fromFullJid(fallbackBareJid), sid);
      return;
    }
    final full = _callPeerFullJidBySid[sid];
    if (full == null || full.isEmpty) {
      return;
    }
    unawaited(
      _sendJingleTerminate(Jid.fromFullJid(full), sid, 'failed-application'),
    );
  }

  /// Whether call [sid] is still only in the JMI propose/ringing phase: a
  /// JMI `propose` was sent, but no Jingle `session-initiate` has gone out
  /// yet (so the peer only knows about this call via JMI, not raw Jingle).
  bool _isJmiPendingOnly(String sid) {
    return _jmiProposedMediaBySid.containsKey(sid) &&
        !_jingleInitiatedTargets.containsKey(sid);
  }

  void _startCallStatsTimer(String sid) {
    _callStatsTimers.remove(sid)?.cancel();
    _callStatsTimers[sid] = Timer.periodic(_keepaliveTuning.callStatsInterval, (
      _,
    ) {
      unawaited(_collectCallStats(sid));
    });
  }

  Future<void> _collectCallStats(String sid) async {
    final pc = _callPeerConnections[sid];
    if (pc == null) {
      return;
    }
    final reports = await pc.getStats();
    final candidateReports = <String, Map<dynamic, dynamic>>{};
    final candidatePairStateCounts = <String, int>{};
    final candidatePairReports = <String, Map<dynamic, dynamic>>{};
    Map<dynamic, dynamic>? selectedPairValues;
    String? selectedPairId;
    int? outboundBytes;
    int? inboundBytes;
    int? packetsLost;
    int? packetsReceived;
    double? jitterMs;
    double? rttMs;
    double? localAudioLevel;
    double? remoteAudioLevel;
    double? localAudioEnergy;
    double? localSamplesDuration;
    double? remoteAudioEnergy;
    double? remoteSamplesDuration;

    for (final report in reports) {
      final values = report.values;
      final type = report.type;
      if (type == 'local-candidate' || type == 'remote-candidate') {
        final reportId = report.id;
        candidateReports[reportId] = values;
        continue;
      }
      if (type == 'outbound-rtp') {
        if (_statString(values, 'kind') == 'video' ||
            _statString(values, 'mediaType') == 'video') {
          outboundBytes =
              (outboundBytes ?? 0) + (_statInt(values, 'bytesSent') ?? 0);
        }
        if (_statString(values, 'kind') == 'audio' ||
            _statString(values, 'mediaType') == 'audio') {
          final audioLevel = _statDouble(values, 'audioLevel');
          if (audioLevel != null) {
            final current = localAudioLevel;
            if (current == null || audioLevel > current) {
              localAudioLevel = audioLevel;
            }
          }
          localAudioEnergy =
              (localAudioEnergy ?? 0) +
              (_statDouble(values, 'totalAudioEnergy') ?? 0);
          localSamplesDuration =
              (localSamplesDuration ?? 0) +
              (_statDouble(values, 'totalSamplesDuration') ?? 0);
        }
      }
      if (type == 'inbound-rtp') {
        final mediaType =
            _statString(values, 'kind') ?? _statString(values, 'mediaType');
        if (mediaType == 'audio' || mediaType == 'video') {
          packetsLost =
              (packetsLost ?? 0) + (_statInt(values, 'packetsLost') ?? 0);
          packetsReceived =
              (packetsReceived ?? 0) +
              (_statInt(values, 'packetsReceived') ?? 0);
          final jitter = _statDouble(values, 'jitter');
          if (jitter != null &&
              (jitterMs == null || jitter * 1000 > jitterMs)) {
            jitterMs = jitter * 1000;
          }
        }
        if (_statString(values, 'kind') == 'video' ||
            _statString(values, 'mediaType') == 'video') {
          inboundBytes =
              (inboundBytes ?? 0) + (_statInt(values, 'bytesReceived') ?? 0);
        }
        if (_statString(values, 'kind') == 'audio' ||
            _statString(values, 'mediaType') == 'audio') {
          final audioLevel = _statDouble(values, 'audioLevel');
          if (audioLevel != null) {
            final current = remoteAudioLevel;
            if (current == null || audioLevel > current) {
              remoteAudioLevel = audioLevel;
            }
          }
          remoteAudioEnergy =
              (remoteAudioEnergy ?? 0) +
              (_statDouble(values, 'totalAudioEnergy') ?? 0);
          remoteSamplesDuration =
              (remoteSamplesDuration ?? 0) +
              (_statDouble(values, 'totalSamplesDuration') ?? 0);
        }
      }
      if (type == 'candidate-pair') {
        final state = _statString(values, 'state') ?? 'unknown';
        candidatePairStateCounts[state] =
            (candidatePairStateCounts[state] ?? 0) + 1;
        candidatePairReports[report.id] = values;
        final nominated =
            values['nominated'] == true || values['selected'] == true;
        if (state == 'succeeded' && nominated) {
          selectedPairValues = values;
          selectedPairId = report.id;
          final rtt = _statDouble(values, 'currentRoundTripTime');
          if (rtt != null) {
            rttMs = rtt * 1000;
          }
        }
      }
    }

    _logSelectedCandidatePair(
      sid: sid,
      pairId: selectedPairId,
      values: selectedPairValues,
      candidateReports: candidateReports,
    );
    // No succeeded/nominated pair yet: log the raw candidate-pair state
    // counts so we can see whether the ICE agent even started connectivity
    // checks (e.g. all pairs stuck at "waiting"/"frozen" means checks never
    // ran), or whether checks are happening but never succeeding.
    if (selectedPairValues == null && candidatePairStateCounts.isNotEmpty) {
      final summary = candidatePairStateCounts.entries
          .map((entry) => '${entry.key}=${entry.value}')
          .join(', ');
      if (_callCandidatePairSummaryBySid[sid] != summary) {
        _callCandidatePairSummaryBySid[sid] = summary;
        Log.d('XmppService', 'Call $sid candidate-pair states: $summary');
      }
    }
    // Log individual pair state transitions (e.g. "waiting" -> "in-progress"
    // -> "failed") with the local/remote candidate they connect, so a pair
    // that's permanently stuck (or one that fails while siblings succeed)
    // can be pinpointed instead of only seeing aggregate counts change.
    _logCandidatePairTransitions(
      sid: sid,
      candidatePairReports: candidatePairReports,
      candidateReports: candidateReports,
    );

    final tracker = _callStatsBySid[sid] ?? _CallStatsTracker();
    final now = DateTime.now();
    final lastAt = tracker.lastSampleAt;
    double? outboundKbps;
    double? inboundKbps;
    if (lastAt != null) {
      final deltaSeconds = now.difference(lastAt).inMilliseconds / 1000;
      if (deltaSeconds > 0) {
        if (outboundBytes != null && tracker.lastOutboundBytes != null) {
          final delta = outboundBytes - tracker.lastOutboundBytes!;
          outboundKbps = (delta * 8) / deltaSeconds / 1000;
        }
        if (inboundBytes != null && tracker.lastInboundBytes != null) {
          final delta = inboundBytes - tracker.lastInboundBytes!;
          inboundKbps = (delta * 8) / deltaSeconds / 1000;
        }
      }
    }
    double? lossRate;
    if (packetsLost != null && packetsReceived != null) {
      final total = packetsLost + packetsReceived;
      if (total > 0) {
        lossRate = packetsLost / total;
      }
    }

    final sample = CallQualitySample(
      timestamp: now,
      rttMs: rttMs,
      outboundKbps: outboundKbps,
      inboundKbps: inboundKbps,
      packetLoss: lossRate,
      jitterMs: jitterMs,
      targetVideoBitrateBps: tracker.videoBitrateTargetBps,
    );
    if (outboundBytes != null || inboundBytes != null) {
      Log.d(
        'XmppService',
        'Call $sid video media: sent=${outboundBytes ?? 0} bytes '
            '(${outboundKbps?.toStringAsFixed(1) ?? '-'} kbps), '
            'received=${inboundBytes ?? 0} bytes '
            '(${inboundKbps?.toStringAsFixed(1) ?? '-'} kbps), '
            'packets=${packetsReceived ?? 0}, lost=${packetsLost ?? 0}.',
      );
    }
    _callQualityBySid[sid] = sample;
    _callStatsBySid[sid] = tracker
      ..lastSampleAt = now
      ..lastOutboundBytes = outboundBytes
      ..lastInboundBytes = inboundBytes
      ..lastPacketsLost = packetsLost
      ..lastPacketsReceived = packetsReceived;
    _updateSpeakingState(
      sid: sid,
      tracker: tracker,
      localLevel: localAudioLevel,
      localEnergy: localAudioEnergy,
      localDuration: localSamplesDuration,
      remoteLevel: remoteAudioLevel,
      remoteEnergy: remoteAudioEnergy,
      remoteDuration: remoteSamplesDuration,
    );
    _callDiagnosticsTextBySid[sid] = _buildCallDiagnosticsText(
      sid: sid,
      candidateReports: candidateReports,
      candidatePairReports: candidatePairReports,
      candidatePairStateCounts: candidatePairStateCounts,
      selectedPairId: selectedPairId,
      selectedPairValues: selectedPairValues,
      sample: sample,
      packetsLost: packetsLost,
      packetsReceived: packetsReceived,
    );
    await _applyAdaptiveBitrate(sid, sample, tracker);
    notifyListeners();
  }

  /// Builds a full, human-readable text dump of the current call's WebRTC
  /// diagnostics, intended for an in-app debugging overlay so the user can
  /// see exactly what's happening without digging through logs: every
  /// gathered local/remote ICE candidate (and whether any are TURN/relay),
  /// the selected candidate pair if any, the state of every candidate pair,
  /// and the latest media quality numbers.
  String _buildCallDiagnosticsText({
    required String sid,
    required Map<String, Map<dynamic, dynamic>> candidateReports,
    required Map<String, Map<dynamic, dynamic>> candidatePairReports,
    required Map<String, int> candidatePairStateCounts,
    required String? selectedPairId,
    required Map<dynamic, dynamic>? selectedPairValues,
    required CallQualitySample sample,
    required int? packetsLost,
    required int? packetsReceived,
  }) {
    final buffer = StringBuffer();
    buffer.writeln('Call sid: $sid');
    buffer.writeln('Updated: ${DateTime.now().toIso8601String()}');
    buffer.writeln();

    buffer.writeln('-- Selected candidate pair --');
    if (selectedPairValues != null) {
      final localId = _statString(selectedPairValues, 'localCandidateId');
      final remoteId = _statString(selectedPairValues, 'remoteCandidateId');
      final local = localId == null ? null : candidateReports[localId];
      final remote = remoteId == null ? null : candidateReports[remoteId];
      final usingRelay =
          (local != null && _statString(local, 'candidateType') == 'relay') ||
          (remote != null && _statString(remote, 'candidateType') == 'relay');
      buffer.writeln('pair id: ${selectedPairId ?? 'unknown'}');
      buffer.writeln(
        'local:  ${local == null ? 'unknown' : _describeIceCandidate(local)}',
      );
      buffer.writeln(
        'remote: ${remote == null ? 'unknown' : _describeIceCandidate(remote)}',
      );
      buffer.writeln('using TURN/relay: ${usingRelay ? 'yes' : 'no'}');
    } else {
      buffer.writeln('(none yet - no candidate pair has succeeded)');
    }
    buffer.writeln();

    buffer.writeln('-- Candidate-pair states --');
    if (candidatePairStateCounts.isEmpty) {
      buffer.writeln('(no candidate pairs reported)');
    } else {
      for (final entry in candidatePairStateCounts.entries) {
        buffer.writeln('${entry.key}: ${entry.value}');
      }
    }
    buffer.writeln();

    buffer.writeln('-- All candidate pairs --');
    if (candidatePairReports.isEmpty) {
      buffer.writeln('(none)');
    } else {
      for (final entry in candidatePairReports.entries) {
        final values = entry.value;
        final state = _statString(values, 'state') ?? 'unknown';
        final localId = _statString(values, 'localCandidateId');
        final remoteId = _statString(values, 'remoteCandidateId');
        final local = localId == null ? null : candidateReports[localId];
        final remote = remoteId == null ? null : candidateReports[remoteId];
        final localDesc = local == null
            ? 'unknown'
            : _describeIceCandidate(local);
        final remoteDesc = remote == null
            ? 'unknown'
            : _describeIceCandidate(remote);
        buffer.writeln(
          '${entry.key} [$state] local=[$localDesc] remote=[$remoteDesc]',
        );
      }
    }
    buffer.writeln();

    buffer.writeln('-- All gathered candidates --');
    if (candidateReports.isEmpty) {
      buffer.writeln('(none)');
    } else {
      for (final entry in candidateReports.entries) {
        buffer.writeln('${entry.key}: ${_describeIceCandidate(entry.value)}');
      }
    }
    buffer.writeln();

    buffer.writeln('-- Media quality --');
    buffer.writeln(
      'RTT: ${sample.rttMs == null ? '-' : '${sample.rttMs!.toStringAsFixed(1)} ms'}',
    );
    buffer.writeln(
      'Outbound bitrate: '
      '${sample.outboundKbps == null ? '-' : '${sample.outboundKbps!.toStringAsFixed(1)} kbps'}',
    );
    buffer.writeln(
      'Inbound bitrate: '
      '${sample.inboundKbps == null ? '-' : '${sample.inboundKbps!.toStringAsFixed(1)} kbps'}',
    );
    buffer.writeln(
      'Jitter: ${sample.jitterMs == null ? '-' : '${sample.jitterMs!.toStringAsFixed(1)} ms'}',
    );
    buffer.writeln(
      'Packet loss: '
      '${sample.packetLoss == null ? '-' : '${(sample.packetLoss! * 100).toStringAsFixed(1)}%'} '
      '(lost=${packetsLost ?? 0}, received=${packetsReceived ?? 0})',
    );
    buffer.writeln(
      'Target video bitrate: '
      '${sample.targetVideoBitrateBps == null ? '-' : '${sample.targetVideoBitrateBps} bps'}',
    );
    return buffer.toString().trimRight();
  }

  Future<void> _applyAdaptiveBitrate(
    String sid,
    CallQualitySample sample,
    _CallStatsTracker tracker,
  ) async {
    final nextTarget = _callQualityController.nextTargetBitrate(
      currentBps: tracker.videoBitrateTargetBps,
      sample: sample,
    );
    if (nextTarget == null || nextTarget == tracker.videoBitrateTargetBps) {
      return;
    }
    final pc = _callPeerConnections[sid];
    if (pc == null) {
      return;
    }
    final senders = await pc.getSenders();
    for (final sender in senders) {
      final track = sender.track;
      if (track == null || track.kind != 'video') {
        continue;
      }
      final parameters = sender.parameters;
      final encodings = parameters.encodings ?? <RTCRtpEncoding>[];
      if (encodings.isEmpty) {
        encodings.add(RTCRtpEncoding());
      }
      encodings[0].maxBitrate = nextTarget;
      parameters.encodings = encodings;
      await sender.setParameters(parameters);
    }
    tracker.videoBitrateTargetBps = nextTarget;
    _callQualityBySid[sid] = CallQualitySample(
      timestamp: sample.timestamp,
      rttMs: sample.rttMs,
      outboundKbps: sample.outboundKbps,
      inboundKbps: sample.inboundKbps,
      packetLoss: sample.packetLoss,
      jitterMs: sample.jitterMs,
      targetVideoBitrateBps: nextTarget,
    );
  }

  int? _statInt(Map<dynamic, dynamic> values, String key) {
    final value = values[key];
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    if (value is String) {
      return int.tryParse(value);
    }
    return null;
  }

  double? _statDouble(Map<dynamic, dynamic> values, String key) {
    final value = values[key];
    if (value is double) {
      return value;
    }
    if (value is num) {
      return value.toDouble();
    }
    if (value is String) {
      return double.tryParse(value);
    }
    return null;
  }

  String? _statString(Map<dynamic, dynamic> values, String key) {
    final value = values[key];
    if (value is String) {
      return value;
    }
    return null;
  }

  void _updateSpeakingState({
    required String sid,
    required _CallStatsTracker tracker,
    required double? localLevel,
    required double? localEnergy,
    required double? localDuration,
    required double? remoteLevel,
    required double? remoteEnergy,
    required double? remoteDuration,
  }) {
    const threshold = 0.02;
    final nextLocal = _resolveAudioLevel(
      tracker,
      localLevel,
      localEnergy,
      localDuration,
      true,
    );
    final nextRemote = _resolveAudioLevel(
      tracker,
      remoteLevel,
      remoteEnergy,
      remoteDuration,
      false,
    );

    bool didChange = false;
    if (nextLocal != null) {
      final speaking = nextLocal > threshold;
      if (_callLocalSpeakingBySid[sid] != speaking) {
        _callLocalSpeakingBySid[sid] = speaking;
        didChange = true;
      }
    }
    if (nextRemote != null) {
      final speaking = nextRemote > threshold;
      if (_callRemoteSpeakingBySid[sid] != speaking) {
        _callRemoteSpeakingBySid[sid] = speaking;
        didChange = true;
      }
    }
    if (didChange) {
      notifyListeners();
    }
  }

  void _logSelectedCandidatePair({
    required String sid,
    required String? pairId,
    required Map<dynamic, dynamic>? values,
    required Map<String, Map<dynamic, dynamic>> candidateReports,
  }) {
    if (values == null) {
      return;
    }
    final localId = _statString(values, 'localCandidateId');
    final remoteId = _statString(values, 'remoteCandidateId');
    final local = localId == null ? null : candidateReports[localId];
    final remote = remoteId == null ? null : candidateReports[remoteId];
    final localDesc = local == null ? 'unknown' : _describeIceCandidate(local);
    final remoteDesc = remote == null
        ? 'unknown'
        : _describeIceCandidate(remote);
    final rtt = _statDouble(values, 'currentRoundTripTime');
    final rttMs = rtt == null
        ? ''
        : ' rtt=${(rtt * 1000).toStringAsFixed(1)}ms';
    final summary =
        'pair=${pairId ?? 'unknown'} local=[$localDesc] remote=[$remoteDesc]$rttMs';
    if (_callSelectedCandidateSummaryBySid[sid] == summary) {
      return;
    }
    _callSelectedCandidateSummaryBySid[sid] = summary;
    Log.d('XmppService', 'Call $sid selected ICE $summary');
  }

  void _logCandidatePairTransitions({
    required String sid,
    required Map<String, Map<dynamic, dynamic>> candidatePairReports,
    required Map<String, Map<dynamic, dynamic>> candidateReports,
  }) {
    final lastStates = _callCandidatePairStatesBySid.putIfAbsent(sid, () => {});
    for (final entry in candidatePairReports.entries) {
      final pairId = entry.key;
      final values = entry.value;
      final state = _statString(values, 'state') ?? 'unknown';
      if (lastStates[pairId] == state) {
        continue;
      }
      lastStates[pairId] = state;
      final localId = _statString(values, 'localCandidateId');
      final remoteId = _statString(values, 'remoteCandidateId');
      final local = localId == null ? null : candidateReports[localId];
      final remote = remoteId == null ? null : candidateReports[remoteId];
      final localDesc = local == null
          ? 'unknown'
          : _describeIceCandidate(local);
      final remoteDesc = remote == null
          ? 'unknown'
          : _describeIceCandidate(remote);
      Log.d(
        'XmppService',
        'Call $sid candidate-pair $pairId -> $state '
            'local=[$localDesc] remote=[$remoteDesc]',
      );
    }
  }

  String _describeIceCandidate(Map<dynamic, dynamic> values) {
    final type = _statString(values, 'candidateType') ?? 'unknown';
    final protocol = _statString(values, 'protocol') ?? 'unknown';
    final ip =
        _statString(values, 'ip') ?? _statString(values, 'address') ?? '?';
    final port = _statInt(values, 'port');
    final network = _statString(values, 'networkType');
    final relayProto = _statString(values, 'relayProtocol');
    final details = <String>[
      type,
      protocol,
      '$ip:${port ?? 0}',
      if (network != null && network.isNotEmpty) 'net=$network',
      if (relayProto != null && relayProto.isNotEmpty) 'relay=$relayProto',
    ];
    return details.join(' ');
  }

  double? _resolveAudioLevel(
    _CallStatsTracker tracker,
    double? level,
    double? totalEnergy,
    double? totalDuration,
    bool isLocal,
  ) {
    if (level != null) {
      return level;
    }
    if (totalEnergy == null || totalDuration == null) {
      return null;
    }
    final lastEnergy = isLocal
        ? tracker.lastLocalAudioEnergy
        : tracker.lastRemoteAudioEnergy;
    final lastDuration = isLocal
        ? tracker.lastLocalSamplesDuration
        : tracker.lastRemoteSamplesDuration;
    tracker
      ..lastLocalAudioEnergy = isLocal
          ? totalEnergy
          : tracker.lastLocalAudioEnergy
      ..lastRemoteAudioEnergy = isLocal
          ? tracker.lastRemoteAudioEnergy
          : totalEnergy
      ..lastLocalSamplesDuration = isLocal
          ? totalDuration
          : tracker.lastLocalSamplesDuration
      ..lastRemoteSamplesDuration = isLocal
          ? tracker.lastRemoteSamplesDuration
          : totalDuration;
    if (lastEnergy == null || lastDuration == null) {
      return null;
    }
    final deltaEnergy = totalEnergy - lastEnergy;
    final deltaDuration = totalDuration - lastDuration;
    if (deltaEnergy <= 0 || deltaDuration <= 0) {
      return null;
    }
    final rms = (deltaEnergy / deltaDuration).clamp(0.0, 1.0);
    return rms.toDouble();
  }

  void toggleCallMute(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return;
    }
    final muted = !(_callMutedBySid[key] ?? false);
    _callMutedBySid[key] = muted;
    final stream = _callLocalStreamBySid[key];
    if (stream != null) {
      for (final track in stream.getAudioTracks()) {
        track.enabled = !muted;
      }
    }
    notifyListeners();
  }

  void toggleCallVideo(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    if (key == null) {
      return;
    }
    final enabled = !(_callVideoEnabledBySid[key] ?? true);
    _callVideoEnabledBySid[key] = enabled;
    _applyLocalVideoTrackEnabled(key);
    notifyListeners();
  }

  void _applyLocalVideoTrackEnabled(String sid) {
    final enabled =
        (_callVideoEnabledBySid[sid] ?? true) &&
        (_callRemoteAllowsVideoBySid[sid] ?? true);
    final stream =
        _callLocalPreviewStreamBySid[sid] ?? _callLocalStreamBySid[sid];
    if (stream != null) {
      for (final track in stream.getVideoTracks()) {
        track.enabled = enabled;
      }
    }
  }

  /// Whether the call with [bareJid] was negotiated as audio-only but is
  /// active and could be upgraded to video via [upgradeCallToVideo].
  bool canUpgradeCallToVideo(String bareJid) {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    final session = key == null ? null : _callSessions[key];
    return key != null &&
        session != null &&
        !session.video &&
        session.state == CallState.active &&
        _callPeerConnections.containsKey(key) &&
        !_callVideoUpgradePendingBySid.contains(key);
  }

  /// Upgrades an audio-only call with [bareJid] to video, by negotiating a
  /// brand-new video `m=` section into the already-established session via
  /// Jingle `content-add`/`content-accept` (XEP-0166 §7.2), instead of
  /// renegotiating the whole call. We never force the remote to send video
  /// back — we only offer to add our own camera and let them accept,
  /// receive-only, or reject it. Returns `null` on success, or a
  /// user-facing error message on failure (the local camera track and any
  /// state changes are rolled back in that case).
  Future<String?> upgradeCallToVideo(String bareJid) async {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    final session = key == null ? null : _callSessions[key];
    final pc = key == null ? null : _callPeerConnections[key];
    final jingle = _jingleManager;
    if (key == null || session == null || pc == null || jingle == null) {
      return 'No active call.';
    }
    if (session.state != CallState.active) {
      return 'Call is not active.';
    }
    if (session.video) {
      return null;
    }
    if (!_callVideoUpgradePendingBySid.add(key)) {
      return 'Video upgrade already in progress.';
    }
    WebRtcMediaStreamHandle? capture;
    try {
      final handle = await _mediaSession.createAdditionalStream(
        audio: false,
        video: true,
        videoDeviceId: _preferredVideoInputId,
      );
      if (handle is! WebRtcMediaStreamHandle ||
          handle.stream.getVideoTracks().isEmpty) {
        await handle.dispose();
        return 'Unable to access the camera.';
      }
      capture = handle;
      final videoTrack = capture.stream.getVideoTracks().first;
      await pc.addTrack(videoTrack, capture.stream);
      final offer = await pc.createOffer({
        'offerToReceiveAudio': true,
        'offerToReceiveVideo': true,
      });
      await pc.setLocalDescription(offer);
      final mappings = mapSdpToJingleContents(sdp: offer.sdp ?? '');
      final videoMapping = mappings
          .where((mapping) => mapping.description.media == 'video')
          .firstOrNull;
      if (videoMapping == null) {
        return 'Unable to build a video offer.';
      }
      final localDescriptions = Map<String, JingleRtpDescription>.from(
        _callLocalDescriptionsBySid[key] ?? const {},
      );
      final localTransports = Map<String, JingleIceTransport>.from(
        _callLocalTransportsBySid[key] ?? const {},
      );
      localDescriptions[videoMapping.contentName] = videoMapping.description;
      localTransports[videoMapping.contentName] = videoMapping.transport;
      _callLocalDescriptionsBySid[key] = localDescriptions;
      _callLocalTransportsBySid[key] = localTransports;
      _callContentNamesBySid[key] = localDescriptions.keys.toList(
        growable: false,
      );
      _callLocalPreviewStreamBySid[key] = capture.stream;
      notifyListeners();
      final target = _callPeerJidForSid(key, session.peerBareJid);
      if (target == null) {
        return 'Unable to resolve the peer.';
      }
      final localRole = session.direction == CallDirection.outgoing
          ? 'initiator'
          : 'responder';
      final completer = Completer<JingleSessionEvent?>();
      _pendingContentAddCompleters[key] = completer;
      final iq = jingle.buildContentAdd(
        to: target,
        sid: key,
        content: JingleContent(
          name: videoMapping.contentName,
          creator: localRole,
          rtpDescription: videoMapping.description,
          iceTransport: videoMapping.transport,
          senders: 'both',
        ),
      );
      unawaited(_sendIqAndAwait(iq));
      final response = await completer.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () => null,
      );
      _pendingContentAddCompleters.remove(key);
      if (response == null) {
        _callLocalPreviewStreamBySid.remove(key);
        final senders = await pc.getSenders();
        final matchingSender = senders
            .where((rtpSender) => rtpSender.track?.id == videoTrack.id)
            .firstOrNull;
        if (matchingSender != null) {
          await pc.removeTrack(matchingSender);
        }
        notifyListeners();
        return 'The other side did not accept video.';
      }
      return null;
    } catch (error) {
      Log.w('XmppService', 'Unable to upgrade call $key to video: $error');
      return 'Unable to start video.';
    } finally {
      _callVideoUpgradePendingBySid.remove(key);
    }
  }

  Future<void> toggleCallRemoteVideo(String bareJid) async {
    final key = _callSessionByPeerKey[_callPeerKeyForJid(bareJid)];
    final session = key == null ? null : _callSessions[key];
    if (key == null || session == null || !session.video) {
      return;
    }
    final enabled = !(_callRemoteVideoEnabledBySid[key] ?? true);
    _callRemoteVideoEnabledBySid[key] = enabled;
    notifyListeners();
    final descriptions = _callRemoteDescriptionsBySid[key];
    final videoEntry = descriptions?.entries
        .where((entry) => entry.value.media.toLowerCase() == 'video')
        .firstOrNull;
    final target = _callPeerJidForSid(key, session.peerBareJid);
    final jingle = _jingleManager;
    if (videoEntry == null || target == null || jingle == null) {
      return;
    }
    final localRole = session.direction == CallDirection.outgoing
        ? 'initiator'
        : 'responder';
    final iq = jingle.buildContentModify(
      to: target,
      sid: key,
      content: JingleContent(
        name: videoEntry.key,
        creator: 'initiator',
        senders: enabled ? 'both' : localRole,
      ),
    );
    await _sendIqAndAwait(iq);
  }

  void _removeCallSession(CallSession session) {
    _finishCallMessage(session);
    _callTimeoutTimers.remove(session.sid)?.cancel();
    _callStatsTimers.remove(session.sid)?.cancel();
    _callStatsBySid.remove(session.sid);
    _callQualityBySid.remove(session.sid);
    _callDiagnosticsTextBySid.remove(session.sid);
    _callPeerFullJidBySid.remove(session.sid);
    _callAcceptedBySid.remove(session.sid);
    _callAcceptingBySid.remove(session.sid);
    _callLoggedIceQueueBySid.remove(session.sid);
    _callSelectedCandidateSummaryBySid.remove(session.sid);
    _callCandidatePairSummaryBySid.remove(session.sid);
    _callCandidatePairStatesBySid.remove(session.sid);
    _callRemoteDescriptionSetBySid.remove(session.sid);
    _pendingRemoteCandidatesBySid.remove(session.sid);
    final jingleSpan = _jingleSetupTransactions.remove(session.sid);
    if (jingleSpan != null) {
      final status = switch (session.state) {
        CallState.failed => const SpanStatus.internalError(),
        CallState.declined => const SpanStatus.cancelled(),
        _ => const SpanStatus.ok(),
      };
      _finishSpan(jingleSpan, status: status);
    }
    _jmiProceedTargetBySid.remove(session.sid);
    _jmiIncomingPending.remove(session.sid);
    _jmiAutoAcceptBySid.remove(session.sid);
    _jmiProposedMediaBySid.remove(session.sid);
    _pendingIceCandidatesBySid.remove(session.sid);
    _jingleInitiatedTargets.remove(session.sid);
    final pc = _callPeerConnections.remove(session.sid);
    pc?.close();
    _callLocalStreamBySid.remove(session.sid);
    _callLocalPreviewStreamBySid.remove(session.sid);
    _callRemoteStreamBySid.remove(session.sid);
    final replacementCapture = _replacementVideoCaptureBySid.remove(
      session.sid,
    );
    unawaited(replacementCapture?.dispose());
    _callMediaKindBySid.remove(session.sid);
    _callLocalDescriptionsBySid.remove(session.sid);
    _callRemoteDescriptionsBySid.remove(session.sid);
    _callLocalTransportsBySid.remove(session.sid);
    _callRemoteTransportsBySid.remove(session.sid);
    _callContentNamesBySid.remove(session.sid);
    _callLocalBundleBySid.remove(session.sid);
    _callRemoteBundleBySid.remove(session.sid);
    _callBundleTransportNameBySid.remove(session.sid);
    _callRemoteBundleGroupOrderBySid.remove(session.sid);
    _callMutedBySid.remove(session.sid);
    _callVideoEnabledBySid.remove(session.sid);
    _callRemoteVideoEnabledBySid.remove(session.sid);
    _callRemoteAllowsVideoBySid.remove(session.sid);
    _callLocalVideoRevisionBySid.remove(session.sid);
    _callLocalSpeakingBySid.remove(session.sid);
    _callRemoteSpeakingBySid.remove(session.sid);
    _callStartedAtBySid.remove(session.sid);
    _callSessionEndedHandler?.call(session);
    _callSessions.remove(session.sid);
    _callSessionByPeerKey.remove(_callPeerKeyForJid(session.peerBareJid));
    unawaited(_mediaSession.stop());
    notifyListeners();
  }

  void _upsertCallMessage(CallSession session) {
    final bareJid = _bareJid(session.peerBareJid);
    _ensureContact(bareJid);
    final list = _messages.putIfAbsent(bareJid, () => <ChatMessage>[]);
    if (list.any((message) => message.callSid == session.sid)) {
      return;
    }
    final self = _currentUserBareJid ?? _connection?.fullJid.userAtDomain ?? '';
    final outgoing = session.direction == CallDirection.outgoing;
    _insertMessageOrdered(
      list,
      ChatMessage(
        from: outgoing ? self : bareJid,
        to: outgoing ? bareJid : self,
        body: session.video ? 'Video call' : 'Voice call',
        timestamp: DateTime.now(),
        outgoing: outgoing,
        messageId: 'call-${session.sid}',
        rawXml: '<jmi sid="${session.sid}"/>',
        callSid: session.sid,
        callVideo: session.video,
        callStatus: 'ringing',
        reactions: const {},
      ),
    );
    _messagePersistor?.call(bareJid, List.unmodifiable(list));
  }

  void _markCallActive(CallSession session) {
    final startedAt = _callStartedAtBySid.putIfAbsent(
      session.sid,
      DateTime.now,
    );
    _updateCallMessage(session, status: 'active', startedAt: startedAt);
  }

  void _finishCallMessage(CallSession session) {
    final startedAt = _callStartedAtBySid[session.sid];
    final status = startedAt != null
        ? 'finished'
        : switch (session.direction) {
            CallDirection.incoming => 'missed',
            CallDirection.outgoing => switch (session.state) {
              CallState.declined => 'declined',
              CallState.failed => 'failed',
              _ => 'cancelled',
            },
          };
    _updateCallMessage(
      session,
      status: status,
      startedAt: startedAt,
      endedAt: DateTime.now(),
    );
  }

  void _updateCallMessage(
    CallSession session, {
    required String status,
    DateTime? startedAt,
    DateTime? endedAt,
  }) {
    final bareJid = _bareJid(session.peerBareJid);
    final list = _messages[bareJid];
    if (list == null) {
      return;
    }
    final index = list.indexWhere((message) => message.callSid == session.sid);
    if (index == -1) {
      return;
    }
    list[index] = list[index].copyWith(
      callStatus: status,
      callStartedAt: startedAt,
      callEndedAt: endedAt,
    );
    _messagePersistor?.call(bareJid, List.unmodifiable(list));
  }

  CallSession? callSessionBySid(String sid) {
    return _callSessions[sid];
  }

  Future<void> acceptCallBySid(String sid) async {
    final session = _callSessions[sid];
    if (session == null || session.direction != CallDirection.incoming) {
      return;
    }
    await acceptCall(session);
  }

  Future<void> declineCallBySid(String sid) async {
    final session = _callSessions[sid];
    if (session == null || session.direction != CallDirection.incoming) {
      return;
    }
    await declineCall(session);
  }

  void _handleJmiMessage(MessageStanza stanza, JmiAction action) {
    final fromJid = stanza.fromJid;
    final fromBare = fromJid?.userAtDomain ?? '';
    if (fromJid == null || fromBare.isEmpty) {
      return;
    }
    switch (action) {
      case JmiAction.propose:
        final propose = parseJmiPropose(stanza);
        if (propose == null) {
          return;
        }
        // A proposal from our own bare JID can originate on another logged-in
        // resource. That is a valid call target (for example, phone to
        // desktop). The SID check below suppresses the originating resource's
        // own carbon/echo without rejecting the proposal on sibling devices.
        if (_callSessions.containsKey(propose.sid)) {
          return;
        }
        _jmiProceedTargetBySid[propose.sid] = fromJid;
        _jmiIncomingPending.add(propose.sid);
        final contents = propose.descriptions
            .map(
              (description) => JingleContent(
                name: description.media,
                creator: 'initiator',
                rtpDescription: description,
              ),
            )
            .toList(growable: false);
        if (contents.isEmpty) {
          return;
        }
        final content = contents.first;
        _handleIncomingCall(
          JingleSessionEvent(
            action: JingleAction.sessionInitiate,
            sid: propose.sid,
            from: fromJid,
            to: _connection?.fullJid ?? fromJid,
            stanza: IqStanza(propose.sid, IqStanzaType.SET),
            content: content,
            contents: contents,
          ),
          contents,
        );
        _sendJmiRinging(fromJid, propose.sid);
        return;
      case JmiAction.proceed:
        final sid = parseJmiSid(stanza);
        if (sid == null) {
          Log.w('XmppService', 'Received JMI proceed without a session id.');
          return;
        }
        Log.d(
          'XmppService',
          'Call $sid received JMI proceed from '
              '${fromJid.fullJid ?? fromJid.userAtDomain}.',
        );
        _storeCallPeerFullJid(sid, fromJid);
        unawaited(_sendPendingJingleInitiate(sid, fromJid));
        return;
      case JmiAction.reject:
      case JmiAction.retract:
        final sid = parseJmiSid(stanza);
        if (sid == null) {
          return;
        }
        final session = _callSessions[sid];
        if (session != null) {
          session.state = action == JmiAction.reject
              ? CallState.declined
              : CallState.ended;
          _removeCallSession(session);
        }
        return;
      case JmiAction.ringing:
        final sid = parseJmiSid(stanza);
        if (sid == null) {
          return;
        }
        Log.d(
          'XmppService',
          'Call $sid received JMI ringing from '
              '${fromJid.fullJid ?? fromJid.userAtDomain}.',
        );
        return;
    }
  }

  void _sendJmiMessage(Jid to, XmppElement child, {String? fallbackBody}) {
    final message = MessageStanza(
      AbstractStanza.getRandomId(),
      MessageStanzaType.CHAT,
    );
    message.toJid = to;
    message.fromJid = _connection?.fullJid;
    if (fallbackBody != null && fallbackBody.isNotEmpty) {
      message.body = fallbackBody;
      message.addChild(buildJmiFallbackElement(fallbackBody));
    }
    message.addChild(child);
    _connection?.writeStanza(message);
  }

  void _sendJmiPropose(
    String bareJid,
    String sid,
    List<JingleRtpDescription> descriptions,
  ) {
    final to = Jid.fromFullJid(bareJid);
    if (descriptions.isEmpty) {
      return;
    }
    // Deliberately no fallback <body>/<fallback> here (unlike the XEP-0428
    // pattern used elsewhere): some receiving clients (e.g. Conversations)
    // only route a message into their Jingle Message Initiation handling
    // when it has no visible body, and their XEP-0428 fallback detection
    // does not recognize a fallback scoped to urn:xmpp:jingle-message:0.
    // Adding a body here causes those clients to treat the whole stanza as
    // a plain chat message and never ring. XEP-0353's own example likewise
    // sends `propose` without a body.
    _sendJmiMessage(
      to,
      buildJmiProposeElement(sid: sid, descriptions: descriptions),
    );
  }

  void _sendJmiProceed(Jid to, String sid) {
    Log.d(
      'XmppService',
      'Call $sid sending JMI proceed to ${to.fullJid ?? to.userAtDomain}.',
    );
    _sendJmiMessage(to, buildJmiProceedElement(sid: sid));
  }

  void _sendJmiReject(Jid to, String sid) {
    _sendJmiMessage(to, buildJmiRejectElement(sid: sid));
  }

  void _sendJmiRinging(Jid to, String sid) {
    _sendJmiMessage(to, buildJmiRingingElement(sid: sid));
  }

  void _sendJmiRetract(Jid to, String sid) {
    _sendJmiMessage(to, buildJmiRetractElement(sid: sid));
  }

  List<JingleRtpDescription> _buildJmiProposeDescriptions(
    List<JingleSdpMapping> mappings,
  ) {
    final byMedia = <String, JingleRtpDescription>{};
    for (final mapping in mappings) {
      final media = mapping.description.media;
      if (media.isEmpty || byMedia.containsKey(media)) {
        continue;
      }
      byMedia[media] = JingleRtpDescription(
        media: media,
        payloadTypes: const [],
        rtcpFeedback: const [],
        headerExtensions: const [],
        sources: const [],
        sourceGroups: const [],
      );
    }
    if (byMedia.isEmpty) {
      return const [];
    }
    final ordered = <JingleRtpDescription>[];
    if (byMedia.containsKey('audio')) {
      ordered.add(byMedia['audio']!);
    }
    if (byMedia.containsKey('video')) {
      ordered.add(byMedia['video']!);
    }
    for (final entry in byMedia.entries) {
      if (entry.key == 'audio' || entry.key == 'video') {
        continue;
      }
      ordered.add(entry.value);
    }
    return ordered;
  }

  Future<void> _sendPendingJingleInitiate(String sid, Jid to) async {
    final requestedTarget = to.fullJid ?? to.userAtDomain;
    Log.d(
      'XmppService',
      'Call $sid preparing Jingle session-initiate for $requestedTarget.',
    );
    final jingle = _jingleManager;
    if (jingle == null) {
      Log.w(
        'XmppService',
        'Call $sid cannot send session-initiate: Jingle is not initialized.',
      );
      return;
    }
    _storeCallPeerFullJid(sid, to);
    final targetKey = requestedTarget;
    if (targetKey.isEmpty) {
      Log.w(
        'XmppService',
        'Call $sid cannot send session-initiate: target JID is empty.',
      );
      return;
    }
    final previousTarget = _jingleInitiatedTargets[sid];
    if (previousTarget == targetKey) {
      Log.d(
        'XmppService',
        'Call $sid already sent session-initiate to $targetKey.',
      );
      return;
    }
    final descriptions = _callLocalDescriptionsBySid[sid];
    final transports = _callLocalTransportsBySid[sid];
    if (descriptions == null || transports == null) {
      Log.w(
        'XmppService',
        'Call $sid cannot send session-initiate: local descriptions '
            'or transports are missing.',
      );
      return;
    }
    final contents = _buildCallContents(descriptions, transports);
    final proposedMedia = _jmiProposedMediaBySid[sid];
    final filteredContents = proposedMedia == null
        ? contents
        : contents
              .where(
                (content) =>
                    proposedMedia.contains(content.rtpDescription?.media ?? ''),
              )
              .toList(growable: false);
    if (proposedMedia != null && filteredContents.isEmpty) {
      Log.w(
        'XmppService',
        'No matching Jingle contents for proposed media "${proposedMedia.join(', ')}".',
      );
      _failCallSession(sid, CallState.failed);
      return;
    }
    if (filteredContents.isEmpty) {
      Log.w(
        'XmppService',
        'Call $sid cannot send session-initiate: no Jingle contents were built.',
      );
      return;
    }
    final toJid = _callPeerJidForSid(sid, to.userAtDomain);
    if (toJid == null) {
      Log.w(
        'XmppService',
        'Call $sid cannot send session-initiate: no full peer JID is available.',
      );
      _failCallSession(sid, CallState.failed);
      return;
    }
    final iq = jingle.buildRtpSessionInitiateMulti(
      to: toJid,
      sid: sid,
      contents: filteredContents,
    );
    if (_callLocalBundleBySid[sid] == true) {
      attachBundleGroup(
        iq,
        bundleGroupNamesForContents(filteredContents),
        groupingNamespace: _jingleGroupingNamespace,
        groupingBundle: _jingleGroupingBundle,
      );
    }
    _jingleInitiatedTargets[sid] = toJid.fullJid ?? toJid.userAtDomain;
    Log.d(
      'XmppService',
      'Call $sid sending Jingle session-initiate to '
          '${toJid.fullJid ?? toJid.userAtDomain} with '
          '${filteredContents.length} content(s).',
    );
    _flushPendingIceCandidates(sid);
    final result = await _sendIqAndAwait(iq);
    if (result == null || result.type != IqStanzaType.RESULT) {
      final outcome = result == null
          ? 'timed out'
          : 'returned ${result.type.name}'
                '${result.type == IqStanzaType.ERROR ? ' (${_iqErrorCondition(result) ?? 'unknown error'})' : ''}';
      Log.w('XmppService', 'Call $sid Jingle session-initiate $outcome.');
      if (_callSessions[sid]?.state == CallState.active) {
        Log.d(
          'XmppService',
          'Call $sid is already active; ignoring the late initiate failure.',
        );
        return;
      }
      _failCallSession(sid, CallState.failed);
      return;
    }
    Log.d('XmppService', 'Call $sid Jingle session-initiate was acknowledged.');
  }

  Future<void> _applyRemoteDescriptionsForCall({
    required String sid,
    required List<JingleContent> contents,
    required CallDirection direction,
    required String sdpType,
  }) async {
    if (contents.isEmpty) {
      return;
    }
    _storeRemoteCallContents(sid, contents);
    if (direction == CallDirection.incoming) {
      return;
    }
    final pc = _callPeerConnections[sid];
    if (pc == null) {
      return;
    }
    final remoteDescriptions = _callRemoteDescriptionsBySid[sid] ?? {};
    final remoteTransports = _callRemoteTransportsBySid[sid] ?? {};
    if (remoteDescriptions.isEmpty || remoteTransports.isEmpty) {
      return;
    }
    final sdp = buildMinimalSdpFromJingleContents(
      contents: _buildCallContents(remoteDescriptions, remoteTransports),
      bundle: _callRemoteBundleBySid[sid] ?? false,
    );
    await pc.setRemoteDescription(RTCSessionDescription(sdp, sdpType));
    _markRemoteDescriptionSet(sid, pc);
  }

  void _handleJingleTransportInfo(JingleSessionEvent event) {
    final transport = event.content?.iceTransport;
    if (transport == null) {
      return;
    }
    final contentName = event.content?.name ?? '';
    if (contentName.isEmpty) {
      return;
    }
    final remoteTransports =
        _callRemoteTransportsBySid[event.sid] ?? <String, JingleIceTransport>{};
    final existing = remoteTransports[contentName];
    remoteTransports[contentName] = existing == null
        ? transport
        : mergeIceTransports(existing, transport);
    _callRemoteTransportsBySid[event.sid] = remoteTransports;
    // Note: a peer connection may not exist yet at this point (e.g. the
    // remote side can start trickling candidates immediately after
    // session-initiate, well before Wimsy finishes creating the answerer's
    // RTCPeerConnection and media session). Candidates are queued below in
    // that case too, instead of being dropped, so no media/content is lost.
    final pc = _callPeerConnections[event.sid];
    final mid = contentName;
    for (final candidate in transport.candidates) {
      Log.d(
        'XmppService',
        'Call ${event.sid} remote ICE candidate ${candidate.type} '
            '${candidate.protocol} ${candidate.ip}:${candidate.port} '
            'comp=${candidate.component} content=$contentName',
      );
      final candidateLine = buildCandidateLine(candidate);
      final rtcCandidate = RTCIceCandidate(candidateLine, mid, null);
      if (pc == null || !_callRemoteDescriptionSetBySid.contains(event.sid)) {
        // Either there's no peer connection yet, or the remote SDP hasn't
        // been applied to it yet. Calling addCandidate() too early can race
        // with setRemoteDescription() on some WebRTC backends and silently
        // fail to wire the candidate into the ICE agent, so queue it and
        // flush once the remote description is set.
        _pendingRemoteCandidatesBySid
            .putIfAbsent(event.sid, () => [])
            .add(rtcCandidate);
        Log.d(
          'XmppService',
          'Call ${event.sid} queued remote ICE candidate for '
              'content=$contentName until remote description is set.',
        );
        continue;
      }
      _applyRemoteIceCandidate(event.sid, pc, rtcCandidate, contentName);
    }
  }

  /// Marks the remote description as applied to [pc] for call [sid], and
  /// flushes any remote ICE candidates that arrived before it was set.
  void _markRemoteDescriptionSet(String sid, RTCPeerConnection pc) {
    _callRemoteDescriptionSetBySid.add(sid);
    final pending = _pendingRemoteCandidatesBySid.remove(sid);
    if (pending == null || pending.isEmpty) {
      return;
    }
    Log.d(
      'XmppService',
      'Call $sid flushing ${pending.length} queued remote ICE candidate(s) '
          'now that remote description is set.',
    );
    for (final candidate in pending) {
      _applyRemoteIceCandidate(sid, pc, candidate, candidate.sdpMid ?? '');
    }
  }

  void _applyRemoteIceCandidate(
    String sid,
    RTCPeerConnection pc,
    RTCIceCandidate candidate,
    String contentName,
  ) {
    unawaited(
      pc
          .addCandidate(candidate)
          .then((_) {
            Log.d(
              'XmppService',
              'Call $sid addCandidate succeeded for content=$contentName '
                  '(${candidate.candidate})',
            );
          })
          .catchError((Object error) {
            Log.w(
              'XmppService',
              'Call $sid addCandidate FAILED for content=$contentName '
                  '(${candidate.candidate}): $error',
            );
          }),
    );
  }

  Future<RTCPeerConnection?> _createPeerConnection({
    required String sid,
    required String peerBareJid,
    required CallMediaKind kind,
    required bool bundle,
  }) async {
    final config = <String, dynamic>{
      'iceServers': _iceServers,
      'bundlePolicy': bundle ? 'max-bundle' : 'max-compat',
    };
    final pc = await createPeerConnection(config);
    _callPeerConnections[sid] = pc;
    MediaStreamHandle handle;
    try {
      handle = await _mediaSession.start(
        audio: true,
        video: kind == CallMediaKind.video,
        audioDeviceId: _preferredAudioInputId,
        videoDeviceId: _preferredVideoInputId,
      );
    } catch (error) {
      Log.w('XmppService', 'Unable to start media session: $error');
      await pc.close();
      _callPeerConnections.remove(sid);
      return null;
    }
    if (handle is WebRtcMediaStreamHandle) {
      _callLocalStreamBySid[sid] = handle.stream;
      for (final track in handle.stream.getTracks()) {
        await pc.addTrack(track, handle.stream);
      }
    }
    pc.onTrack = (event) {
      Log.d(
        'XmppService',
        'Call $sid received remote ${event.track.kind} track '
            'with ${event.streams.length} stream(s).',
      );
      if (event.streams.isNotEmpty) {
        final incomingStream = event.streams.first;
        final currentStream = _callRemoteStreamBySid[sid];
        // Audio and video can arrive in separate onTrack callbacks. Keep the
        // stream containing video once it arrives so a later audio callback
        // cannot leave the video renderer attached to an audio-only stream.
        if (event.track.kind == 'video' || currentStream == null) {
          _callRemoteStreamBySid[sid] = incomingStream;
        }
        notifyListeners();
      } else {
        // Unified Plan peers are allowed to deliver a track without an
        // associated MediaStream. Linux does this for some negotiated calls,
        // so assemble a renderer-compatible stream instead of dropping it.
        unawaited(_attachStreamlessRemoteTrack(sid, event.track));
      }
    };
    pc.onSignalingState = (state) {
      Log.d('XmppService', 'Call $sid signaling state: $state');
    };
    pc.onIceGatheringState = (state) {
      Log.d('XmppService', 'Call $sid ICE gathering state: $state');
    };
    pc.onIceConnectionState = (state) {
      Log.d('XmppService', 'Call $sid ICE connection state: $state');
    };
    pc.onConnectionState = (state) {
      Log.d('XmppService', 'Call $sid connection state: $state');
    };
    pc.onIceCandidate = (candidate) {
      if (candidate.candidate == null || candidate.candidate!.isEmpty) {
        return;
      }
      final parsed = parseIceCandidate(candidate.candidate);
      if (parsed != null) {
        Log.d(
          'XmppService',
          'Call $sid local ICE candidate ${parsed.type} ${parsed.protocol} '
              '${parsed.ip}:${parsed.port} comp=${parsed.component}',
        );
      }
      void dispatch() {
        final transports = _callLocalTransportsBySid[sid];
        if (transports == null || transports.isEmpty) {
          _queueIceCandidate(sid, candidate);
          return;
        }
        _sendIceCandidate(
          sid: sid,
          candidate: candidate,
          peerBareJid: peerBareJid,
          defaultKind: kind,
        );
      }

      // Docker/libvirt bridge addresses are plausible but usually a poor
      // choice of candidate for a call between two other hosts. Rather
      // than dropping them outright (some real networks legitimately use
      // the same private ranges, e.g. aircraft/corporate Wi-Fi), just
      // deprioritize them: delay sending them to the peer so trickle ICE
      // gives candidates from other interfaces a head start to be tried
      // first, without ever losing them as a fallback option.
      if (parsed != null && isLikelyVirtualBridgeCandidate(parsed)) {
        Log.d(
          'XmppService',
          'Call $sid deprioritizing likely virtualization-bridge candidate '
              '${parsed.ip}:${parsed.port}; delaying send by '
              '${_virtualBridgeCandidateDelay.inSeconds}s.',
        );
        Future.delayed(_virtualBridgeCandidateDelay, () {
          if (_callPeerConnections.containsKey(sid)) {
            dispatch();
          }
        });
        return;
      }
      dispatch();
    };
    return pc;
  }

  /// How long to delay sending likely Docker/libvirt bridge candidates to
  /// the peer, relative to other candidates, so more promising candidates
  /// (real LAN/public interfaces) get a head start during trickle ICE.
  static const Duration _virtualBridgeCandidateDelay = Duration(seconds: 2);

  Future<void> _attachStreamlessRemoteTrack(
    String sid,
    MediaStreamTrack track,
  ) async {
    var stream = _callRemoteStreamBySid[sid];
    if (stream == null) {
      stream = await createLocalMediaStream('remote-$sid');
      if (!_callPeerConnections.containsKey(sid)) {
        await stream.dispose();
        return;
      }
      _callRemoteStreamBySid[sid] = stream;
    }
    if (!stream.getTracks().any((existing) => existing.id == track.id)) {
      await stream.addTrack(track);
    }
    notifyListeners();
  }

  void _queueIceCandidate(String sid, RTCIceCandidate candidate) {
    final pending = _pendingIceCandidatesBySid.putIfAbsent(sid, () => []);
    pending.add(candidate);
  }

  void _flushPendingIceCandidates(String sid) {
    final pending = _pendingIceCandidatesBySid.remove(sid);
    if (pending == null || pending.isEmpty) {
      return;
    }
    final session = _callSessions[sid];
    final peerBare = session?.peerBareJid ?? '';
    if (peerBare.isEmpty) {
      return;
    }
    final defaultKind = session?.video == true
        ? CallMediaKind.video
        : CallMediaKind.audio;
    for (final candidate in pending) {
      _sendIceCandidate(
        sid: sid,
        candidate: candidate,
        peerBareJid: peerBare,
        defaultKind: defaultKind,
      );
    }
  }

  void _sendIceCandidate({
    required String sid,
    required RTCIceCandidate candidate,
    required String peerBareJid,
    required CallMediaKind defaultKind,
  }) {
    final session = _callSessions[sid];
    if (session != null &&
        session.direction == CallDirection.outgoing &&
        !_callAcceptedBySid.contains(sid)) {
      _queueIceCandidate(sid, candidate);
      if (_callLoggedIceQueueBySid.add(sid)) {
        Log.d('XmppService', 'Call $sid delaying ICE until session-accept.');
      }
      return;
    }
    final transports = _callLocalTransportsBySid[sid];
    if (transports == null || transports.isEmpty) {
      return;
    }
    final parsed = parseIceCandidate(candidate.candidate);
    if (parsed == null) {
      return;
    }
    final jingle = _jingleManager;
    if (jingle == null) {
      return;
    }
    final bundleContent = _callLocalBundleBySid[sid] == true
        ? _callBundleTransportNameBySid[sid]
        : null;
    final contentName =
        bundleContent ??
        resolveCandidateContentName(
          candidate: candidate,
          contentNames: _callContentNamesBySid[sid],
          defaultKind: defaultKind,
        );
    Log.d(
      'XmppService',
      'Call $sid send ICE candidate ${parsed.type} ${parsed.protocol} '
          '${parsed.ip}:${parsed.port} comp=${parsed.component} content=$contentName',
    );
    final transport = transports[contentName] ?? transports.values.first;
    final transportInfo = transportInfoTransport(transport, parsed);
    final toJid = _callPeerJidForSid(sid, peerBareJid);
    if (toJid == null) {
      _queueIceCandidate(sid, candidate);
      if (_callLoggedIceQueueBySid.add(sid)) {
        Log.d(
          'XmppService',
          'Call $sid delaying ICE until peer full JID is known.',
        );
      }
      return;
    }
    final info = jingle.buildTransportInfo(
      to: toJid,
      sid: sid,
      contentName: contentName.isNotEmpty ? contentName : transports.keys.first,
      creator: 'initiator',
      transport: transportInfo,
    );
    unawaited(_sendIqAndAwait(info));
  }

  void _storeCallPeerFullJid(String sid, Jid jid) {
    final resource = jid.resource;
    if (resource == null || resource.isEmpty) {
      return;
    }
    final full = jid.fullJid;
    if (full == null || full.isEmpty) {
      return;
    }
    _callPeerFullJidBySid[sid] = full;
    _flushPendingIceCandidates(sid);
  }

  ISentrySpan? _startTransaction({
    required String name,
    required String operation,
    Map<String, String>? tags,
  }) {
    if (!Sentry.isEnabled) {
      return null;
    }
    final span = Sentry.startTransaction(
      name,
      operation,
      bindToScope: false,
      waitForChildren: true,
    );
    if (tags != null) {
      for (final entry in tags.entries) {
        span.setTag(entry.key, entry.value);
      }
    }
    return span;
  }

  ISentrySpan? _startLinkedTransaction(
    String name,
    String operation,
    ISentrySpan? parent,
  ) {
    if (!Sentry.isEnabled) {
      return null;
    }
    if (parent == null) {
      return _startTransaction(name: name, operation: operation);
    }
    final context = SentryTransactionContext.fromSentryTrace(
      name,
      operation,
      parent.toSentryTrace(),
    );
    return Sentry.startTransactionWithContext(
      context,
      bindToScope: false,
      waitForChildren: true,
    );
  }

  ISentrySpan? _startSpan(
    ISentrySpan? parent,
    String operation, {
    String? description,
  }) {
    if (parent == null) {
      return null;
    }
    return parent.startChild(operation, description: description);
  }

  void _finishSpan(ISentrySpan? span, {SpanStatus? status}) {
    if (span == null || span.finished) {
      return;
    }
    span.finish(status: status);
  }

  void _finishMamSyncIfIdle() {
    if (_mamSyncTransaction == null) {
      return;
    }
    if (_mamCatchUpTimers.isNotEmpty) {
      return;
    }
    _finishSpan(_mamSyncTransaction);
    _mamSyncTransaction = null;
  }

  List<String> _onlineFullJidsForBare(String bareJid) {
    final normalized = _bareJid(bareJid).toLowerCase();
    final candidates = <String>[];
    for (final entry in _presenceByFullJid.entries) {
      if (_bareJid(entry.key).toLowerCase() != normalized) {
        continue;
      }
      final status = entry.value.status?.toLowerCase();
      if (status == 'unavailable') {
        continue;
      }
      candidates.add(entry.key);
    }
    candidates.sort();
    return candidates;
  }

  bool _featuresSupportJingle(Set<String> features) {
    return features.contains(_jingleNamespace) ||
        features.contains(jmiNamespace) ||
        features.contains(_jingleRtpNamespace);
  }

  /// Returns true only when disco#info caps for [bareJid] are already known
  /// and positively show raw Jingle (XEP-0166/0167) support without Jingle
  /// Message Initiation (XEP-0353) support — i.e. a legacy Jingle client
  /// that will never answer a JMI `propose` with `proceed`. Returns false
  /// when caps are unknown (not received yet) or when JMI is supported: in
  /// both cases we must not race a raw-Jingle fallback against a real JMI
  /// handshake that might still be in progress.
  bool _peerKnownToLackJmiSupport(String bareJid) {
    final features = _pepCapsManager?.featuresForBareJid(_bareJid(bareJid));
    if (features == null || features.isEmpty) {
      return false;
    }
    if (features.contains(jmiNamespace)) {
      return false;
    }
    return features.contains(_jingleNamespace) ||
        features.contains(_jingleRtpNamespace);
  }

  String? _selectJinglePeerFullJid(String bareJid) {
    final currentFullJid = _connection?.fullJid.fullJid;
    final selectingSiblingResource =
        _currentUserBareJid != null && _bareJid(bareJid) == _currentUserBareJid;
    final candidates = _onlineFullJidsForBare(bareJid)
        .where(
          (fullJid) => !selectingSiblingResource || fullJid != currentFullJid,
        )
        .toList(growable: false);
    if (candidates.isEmpty) {
      return null;
    }
    for (final fullJid in candidates) {
      final features = _pepCapsManager?.featuresForFullJid(fullJid);
      if (features == null || features.isEmpty) {
        continue;
      }
      if (_featuresSupportJingle(features)) {
        return fullJid;
      }
    }
    // If no caps info is available, fall back to the first online resource.
    return candidates.first;
  }

  Jid? _callPeerJidForSid(String sid, String fallbackJid) {
    final full = _callPeerFullJidBySid[sid];
    if (full != null && full.isNotEmpty) {
      return Jid.fromFullJid(full);
    }
    final bare = _bareJid(fallbackJid);
    final selected = _selectJinglePeerFullJid(bare);
    if (selected == null || selected.isEmpty) {
      return null;
    }
    _callPeerFullJidBySid[sid] = selected;
    return Jid.fromFullJid(selected);
  }

  void _handleIbbOpen(IbbOpen open) {
    final session = _findTransferByIbbSid(open.sid);
    if (session == null) {
      return;
    }
    session.blockSize = open.blockSize;
    _updateFileTransferMessage(
      bareJid: session.peerBareJid,
      transferId: session.sid,
      state: _fileTransferStateInProgress,
      fileBytes: session.bytesTransferred,
    );
  }

  void _handleIbbData(IbbData data) {
    final session = _findTransferByIbbSid(data.sid);
    if (session == null) {
      return;
    }
    if (session.incoming && session.sink != null) {
      session.sink!.add(data.bytes);
    }
    session.bytesTransferred += data.bytes.length;
    _updateFileTransferMessage(
      bareJid: session.peerBareJid,
      transferId: session.sid,
      state: _fileTransferStateInProgress,
      fileBytes: session.bytesTransferred,
    );
  }

  void _handleIbbClose(IbbClose close) {
    final session = _findTransferByIbbSid(close.sid);
    if (session == null) {
      return;
    }
    _finalizeTransfer(session);
    _updateFileTransferMessage(
      bareJid: session.peerBareJid,
      transferId: session.sid,
      state: _fileTransferStateCompleted,
      fileBytes: session.bytesTransferred,
    );
  }

  void _handleMessageStanza(MessageStanza stanza) {
    if (stanza.type != MessageStanzaType.CHAT) {
      return;
    }
    final intents = _buildMessageIntents(stanza);
    _applyMessageIntents(stanza, intents);
  }

  List<MessageIntent> _buildMessageIntents(MessageStanza stanza) {
    return _messageIntentBuilder.build(stanza);
  }

  /// Test-only seam to seed a room's "last own message sent" timestamp,
  /// used by [shouldNotifyForRoomContent] to drive the "notify after I post"
  /// MUC notification settings without requiring a live connection.
  @visibleForTesting
  void seedRoomLastOwnMessageAtForTesting(String roomJid, DateTime timestamp) {
    final normalized = _bareJid(roomJid);
    final existing = _rooms[normalized] ?? RoomEntry(roomJid: normalized);
    _rooms[normalized] = existing.copyWith(lastOwnMessageAt: timestamp);
  }

  // XEP-0421: test-only seam to seed our own occupant-id for a room,
  // without needing a live presence stanza round-trip.
  @visibleForTesting
  void seedRoomSelfOccupantIdForTesting(String roomJid, String occupantId) {
    _roomSelfOccupantIds[_bareJid(roomJid)] = occupantId;
  }

  // XEP-0491/XEP-0421: test-only seam exposing the selfAddr computation
  // used by [openWebxdcSession].
  @visibleForTesting
  String webxdcSelfAddrForTesting({
    required String chatBareJid,
    required bool isRoom,
    required String selfBare,
  }) {
    return _webxdcSelfAddrFor(
      chatBareJid: chatBareJid,
      isRoom: isRoom,
      selfBare: selfBare,
    );
  }

  // XEP-0491: test-only seam exposing the in-memory, ordered per-thread
  // update log built up by [_recordWebxdcUpdate], used to replay a
  // widget's full update history in [_replayStoredWebxdcUpdates].
  @visibleForTesting
  List<Map<String, Object?>> webxdcUpdateLogForTesting(String threadId) {
    return List.unmodifiable(_webxdcUpdateLog[threadId] ?? const []);
  }

  @visibleForTesting
  void seedConnectedRoomForTesting(
    RoomEntry room, {
    String? name,
    List<int> quicRtt = const [],
    List<int> quicLoss = const [],
    List<int> quicSent = const [],
  }) {
    _status = XmppStatus.connected;
    _hasConnectedSession = true;
    _currentUserBareJid = 'tester@example.com';
    _rooms[_bareJid(room.roomJid)] = room;
    _quicRttHistory
      ..clear()
      ..addAll(quicRtt);
    _quicLossHistory
      ..clear()
      ..addAll(quicLoss);
    _quicSentHistory
      ..clear()
      ..addAll(quicSent);
    seedBookmarks([
      ContactEntry(
        jid: room.roomJid,
        name: name,
        groups: const [],
        isBookmark: true,
      ),
    ]);
    selectChat(room.roomJid);
  }

  /// Test-only seam mirroring [seedConnectedRoomForTesting] for 1:1 chats:
  /// marks the session as connected (without a live connection) so
  /// [sendMessage] can be exercised directly.
  @visibleForTesting
  void seedConnectedChatForTesting(String bareJid) {
    _status = XmppStatus.connected;
    _hasConnectedSession = true;
    _currentUserBareJid = 'tester@example.com';
    _ensureContact(_bareJid(bareJid));
  }

  @visibleForTesting
  void simulateReconnectForTesting() {
    _status = XmppStatus.connecting;
    _lastConnectionState = XmppConnectionState.Reconnecting;
    notifyListeners();
  }

  @visibleForTesting
  void simulateInitialConnectForTesting() {
    _status = XmppStatus.connecting;
    notifyListeners();
  }

  @visibleForTesting
  int get pendingMessageCountForTesting => _pendingMessages.length;

  @visibleForTesting
  void applyReceiptForTesting(String bareJid, String messageId) {
    _applyReceipt(bareJid, messageId);
  }

  /// Test-only seam that appends a second outgoing message sharing
  /// [messageId] with an existing one in [bareJid]'s chat, mirroring the
  /// duplicate that [UnackedMessageRecovery] could previously produce under
  /// a resend-on-reconnect race. Used to verify that a receipt/ack arriving
  /// afterwards reconciles every copy, not just the most recent one.
  @visibleForTesting
  void seedDuplicateOutgoingMessageForTesting({
    required String bareJid,
    required String messageId,
    required String body,
  }) {
    final normalized = _bareJid(bareJid);
    final list = _messages.putIfAbsent(normalized, () => <ChatMessage>[]);
    list.add(
      ChatMessage(
        from: _currentUserBareJid ?? '',
        to: normalized,
        body: body,
        timestamp: DateTime.now(),
        outgoing: true,
        messageId: messageId,
        reactions: const {},
      ),
    );
  }

  @visibleForTesting
  List<MessageIntent> buildMessageIntentsForTesting(MessageStanza stanza) {
    return _buildMessageIntents(stanza);
  }

  /// Test-only seam exercising [_addMessage] directly, including its
  /// "merge into existing message with the same messageId" path - used to
  /// cover the async-OMEMO-decrypt-arrives-after-the-placeholder scenario
  /// without needing a live connection/stanza round-trip.
  @visibleForTesting
  void addMessageForTesting({
    required String bareJid,
    required String from,
    required String to,
    required String body,
    required bool outgoing,
    required DateTime timestamp,
    String rawXml = '',
    String? messageId,
    String? mamId,
    String? stanzaId,
    String? encryptionProtocol,
    String? encryptionError,
    String? plaintext,
    String source = MessageSource.live,
  }) {
    _addMessage(
      bareJid: bareJid,
      from: from,
      to: to,
      body: body,
      rawXml: rawXml,
      outgoing: outgoing,
      timestamp: timestamp,
      messageId: messageId,
      mamId: mamId,
      stanzaId: stanzaId,
      encryptionProtocol: encryptionProtocol,
      encryptionError: encryptionError,
      plaintext: plaintext,
      source: source,
    );
  }

  void _applyMessageIntents(MessageStanza stanza, List<MessageIntent> intents) {
    for (final intent in intents) {
      if (intent is HandleJmiIntent) {
        if (!intent.archived) {
          _handleJmiMessage(stanza, intent.action);
        }
      } else if (intent is ApplyReceiptIntent) {
        _applyReceipt(intent.scopedId.scopeJid, intent.scopedId.id);
      } else if (intent is ApplyDisplayedIntent) {
        _applyDisplayed(intent.scopedId.scopeJid, intent.scopedId.id);
      } else if (intent is ApplyReactionIntent) {
        _applyReactionUpdate(
          intent.targetBareJid,
          intent.senderBareJid,
          intent.update,
        );
      } else if (intent is SendReceiptIntent) {
        _sendReceipt(intent.toBareJid, intent.scopedId.id);
      } else if (intent is SendMarkerIntent) {
        _sendMarker(intent.toBareJid, intent.scopedId.id, intent.name);
      } else if (intent is AddMessageIntent) {
        _addMessage(
          bareJid: intent.bareJid,
          from: intent.from,
          to: intent.to,
          body: intent.body,
          rawXml: intent.rawXml,
          outgoing: false,
          timestamp: intent.timestamp,
          messageId: intent.messageId,
          oobUrl: intent.oobUrl,
          oobDescription: intent.oobDescription,
          replyToId: intent.replyToId,
          replyToJid: intent.replyToJid,
          replyFallback: intent.replyFallback,
          securityLabelText: intent.securityLabelText,
          securityLabelFgColor: intent.securityLabelFgColor,
          securityLabelBgColor: intent.securityLabelBgColor,
          securityLabelIsFallback: intent.securityLabelIsFallback,
          source: intent.source,
        );
      } else if (intent is ApplyWebxdcUpdateIntent) {
        _applyWebxdcUpdateIntent(stanza, intent);
      } else if (intent is UnhandledMessageIntent) {
        _logUnhandledMessage(stanza, intent);
      }
    }
  }

  void _logUnhandledMessage(
    MessageStanza stanza,
    UnhandledMessageIntent intent,
  ) {
    final from = stanza.fromJid?.fullJid ?? stanza.fromJid?.userAtDomain ?? '';
    final type = stanza.type.toString();
    final id = stanza.id ?? '';
    Log.w(
      'XmppService',
      'Unhandled message stanza: reason=${intent.reason} type=$type from=$from id=$id',
    );
  }

  void _handleMediatedInvite(MessageStanza stanza, MucMediatedInvite invite) {
    final inviter = invite.inviterJid ?? '';
    if (inviter.isEmpty) {
      return;
    }
    final current = _currentUserBareJid ?? '';
    final rawXml = _serializeStanza(stanza);
    _notePendingRoomInvite(
      roomJid: invite.roomJid,
      inviterJid: inviter,
      reason: invite.reason,
      password: invite.password,
      mediated: true,
    );
    _addMessage(
      bareJid: inviter,
      from: inviter,
      to: current,
      body: '',
      rawXml: rawXml,
      outgoing: false,
      timestamp: DateTime.now(),
      messageId: stanza.id,
      inviteRoomJid: invite.roomJid,
      inviteReason: invite.reason,
      invitePassword: invite.password,
    );
  }

  void _handleMucRoomCreatedPresence(PresenceStanza stanza) {
    final from = stanza.fromJid;
    if (from == null || from.resource == null || from.resource!.isEmpty) {
      return;
    }
    final statusCodes = _mucStatusCodesFromPresence(stanza);
    if (!statusCodes.contains('201') || !statusCodes.contains('110')) {
      return;
    }
    final roomJid = from.userAtDomain;
    if (roomJid.isEmpty || _mucDefaultConfigSent.contains(roomJid)) {
      return;
    }
    _mucDefaultConfigSent.add(roomJid);
    _sendMucDefaultConfig(roomJid);
  }

  Set<String> _mucStatusCodesFromPresence(PresenceStanza stanza) {
    for (final child in stanza.children) {
      if (child.name != 'x') {
        continue;
      }
      if (child.getAttribute('xmlns')?.value !=
          'http://jabber.org/protocol/muc#user') {
        continue;
      }
      return child.children
          .where((status) => status.name == 'status')
          .map((status) => status.getAttribute('code')?.value ?? '')
          .where((code) => code.isNotEmpty)
          .toSet();
    }
    return <String>{};
  }

  void _noteRoomTraffic(String roomJid) {
    final normalized = _bareJid(roomJid);
    if (normalized.isEmpty) {
      return;
    }
    _roomLastTrafficAt[normalized] = DateTime.now();
    _roomLastPingAt.remove(normalized);
  }

  bool _isRoomSelfReflection(String roomJid, String senderNick) {
    final normalized = _bareJid(roomJid);
    final nick = _rooms[normalized]?.nick ?? _roomNickFor(normalized);
    final trimmedNick = nick.trim();
    final trimmedSender = senderNick.trim();
    if (trimmedNick.isEmpty || trimmedSender.isEmpty) {
      return false;
    }
    return trimmedNick == trimmedSender;
  }

  Future<void> _refreshExternalServices() async {
    final connection = _connection;
    if (connection == null || _currentUserBareJid == null) {
      return;
    }
    final domain = Jid.fromFullJid(_currentUserBareJid!).domain;
    if (domain.isEmpty) {
      return;
    }
    final iq = IqStanza(AbstractStanza.getRandomId(), IqStanzaType.GET);
    iq.toJid = Jid.fromFullJid(domain);
    final services = XmppElement()..name = 'services';
    services.addAttribute(XmppAttribute('xmlns', extDiscoNamespace));
    iq.addChild(services);
    final result = await _sendIqAndAwait(iq);
    if (result == null || result.type != IqStanzaType.RESULT) {
      return;
    }
    final servicesElement = result.getChild('services');
    final parsed = parseExternalServices(servicesElement);
    _iceServers = parsed.map(_toIceServer).toList(growable: false);
  }

  /// Every SPIF security policy known to be loaded on the server, in
  /// server-defined (primary policy first) order. The first entry is the
  /// primary policy, used as the default when creating a new label.
  List<SecurityLabelPolicyRef> get securityLabelPolicies =>
      List.unmodifiable(_securityLabelPolicyRefs);

  /// Resolves a [SecurityLabelPolicyRef.id] to its parsed [spiffing.Spif],
  /// or null if that policy isn't (yet, or ever was) registered with
  /// [_securityLabelSite].
  spiffing.Spif? securityLabelPolicySpif(String id) {
    try {
      return _securityLabelSite.spif(id);
    } catch (_) {
      return null;
    }
  }

  /// The security labels the user is allowed to attach to an outgoing
  /// message, per the server's XEP-0258 catalogue extension. See
  /// `security_label_catalog.dart` for the peer-clearance-filtering
  /// (`to=`) limitation.
  List<SecurityLabelCatalogEntry> get securityLabelCatalog =>
      List.unmodifiable(_securityLabelCatalog);

  /// Stages [securityLabelElement] to be attached to the next outgoing
  /// message sent to [chatJid] (a 1:1 chat's bare JID or a MUC room's bare
  /// JID), or clears any staged label for that chat if null. The staged
  /// label is per-outgoing-message, not sticky: [sendMessage] and
  /// [sendRoomMessage] clear it again once the message carrying it is
  /// sent.
  void setPendingSecurityLabel(
    String chatJid,
    XmppElement? securityLabelElement,
  ) {
    final normalized = _bareJid(chatJid);
    if (normalized.isEmpty) {
      return;
    }
    if (securityLabelElement == null) {
      _pendingSecurityLabel.remove(normalized);
      notifyListeners();
      return;
    }
    final info = parseSecurityLabelElement(securityLabelElement);
    if (info == null) {
      _pendingSecurityLabel.remove(normalized);
      notifyListeners();
      return;
    }
    _pendingSecurityLabel[normalized] = (
      element: securityLabelElement,
      info: info,
    );
    notifyListeners();
  }

  /// The display info of the label currently staged for [chatJid] (see
  /// [setPendingSecurityLabel]), for compose-bar preview, or null if none
  /// is staged.
  SecurityLabelInfo? pendingSecurityLabelFor(String chatJid) {
    return _pendingSecurityLabel[_bareJid(chatJid)]?.info;
  }

  /// Seeds the in-session security-policy [Site] from previously-persisted
  /// raw SPIF documents, so labels can be parsed against a known policy
  /// even before this session's own [_refreshSecurityLabelPolicies] fetch
  /// completes (or if it never does, e.g. offline).
  void _seedSecurityLabelPolicies(Map<String, String> policies) {
    for (final xml in policies.values) {
      try {
        _securityLabelSite.load(xml);
      } catch (error) {
        debugPrint(
          'SecurityLabelPolicy: failed to seed a cached policy: $error',
        );
      }
    }
  }

  /// Seeds `_securityLabelCatalog` from a previously-persisted raw
  /// `<catalog/>` response, so the catalogue is available immediately even
  /// before this session's own [_refreshSecurityLabelCatalog] fetch
  /// completes (or if it never does, e.g. offline).
  void _seedSecurityLabelCatalog(String? xml) {
    if (xml == null || xml.isEmpty) {
      return;
    }
    try {
      final iq = IqStanza(AbstractStanza.getRandomId(), IqStanzaType.RESULT);
      iq.addChild(_xmlElementFromString(xml));
      _securityLabelCatalog = parseSecurityLabelCatalog(iq);
    } catch (error) {
      debugPrint(
        'SecurityLabelCatalog: failed to seed the cached catalogue: $error',
      );
    }
  }

  /// Converts a raw XML string (as produced by [XmppElement.buildXmlString])
  /// back into an [XmppElement] tree, mirroring the vendored
  /// `StanzaParser.parseElement`'s (private) conversion logic.
  XmppElement _xmlElementFromString(String rawXml) {
    final root = xmlpkg.XmlDocument.parse(rawXml).rootElement;
    return _xmlElementFromXmlNode(root);
  }

  XmppElement _xmlElementFromXmlNode(xmlpkg.XmlElement element) {
    final xmppElement = XmppElement()..name = element.name.local;
    for (final attribute in element.attributes) {
      xmppElement.addAttribute(
        XmppAttribute(attribute.name.local, attribute.value),
      );
    }
    for (final child in element.children) {
      if (child is xmlpkg.XmlElement) {
        xmppElement.addChild(_xmlElementFromXmlNode(child));
      } else if (child is xmlpkg.XmlText) {
        xmppElement.textValue = child.value;
      }
    }
    return xmppElement;
  }

  // XEP-0258 (policy extension): lists every SPIF security policy loaded on
  // the user's own server, fetches each one's full document, registers it
  // with `_securityLabelSite` so `MessageStanzaParser.extractSecurityLabel`
  // can parse labels against it, and persists the raw documents so they
  // survive a restart.
  Future<void> _refreshSecurityLabelPolicies() async {
    if (_connection == null || _currentUserBareJid == null) {
      return;
    }
    final domain = Jid.fromFullJid(_currentUserBareJid!).domain;
    if (domain.isEmpty) {
      return;
    }
    final refs = await _fetchSecurityLabelPolicyList(domain);
    if (refs == null || refs.isEmpty) {
      return;
    }
    // The server returns refs in primary-policy-first order; keep that
    // order so `securityLabelPolicies.firstOrNull` picks the right default.
    _securityLabelPolicyRefs = refs;
    final fetchedDocuments = <String, String>{};
    for (final ref in refs) {
      final xml = await _fetchSecurityLabelPolicyDocument(domain, ref.id);
      if (xml == null) {
        continue;
      }
      fetchedDocuments[ref.id] = xml;
      try {
        _securityLabelSite.load(xml);
      } catch (error) {
        debugPrint(
          'SecurityLabelPolicy: failed to parse policy ${ref.id}: $error',
        );
      }
    }
    if (fetchedDocuments.isNotEmpty) {
      await _storage?.replaceSecurityLabelPolicies(fetchedDocuments);
    }
    notifyListeners();
  }

  // XEP-0258 (catalog extension): fetches the security labels the user is
  // allowed to attach to an outgoing message, without a `to=` recipient
  // (so not filtered by peer clearance - see `security_label_catalog.dart`
  // for that documented limitation), and persists the raw response so it
  // survives a restart.
  Future<void> _refreshSecurityLabelCatalog() async {
    if (_connection == null || _currentUserBareJid == null) {
      return;
    }
    final domain = Jid.fromFullJid(_currentUserBareJid!).domain;
    if (domain.isEmpty) {
      return;
    }
    final result = await _fetchSecurityLabelCatalog(domain);
    if (result == null) {
      return;
    }
    _securityLabelCatalog = parseSecurityLabelCatalog(result);
    final catalogElement = result.children.firstWhere(
      (child) =>
          child.name == 'catalog' &&
          child.getAttribute('xmlns')?.value == securityLabelCatalogNamespace,
      orElse: () => XmppElement(),
    );
    if (catalogElement.name == 'catalog') {
      await _storage?.replaceSecurityLabelCatalog(
        catalogElement.buildXmlString(),
      );
    }
    notifyListeners();
  }

  Future<IqStanza?> _fetchSecurityLabelCatalog(String domain) async {
    final iq = IqStanza(AbstractStanza.getRandomId(), IqStanzaType.GET);
    iq.toJid = Jid.fromFullJid(domain);
    final catalog = XmppElement()..name = 'catalog';
    catalog.addAttribute(XmppAttribute('xmlns', securityLabelCatalogNamespace));
    iq.addChild(catalog);
    final result = await _sendIqAndAwait(iq);
    if (result == null || result.type != IqStanzaType.RESULT) {
      return null;
    }
    return result;
  }

  Future<List<SecurityLabelPolicyRef>?> _fetchSecurityLabelPolicyList(
    String domain,
  ) async {
    final iq = IqStanza(AbstractStanza.getRandomId(), IqStanzaType.GET);
    iq.toJid = Jid.fromFullJid(domain);
    final policy = XmppElement()..name = 'policy';
    policy.addAttribute(XmppAttribute('xmlns', securityLabelPolicyNamespace));
    iq.addChild(policy);
    final result = await _sendIqAndAwait(iq);
    if (result == null || result.type != IqStanzaType.RESULT) {
      return null;
    }
    return parseSecurityLabelPolicyList(result);
  }

  Future<String?> _fetchSecurityLabelPolicyDocument(
    String domain,
    String id,
  ) async {
    final iq = IqStanza(AbstractStanza.getRandomId(), IqStanzaType.GET);
    iq.toJid = Jid.fromFullJid(domain);
    final policy = XmppElement()..name = 'policy';
    policy.addAttribute(XmppAttribute('xmlns', securityLabelPolicyNamespace));
    policy.addAttribute(XmppAttribute('id', id));
    iq.addChild(policy);
    final result = await _sendIqAndAwait(iq);
    if (result == null || result.type != IqStanzaType.RESULT) {
      return null;
    }
    return parseSecurityLabelPolicyDocument(result);
  }

  Map<String, dynamic> _toIceServer(ExternalService service) {
    final uri = service.toUriString();
    if (service.type.toLowerCase().startsWith('turn')) {
      return {
        'urls': [uri],
        'username': service.username ?? '',
        'credential': service.password ?? '',
      };
    }
    return {
      'urls': [uri],
    };
  }

  void _startMucSelfPingTimer() {
    _mucSelfPingTimer?.cancel();
    _mucSelfPingTimer = Timer.periodic(
      _keepaliveTuning.mucSelfPingCheckInterval,
      (_) {
        _tickMucSelfPing();
      },
    );
  }

  /// Stops work whose callbacks are only valid for an authenticated, bound
  /// stream. A replacement stream starts each facility again after Ready.
  void _suspendConnectionScopedWork() {
    _recoveryWork.reset(paused: true);
    _csiIdleTimer?.cancel();
    _csiIdleTimer = null;
    _mucSelfPingTimer?.cancel();
    _mucSelfPingTimer = null;
    for (final timer in _mucSelfPingTimeouts.values) {
      timer.cancel();
    }
    _mucSelfPingTimeouts.clear();
    _pendingMucSelfPings.clear();
    for (final timer in _mamCatchUpTimers.values) {
      timer.cancel();
    }
    _mamCatchUpTimers.clear();
    _quicStatsTimer?.cancel();
    _quicStatsTimer = null;
    final socket = _connection?.socket;
    if (socket is QuicCapableXmppSocket) {
      socket.stopPingTimer();
    }
  }

  void _suspendBulkWork() {
    _recoveryWork.pause();
    _mucSelfPingTimer?.cancel();
    _mucSelfPingTimer = null;
    for (final timer in _mucSelfPingTimeouts.values) {
      timer.cancel();
    }
    _mucSelfPingTimeouts.clear();
    _pendingMucSelfPings.clear();
    for (final timer in _mamCatchUpTimers.values) {
      timer.cancel();
    }
    _mamCatchUpTimers.clear();
  }

  void _resumeBulkWork() {
    _recoveryWork.resume();
    if (_lastConnectionState == XmppConnectionState.Ready ||
        _lastConnectionState == XmppConnectionState.Resumed) {
      _startMucSelfPingTimer();
    }
  }

  void _tickMucSelfPing() {
    if (_connectionHealth != ConnectionHealth.healthy) return;
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final now = DateTime.now();
    for (final entry in _rooms.values) {
      if (!entry.joined || entry.nick == null || entry.nick!.isEmpty) {
        continue;
      }
      final roomJid = _bareJid(entry.roomJid);
      if (roomJid.isEmpty) {
        continue;
      }
      final lastTraffic = _roomLastTrafficAt[roomJid];
      if (lastTraffic == null) {
        _roomLastTrafficAt[roomJid] = now;
        continue;
      }
      if (now.difference(lastTraffic) < _keepaliveTuning.mucSelfPingIdle) {
        continue;
      }
      final lastPing = _roomLastPingAt[roomJid];
      if (lastPing != null && !lastPing.isBefore(lastTraffic)) {
        continue;
      }
      if (_hasPendingMucSelfPing(roomJid)) {
        continue;
      }
      _sendMucSelfPing(roomJid, entry.nick!);
      _roomLastPingAt[roomJid] = now;
    }
  }

  bool _hasPendingMucSelfPing(String roomJid) {
    final normalized = _bareJid(roomJid);
    for (final pending in _pendingMucSelfPings.values) {
      if (pending == normalized) {
        return true;
      }
    }
    return false;
  }

  void _sendMucSelfPing(String roomJid, String nick) {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final id = AbstractStanza.getRandomId();
    final stanza = buildMucSelfPing(
      id: id,
      fullJid: '${_bareJid(roomJid)}/$nick',
    );
    connection.writeStanza(stanza);
    _pendingMucSelfPings[id] = _bareJid(roomJid);
    _mucSelfPingTimeouts[id]?.cancel();
    _mucSelfPingTimeouts[id] = Timer(
      _keepaliveTuning.mucSelfPingTimeout,
      () => _handleMucSelfPingTimeout(id),
    );
  }

  void _handleMucSelfPingTimeout(String id) {
    final roomJid = _pendingMucSelfPings.remove(id);
    _mucSelfPingTimeouts.remove(id)?.cancel();
    if (roomJid == null) {
      return;
    }
    // A ping timeout is treated as "not joined": if the room doesn't respond
    // within KeepaliveTuning.mucSelfPingTimeout we assume we've lost room membership and
    // attempt a rejoin. This handles servers (e.g. Openfire) that deliver
    // error responses very slowly (several minutes), long after the 30-second
    // window — without this, the late response is silently discarded and no
    // rejoin is ever triggered.
    _roomLastPingAt[roomJid] = DateTime.now();
    _rejoinRoom(roomJid);
  }

  void _handleMucSelfPingResponse(String roomJid, IqStanza stanza) {
    final normalized = _bareJid(roomJid);
    final outcome = mucSelfPingOutcomeFromResponse(stanza);
    switch (outcome) {
      case MucSelfPingOutcome.joined:
        _roomLastTrafficAt[normalized] = DateTime.now();
        _roomLastPingAt[normalized] = DateTime.now();
        return;
      case MucSelfPingOutcome.inconclusive:
        _roomLastPingAt[normalized] = DateTime.now();
        return;
      case MucSelfPingOutcome.notJoined:
        _roomLastPingAt[normalized] = DateTime.now();
        _rejoinRoom(normalized);
        return;
    }
  }

  void _rejoinRoom(String roomJid) {
    final entry = _rooms[_bareJid(roomJid)];
    if (entry == null) {
      return;
    }
    joinRoom(entry.roomJid, nick: entry.nick);
  }

  /// Re-sends a proper MUC join for every room [_rooms] still marks as
  /// `joined` after a fresh session bind (see the `Ready` handler above for
  /// why this is necessary). [joinRoom] both sends the correct join presence
  /// (with the `http://jabber.org/protocol/muc` `x` element) and re-marks the
  /// room as joined, so this simply re-establishes real occupancy instead of
  /// leaving stale state that would otherwise cause a plain presence update
  /// to be sent to a room we're no longer actually in.
  void _rejoinRoomsAfterReconnect() {
    if (_mucManager == null) {
      return;
    }
    final previouslyJoined = _rooms.values
        .where(
          (entry) =>
              entry.joined && entry.nick != null && entry.nick!.isNotEmpty,
        )
        .toList(growable: false);
    for (final entry in previouslyJoined) {
      _enqueueRecoveryLaunch(
        RecoveryPriority.session,
        () => joinRoom(entry.roomJid, nick: entry.nick),
      );
    }
  }

  /// Handles a MUC join error emitted by [MucManager.roomJoinErrorStream].
  ///
  /// When the server rejects a join with an error presence (e.g.
  /// "registration-required" or "forbidden"), we:
  ///   1. Mark the room as not joined and record the error condition.
  ///   2. Disable autojoin for the corresponding bookmark so we don't keep
  ///      hammering a room we can't enter, and persist the change to the server.
  void _handleMucJoinError(MucJoinError event) {
    final normalized = _bareJid(event.roomJid);
    Log.w(
      'XmppService',
      'MUC join error for $normalized: ${event.errorCondition}',
    );
    final existing = _rooms[normalized] ?? RoomEntry(roomJid: normalized);
    _rooms[normalized] = existing.copyWith(
      joined: false,
      joinError: true,
      joinErrorCondition: event.errorCondition.isNotEmpty
          ? event.errorCondition
          : null,
    );
    // Disable autojoin in the bookmark so we stop retrying this room
    // automatically, then persist the updated bookmark to the server.
    final bookmarkIndex = _bookmarks.indexWhere((b) => b.jid == normalized);
    if (bookmarkIndex >= 0 && _bookmarks[bookmarkIndex].bookmarkAutoJoin) {
      final updated = _bookmarks[bookmarkIndex].copyWith(
        bookmarkAutoJoin: false,
      );
      _bookmarks[bookmarkIndex] = updated;
      _bookmarkPersistor?.call(List.unmodifiable(_bookmarks));
      unawaited(upsertBookmark(updated));
    }
    notifyListeners();
  }

  String _reactionChatTarget(String fromBare, String toBare) {
    final selfBare = _currentUserBareJid;
    if (selfBare != null && _bareJid(fromBare) == selfBare) {
      return _bareJid(toBare);
    }
    return _bareJid(fromBare);
  }

  void _applyReactionUpdate(
    String bareJid,
    String sender,
    ReactionUpdate update,
  ) {
    final normalized = _bareJid(bareJid);
    final list = _messages[normalized];
    if (list == null || list.isEmpty) {
      return;
    }
    final changed = _updateReactionsInList(list, sender, update, isRoom: false);
    if (!changed) {
      return;
    }
    notifyListeners();
    _messagePersistor?.call(normalized, List.unmodifiable(list));
  }

  // XEP-0491: handle an incoming widget offer or state update.
  void _applyWebxdcUpdateIntent(
    MessageStanza stanza,
    ApplyWebxdcUpdateIntent intent,
  ) {
    final from = stanza.fromJid?.userAtDomain ?? intent.targetBareJid;
    final to = stanza.toJid?.userAtDomain ?? (_currentUserBareJid ?? '');
    final rawXml = _serializeStanza(stanza);
    final now = DateTime.now();
    if (intent.isOffer) {
      _addMessage(
        bareJid: intent.targetBareJid,
        from: from,
        to: to,
        body: intent.info ?? '',
        rawXml: rawXml,
        outgoing: false,
        timestamp: now,
        messageId: stanza.id,
        oobUrl: intent.fileTransferOobUrl,
        oobDescription: intent.fileName,
        webxdcThreadId: intent.threadId,
        isWebxdcWidget: true,
        webxdcDocument: intent.update.document,
        webxdcSummary: intent.update.summary,
        webxdcJsonPayload: intent.update.json,
      );
      return;
    }
    _applyWebxdcUpdateToChat(
      bareJid: intent.targetBareJid,
      isRoom: false,
      threadId: intent.threadId,
      document: intent.update.document,
      summary: intent.update.summary,
      jsonPayload: intent.update.json,
    );
    _deliverPeerUpdateToOpenSession(
      threadId: intent.threadId,
      update: intent.update,
      info: intent.info,
    );
    final info = intent.info?.trim();
    if (info != null && info.isNotEmpty) {
      _addMessage(
        bareJid: intent.targetBareJid,
        from: from,
        to: to,
        body: info,
        rawXml: rawXml,
        outgoing: false,
        timestamp: now,
        messageId: stanza.id,
      );
    }
  }

  void _applyWebxdcUpdateToChat({
    required String bareJid,
    required bool isRoom,
    required String threadId,
    String? document,
    String? summary,
    String? jsonPayload,
  }) {
    _recordWebxdcUpdate(
      threadId: threadId,
      document: document,
      summary: summary,
      jsonPayload: jsonPayload,
    );
    final normalized = _bareJid(bareJid);
    final list = isRoom ? _roomMessages[normalized] : _messages[normalized];
    if (list == null || list.isEmpty) {
      return;
    }
    final changed = ChatMessageMutations.applyWebxdcUpdateInList(
      list,
      threadId: threadId,
      document: document,
      summary: summary,
      jsonPayload: jsonPayload,
    );
    if (!changed) {
      return;
    }
    notifyListeners();
    if (isRoom) {
      _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
    } else {
      _messagePersistor?.call(normalized, List.unmodifiable(list));
    }
  }

  void _deliverPeerUpdateToOpenSession({
    required String threadId,
    required WebxdcUpdatePayload update,
    String? info,
  }) {
    final session = _webxdcSessions[threadId];
    if (session == null) {
      return;
    }
    Object? payload;
    final jsonText = update.json;
    if (jsonText != null && jsonText.isNotEmpty) {
      try {
        payload = jsonDecode(jsonText);
      } catch (_) {
        payload = null;
      }
    }
    try {
      final delivered = session.deliverPeerUpdate({
        'payload': payload,
        if (info != null && info.isNotEmpty) 'info': info,
        if (update.document != null && update.document!.isNotEmpty)
          'document': update.document,
        if (update.summary != null && update.summary!.isNotEmpty)
          'summary': update.summary,
      });
      _webxdcPeerSerials
          .putIfAbsent(threadId, () => <int>{})
          .add(delivered.serial);
    } catch (_) {}
  }

  // XEP-0491: appends an update to the in-memory per-thread log (see
  // [_webxdcUpdateLog]), capped to avoid unbounded growth for very
  // long-lived widgets.
  void _recordWebxdcUpdate({
    required String threadId,
    String? document,
    String? summary,
    String? jsonPayload,
  }) {
    if (threadId.isEmpty) {
      return;
    }
    if (jsonPayload == null || jsonPayload.isEmpty) {
      return;
    }
    Object? payload;
    try {
      payload = jsonDecode(jsonPayload);
    } catch (_) {
      return;
    }
    final log = _webxdcUpdateLog.putIfAbsent(threadId, () => []);
    log.add({
      'payload': payload,
      if (document != null && document.isNotEmpty) 'document': document,
      if (summary != null && summary.isNotEmpty) 'summary': summary,
    });
    if (log.length > _webxdcUpdateLogCap) {
      log.removeRange(0, log.length - _webxdcUpdateLogCap);
    }
  }

  void _replayStoredWebxdcUpdates({
    required String threadId,
    required String chatBareJid,
    required bool isRoom,
    required WebxdcSession session,
  }) {
    // XEP-0491: prefer the full, ordered in-memory update log built up
    // during this app session (every intermediate update, not just the
    // latest merged state) when it's available.
    final log = _webxdcUpdateLog[threadId];
    if (log != null && log.isNotEmpty) {
      for (final entry in log) {
        try {
          final delivered = session.deliverPeerUpdate(entry);
          _webxdcPeerSerials
              .putIfAbsent(threadId, () => <int>{})
              .add(delivered.serial);
        } catch (_) {}
      }
      return;
    }
    // Fallback (e.g. right after an app restart, before any update has
    // been observed this session): only the latest merged state is known,
    // stored on the offer ChatMessage itself.
    final normalized = _bareJid(chatBareJid);
    final list = isRoom ? _roomMessages[normalized] : _messages[normalized];
    if (list == null) {
      return;
    }
    for (final message in list) {
      if (message.webxdcThreadId != threadId) {
        continue;
      }
      final jsonText = message.webxdcJsonPayload;
      if (jsonText == null || jsonText.isEmpty) {
        continue;
      }
      Object? payload;
      try {
        payload = jsonDecode(jsonText);
      } catch (_) {
        continue;
      }
      try {
        final delivered = session.deliverPeerUpdate({
          'payload': payload,
          if (message.webxdcDocument != null &&
              message.webxdcDocument!.isNotEmpty)
            'document': message.webxdcDocument,
          if (message.webxdcSummary != null &&
              message.webxdcSummary!.isNotEmpty)
            'summary': message.webxdcSummary,
        });
        _webxdcPeerSerials
            .putIfAbsent(threadId, () => <int>{})
            .add(delivered.serial);
      } catch (_) {}
    }
  }

  void _onLocalWebxdcUpdate({
    required String threadId,
    required WebxdcUpdate update,
  }) {
    final peerSerials = _webxdcPeerSerials[threadId];
    if (peerSerials != null && peerSerials.contains(update.serial)) {
      return;
    }
    final chatBareJid = _webxdcSessionChatBareJids[threadId];
    if (chatBareJid == null || chatBareJid.isEmpty) {
      return;
    }
    final isRoom = _webxdcSessionIsRoom[threadId] ?? false;
    String? jsonText;
    try {
      jsonText = jsonEncode(update.payload);
    } catch (_) {
      jsonText = null;
    }
    final payload = WebxdcUpdatePayload(
      document: update.document,
      summary: update.summary,
      json: jsonText,
    );
    unawaited(
      _sendWebxdcUpdateMessage(
        targetJid: chatBareJid,
        threadId: threadId,
        isRoom: isRoom,
        update: payload,
        body: update.info,
      ),
    );
  }

  Future<void> _sendWebxdcUpdateMessage({
    required String targetJid,
    required String threadId,
    required bool isRoom,
    required WebxdcUpdatePayload update,
    String? body,
  }) async {
    final connection = _connection;
    if (connection == null || _currentUserBareJid == null) {
      return;
    }
    final normalized = _bareJid(targetJid);
    final messageId = AbstractStanza.getRandomId();
    final stanza = _buildWebxdcUpdateMessageStanza(
      targetJid: normalized,
      messageId: messageId,
      threadId: threadId,
      isRoom: isRoom,
      update: update,
      body: body,
    );
    connection.writeStanza(stanza);
    final rawXml = _serializeStanza(stanza);
    final now = DateTime.now();
    final bodyText = body?.trim() ?? '';
    if (isRoom) {
      final nick = _roomNickFor(normalized);
      _addRoomMessage(
        roomJid: normalized,
        from: nick,
        body: bodyText,
        rawXml: rawXml,
        outgoing: true,
        timestamp: now,
        messageId: messageId,
        locallyOriginated: true,
      );
    } else {
      _addMessage(
        bareJid: normalized,
        from: _currentUserBareJid ?? '',
        to: normalized,
        body: bodyText,
        rawXml: rawXml,
        outgoing: true,
        timestamp: now,
        messageId: messageId,
        locallyOriginated: true,
      );
    }
    _applyWebxdcUpdateToChat(
      bareJid: normalized,
      isRoom: isRoom,
      threadId: threadId,
      document: update.document,
      summary: update.summary,
      jsonPayload: update.json,
    );
  }

  bool _applyMessageCorrection({
    required String bareJid,
    required String sender,
    required String replaceId,
    required String newBody,
    required String rawXml,
    required DateTime timestamp,
    String? oobUrl,
    String? oobDescription,
  }) {
    final normalized = _bareJid(bareJid);
    final list = _messages[normalized];
    if (list == null || list.isEmpty) {
      return false;
    }
    final applied = _applyCorrectionInList(
      list,
      sender: sender,
      replaceId: replaceId,
      newBody: newBody,
      oobUrl: oobUrl,
      oobDescription: oobDescription,
      rawXml: rawXml,
      timestamp: timestamp,
      matchSenderBare: true,
    );
    if (applied) {
      notifyListeners();
      _messagePersistor?.call(normalized, List.unmodifiable(list));
    }
    return applied;
  }

  bool _applyRoomMessageCorrection({
    required String roomJid,
    required String sender,
    required String replaceId,
    required String newBody,
    required String rawXml,
    required DateTime timestamp,
    String? oobUrl,
    String? oobDescription,
    String? senderOccupantId,
  }) {
    final normalized = _bareJid(roomJid);
    final list = _roomMessages[normalized];
    if (list == null || list.isEmpty) {
      return false;
    }
    final applied = _applyCorrectionInList(
      list,
      sender: sender,
      replaceId: replaceId,
      newBody: newBody,
      oobUrl: oobUrl,
      oobDescription: oobDescription,
      rawXml: rawXml,
      timestamp: timestamp,
      matchSenderBare: false,
      senderOccupantId: senderOccupantId,
    );
    if (applied) {
      notifyListeners();
      _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
    }
    return applied;
  }

  bool _applyCorrectionInList(
    List<ChatMessage> list, {
    required String sender,
    required String replaceId,
    required String newBody,
    required String rawXml,
    required DateTime timestamp,
    required bool matchSenderBare,
    String? oobUrl,
    String? oobDescription,
    String? senderOccupantId,
  }) {
    return ChatMessageMutations.applyCorrectionInList(
      list,
      sender: sender,
      replaceId: replaceId,
      newBody: newBody,
      rawXml: rawXml,
      timestamp: timestamp,
      matchSenderBare: matchSenderBare,
      bareJid: _bareJid,
      oobUrl: oobUrl,
      oobDescription: oobDescription,
      senderOccupantId: senderOccupantId,
    );
  }

  // XEP-0424/XEP-0425: a placeholder body shown in place of a retracted or
  // moderated message's original text when that text was never seen - the
  // archive had already replaced it with a `<retracted/>` tombstone by the
  // time we fetched history (unlike a "live" retraction/moderation, where
  // we still see the original body and merely strike it through).
  static const String _retractionTombstonePlaceholder =
      'This message was retracted.';
  static const String _moderationTombstonePlaceholder =
      'This message was removed by a moderator.';

  // XEP-0424/XEP-0425: the body to show for a MAM tombstone - the
  // moderator's reason when a moderation tombstone discloses one,
  // otherwise the generic placeholder matching the retraction/moderation
  // kind.
  String _tombstoneBody(RetractionTombstone tombstone) {
    if (tombstone.isModeration) {
      final reason = tombstone.reason;
      if (reason != null && reason.isNotEmpty) {
        return reason;
      }
      return _moderationTombstonePlaceholder;
    }
    return _retractionTombstonePlaceholder;
  }

  // XEP-0424/XEP-0425: marks the 1:1 message just inserted for [messageId]
  // as a MAM-replayed tombstone - see
  // [ChatMessageMutations.markTombstoneByMessageId].
  bool _markDmTombstone({
    required String bareJid,
    required String messageId,
    required DateTime timestamp,
    required bool isModeration,
    String? reason,
  }) {
    final normalized = _bareJid(bareJid);
    final list = _messages[normalized];
    if (list == null || list.isEmpty) {
      return false;
    }
    final applied = ChatMessageMutations.markTombstoneByMessageId(
      list,
      messageId: messageId,
      timestamp: timestamp,
      isModeration: isModeration,
      reason: reason,
    );
    if (applied) {
      notifyListeners();
      _messagePersistor?.call(normalized, List.unmodifiable(list));
    }
    return applied;
  }

  // XEP-0424/XEP-0425: marks the room message just inserted for
  // [messageId] as a MAM-replayed tombstone - see
  // [ChatMessageMutations.markTombstoneByMessageId].
  bool _markRoomTombstone({
    required String roomJid,
    required String messageId,
    required DateTime timestamp,
    required bool isModeration,
    String? reason,
  }) {
    final normalized = _bareJid(roomJid);
    final list = _roomMessages[normalized];
    if (list == null || list.isEmpty) {
      return false;
    }
    final applied = ChatMessageMutations.markTombstoneByMessageId(
      list,
      messageId: messageId,
      timestamp: timestamp,
      isModeration: isModeration,
      reason: reason,
    );
    if (applied) {
      notifyListeners();
      _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
    }
    return applied;
  }

  // XEP-0424: marks a 1:1 message as retracted when we observe the live
  // `<retract/>` request, mirroring [_applyMessageCorrection].
  bool _applyMessageRetraction({
    required String bareJid,
    required String sender,
    required String retractId,
    required DateTime timestamp,
  }) {
    final normalized = _bareJid(bareJid);
    final list = _messages[normalized];
    if (list == null || list.isEmpty) {
      return false;
    }
    final applied = ChatMessageMutations.applyRetractionInList(
      list,
      sender: sender,
      retractId: retractId,
      timestamp: timestamp,
      matchSenderBare: true,
      bareJid: _bareJid,
    );
    if (applied) {
      notifyListeners();
      _messagePersistor?.call(normalized, List.unmodifiable(list));
    }
    return applied;
  }

  // XEP-0424: marks a room message as retracted when we observe the live
  // `<retract/>` request, mirroring [_applyRoomMessageCorrection].
  bool _applyRoomMessageRetraction({
    required String roomJid,
    required String sender,
    required String retractId,
    required DateTime timestamp,
    String? senderOccupantId,
  }) {
    final normalized = _bareJid(roomJid);
    final list = _roomMessages[normalized];
    if (list == null || list.isEmpty) {
      return false;
    }
    final applied = ChatMessageMutations.applyRetractionInList(
      list,
      sender: sender,
      retractId: retractId,
      timestamp: timestamp,
      matchSenderBare: false,
      bareJid: _bareJid,
      senderOccupantId: senderOccupantId,
    );
    if (applied) {
      notifyListeners();
      _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
    }
    return applied;
  }

  // XEP-0425: marks a room message as moderated (struck through, with a
  // "Moderated" chip, and its body replaced by the moderator's reason when
  // one was given) when we observe the room's moderation notice. Unlike
  // [_applyRoomMessageRetraction], no sender identity to authorise against
  // is passed in - the notice comes from the room's own bare JID, which
  // has already verified the moderator's authority before sending it.
  bool _applyRoomMessageModeration({
    required String roomJid,
    required String applyToId,
    required DateTime timestamp,
    String? reason,
  }) {
    final normalized = _bareJid(roomJid);
    final list = _roomMessages[normalized];
    if (list == null || list.isEmpty) {
      return false;
    }
    final applied = ChatMessageMutations.applyModerationInList(
      list,
      applyToId: applyToId,
      timestamp: timestamp,
      reason: reason,
    );
    if (applied) {
      notifyListeners();
      _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
    }
    return applied;
  }

  void _applyRoomReactionUpdate(
    String roomJid,
    String sender,
    String targetId,
    List<String> reactions,
  ) {
    final normalized = _bareJid(roomJid);
    final list = _roomMessages[normalized];
    if (list == null || list.isEmpty) {
      return;
    }
    final changed = _updateReactionsInList(
      list,
      sender,
      ReactionUpdate(targetId, reactions),
      isRoom: true,
    );
    if (!changed) {
      return;
    }
    notifyListeners();
    _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
  }

  bool _updateReactionsInList(
    List<ChatMessage> list,
    String sender,
    ReactionUpdate update, {
    required bool isRoom,
  }) {
    return ChatMessageMutations.updateReactionsInList(
      list,
      sender,
      update,
      isRoom: isRoom,
    );
  }

  String _serializeStanza(XmppElement stanza) {
    try {
      return stanza.buildXml().toXmlString(pretty: false);
    } catch (_) {
      return stanza.buildXmlString();
    }
  }

  Future<String?> _resolveHttpUploadServiceJid() async {
    final connection = _connection;
    if (connection == null) {
      return null;
    }
    if (_httpUploadServiceJid != null) {
      return _httpUploadServiceJid;
    }
    final features = connection.getSupportedFeatures();
    if (features.any((feature) => feature.xmppVar == httpUploadNamespace)) {
      _httpUploadServiceJid = connection.serverName.userAtDomain;
      return _httpUploadServiceJid;
    }
    final items = await _requestDiscoItems(connection.serverName.userAtDomain);
    for (final item in items) {
      final info = await _requestDiscoInfo(item);
      if (info != null && discoInfoSupportsHttpUpload(info)) {
        _httpUploadServiceJid = item;
        return _httpUploadServiceJid;
      }
    }
    return null;
  }

  Future<List<String>> _requestDiscoItems(String targetJid) async {
    final suggestions = await _requestDiscoItemSuggestions(targetJid);
    return suggestions.map((item) => item.jid).toList(growable: false);
  }

  Future<List<JidSuggestion>> _requestDiscoItemSuggestions(
    String targetJid,
  ) async {
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.GET);
    iqStanza.toJid = Jid.fromFullJid(targetJid);
    final query = XmppElement()..name = 'query';
    query.addAttribute(
      XmppAttribute('xmlns', 'http://jabber.org/protocol/disco#items'),
    );
    iqStanza.addChild(query);
    final result = await _sendIqAndAwait(iqStanza);
    if (result == null || result.type != IqStanzaType.RESULT) {
      return const [];
    }
    final resultQuery = result.getChild('query');
    if (resultQuery == null ||
        resultQuery.getAttribute('xmlns')?.value !=
            'http://jabber.org/protocol/disco#items') {
      return const [];
    }
    final items = <JidSuggestion>[];
    for (final child in resultQuery.children) {
      if (child.name != 'item') {
        continue;
      }
      final jid = child.getAttribute('jid')?.value?.trim() ?? '';
      if (jid.isNotEmpty) {
        final name = child.getAttribute('name')?.value?.trim();
        items.add(
          JidSuggestion(
            jid: jid,
            kind: DiscoveredJidKind.unknown,
            name: name?.isNotEmpty == true ? name : null,
          ),
        );
      }
    }
    return items;
  }

  Future<IqStanza?> _requestDiscoInfo(String targetJid) async {
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.GET);
    iqStanza.toJid = Jid.fromFullJid(targetJid);
    final query = XmppElement()..name = 'query';
    query.addAttribute(
      XmppAttribute('xmlns', 'http://jabber.org/protocol/disco#info'),
    );
    iqStanza.addChild(query);
    return _sendIqAndAwait(iqStanza);
  }

  /// PEP explorer: lists all nodes on the logged-in user's PEP service by
  /// sending a XEP-0030 disco#items query to their own bare JID (XEP-0163
  /// §4.2 requires PEP services to answer disco#items with the set of nodes
  /// that have items, but in practice many servers list every node the
  /// account owns regardless of whether it currently has items).
  Future<List<PepNodeSummary>> fetchPepNodes() async {
    final selfJid = _currentUserBareJid;
    if (selfJid == null || selfJid.isEmpty) {
      return const [];
    }
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.GET);
    iqStanza.toJid = Jid.fromFullJid(selfJid);
    final query = XmppElement()..name = 'query';
    query.addAttribute(XmppAttribute('xmlns', discoItemsXmlns));
    iqStanza.addChild(query);
    final result = await _sendIqAndAwait(iqStanza);
    return parsePepNodeSummaries(result);
  }

  /// PEP explorer: fetches [node]'s configuration form via a
  /// `pubsub#owner` `<configure/>` GET IQ (XEP-0060 §8.2).
  Future<List<PepNodeConfigField>> fetchPepNodeConfig(String node) async {
    final result = await _fetchPepNodeConfigResult(node);
    return parsePepNodeConfig(result);
  }

  /// PEP explorer: fetches [node]'s `FORM_TYPE` (needed to submit an edited
  /// configuration back, since it must be echoed unchanged), alongside the
  /// node's current configuration form.
  Future<String?> fetchPepNodeConfigFormType(String node) async {
    final result = await _fetchPepNodeConfigResult(node);
    return parsePepNodeConfigFormType(result);
  }

  Future<IqStanza?> _fetchPepNodeConfigResult(String node) async {
    final selfJid = _currentUserBareJid;
    if (selfJid == null || selfJid.isEmpty) {
      return null;
    }
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.GET);
    iqStanza.toJid = Jid.fromFullJid(selfJid);
    final pubsub = XmppElement()..name = 'pubsub';
    pubsub.addAttribute(XmppAttribute('xmlns', pepPubsubOwnerXmlns));
    final configure = XmppElement()..name = 'configure';
    configure.addAttribute(XmppAttribute('node', node));
    pubsub.addChild(configure);
    iqStanza.addChild(pubsub);
    return _sendIqAndAwait(iqStanza);
  }

  /// PEP explorer: submits an edited configuration for [node] via a
  /// `pubsub#owner` `<configure/>` SET IQ carrying a `submit` data form
  /// (XEP-0060 §8.2.4). [formType] should be the value previously obtained
  /// from [fetchPepNodeConfigFormType], and is echoed back as required.
  ///
  /// Returns `null` on success, or a human-readable error condition (see
  /// [pepIqErrorCondition]) on failure.
  Future<String?> submitPepNodeConfig(
    String node,
    String? formType,
    List<PepNodeConfigField> fields,
  ) async {
    final selfJid = _currentUserBareJid;
    if (selfJid == null || selfJid.isEmpty) {
      return 'not-connected';
    }
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.SET);
    iqStanza.toJid = Jid.fromFullJid(selfJid);
    final pubsub = XmppElement()..name = 'pubsub';
    pubsub.addAttribute(XmppAttribute('xmlns', pepPubsubOwnerXmlns));
    final configure = XmppElement()..name = 'configure';
    configure.addAttribute(XmppAttribute('node', node));
    configure.addChild(buildPepNodeConfigSubmitForm(formType, fields));
    pubsub.addChild(configure);
    iqStanza.addChild(pubsub);
    final result = await _sendIqAndAwait(iqStanza);
    final condition = pepIqErrorCondition(result);
    if (condition == null) {
      return null;
    }
    final text = pepIqErrorText(result);
    return text != null ? '$condition: $text' : condition;
  }

  /// PEP explorer: fetches the list of items currently published to [node]
  /// via a `pubsub` `<items/>` GET IQ (XEP-0060 §6.1).
  Future<List<PepNodeItem>> fetchPepNodeItems(String node) async {
    final selfJid = _currentUserBareJid;
    if (selfJid == null || selfJid.isEmpty) {
      return const [];
    }
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.GET);
    iqStanza.toJid = Jid.fromFullJid(selfJid);
    final pubsub = XmppElement()..name = 'pubsub';
    pubsub.addAttribute(XmppAttribute('xmlns', pepPubsubXmlns));
    final items = XmppElement()..name = 'items';
    items.addAttribute(XmppAttribute('node', node));
    pubsub.addChild(items);
    iqStanza.addChild(pubsub);
    final result = await _sendIqAndAwait(iqStanza);
    return parsePepNodeItems(result);
  }

  /// Room administration: fetches [roomJid]'s configuration form via a
  /// `muc#owner` `<query/>` GET IQ (XEP-0045 §10.2).
  Future<List<RoomConfigField>> fetchRoomConfig(String roomJid) async {
    final result = await _fetchRoomConfigResult(roomJid);
    return parseRoomConfig(result);
  }

  /// Room administration: fetches [roomJid]'s `FORM_TYPE` (needed to submit
  /// an edited configuration back, since it must be echoed unchanged),
  /// alongside the room's current configuration form.
  Future<String?> fetchRoomConfigFormType(String roomJid) async {
    final result = await _fetchRoomConfigResult(roomJid);
    return parseRoomConfigFormType(result);
  }

  Future<IqStanza?> _fetchRoomConfigResult(String roomJid) async {
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.GET);
    iqStanza.toJid = Jid.fromFullJid(roomJid);
    final query = XmppElement()..name = 'query';
    query.addAttribute(XmppAttribute('xmlns', mucOwnerXmlns));
    iqStanza.addChild(query);
    return _sendIqAndAwait(iqStanza);
  }

  /// Room administration: submits an edited configuration for [roomJid] via
  /// a `muc#owner` `<query/>` SET IQ carrying a `submit` data form
  /// (XEP-0045 §10.2). [formType] should be the value previously obtained
  /// from [fetchRoomConfigFormType], and is echoed back as required.
  ///
  /// Returns `null` on success, or a human-readable error condition (see
  /// [roomConfigIqErrorCondition]) on failure.
  Future<String?> submitRoomConfig(
    String roomJid,
    String? formType,
    List<RoomConfigField> fields,
  ) async {
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.SET);
    iqStanza.toJid = Jid.fromFullJid(roomJid);
    final query = XmppElement()..name = 'query';
    query.addAttribute(XmppAttribute('xmlns', mucOwnerXmlns));
    query.addChild(buildRoomConfigSubmitForm(formType, fields));
    iqStanza.addChild(query);
    final result = await _sendIqAndAwait(iqStanza);
    final condition = roomConfigIqErrorCondition(result);
    if (condition == null) {
      return null;
    }
    final text = roomConfigIqErrorText(result);
    return text != null ? '$condition: $text' : condition;
  }

  /// Room administration: changes [nick]'s MUC role in [roomJid] (e.g.
  /// `moderator`, `participant`, `visitor`, or `none` to kick them) via a
  /// `muc#admin` `<query/>` SET IQ (XEP-0045 §8.2/§9.6).
  ///
  /// Returns `null` on success, or a human-readable error condition (see
  /// [roomConfigIqErrorCondition]) on failure.
  Future<String?> setRoomOccupantRole(
    String roomJid,
    String nick,
    String role,
  ) async {
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.SET);
    iqStanza.toJid = Jid.fromFullJid(roomJid);
    final query = XmppElement()..name = 'query';
    query.addAttribute(XmppAttribute('xmlns', mucAdminXmlns));
    final item = XmppElement()..name = 'item';
    item.addAttribute(XmppAttribute('nick', nick));
    item.addAttribute(XmppAttribute('role', role));
    query.addChild(item);
    iqStanza.addChild(query);
    final result = await _sendIqAndAwait(iqStanza);
    final condition = roomConfigIqErrorCondition(result);
    if (condition == null) {
      return null;
    }
    final text = roomConfigIqErrorText(result);
    return text != null ? '$condition: $text' : condition;
  }

  /// Room administration: kicks [nick] from [roomJid] by setting their role
  /// to `none` (XEP-0045 §8.2), optionally giving a human-readable
  /// [reason].
  ///
  /// Returns `null` on success, or a human-readable error condition on
  /// failure.
  Future<String?> kickRoomOccupant(
    String roomJid,
    String nick, {
    String? reason,
  }) async {
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.SET);
    iqStanza.toJid = Jid.fromFullJid(roomJid);
    final query = XmppElement()..name = 'query';
    query.addAttribute(XmppAttribute('xmlns', mucAdminXmlns));
    final item = XmppElement()..name = 'item';
    item.addAttribute(XmppAttribute('nick', nick));
    item.addAttribute(XmppAttribute('role', 'none'));
    if (reason != null && reason.trim().isNotEmpty) {
      final reasonElement = XmppElement()..name = 'reason';
      reasonElement.textValue = reason.trim();
      item.addChild(reasonElement);
    }
    query.addChild(item);
    iqStanza.addChild(query);
    final result = await _sendIqAndAwait(iqStanza);
    final condition = roomConfigIqErrorCondition(result);
    if (condition == null) {
      return null;
    }
    final text = roomConfigIqErrorText(result);
    return text != null ? '$condition: $text' : condition;
  }

  /// Room administration: changes [jid]'s MUC affiliation with [roomJid]
  /// (e.g. `owner`, `admin`, `member`, `none`, or `outcast` to ban them) via
  /// a `muc#admin` `<query/>` SET IQ (XEP-0045 §9.1-§9.5), optionally giving
  /// a human-readable [reason].
  ///
  /// [jid] must be the occupant's real bare JID (affiliation changes are
  /// keyed by JID, not by room nick).
  ///
  /// Returns `null` on success, or a human-readable error condition on
  /// failure.
  Future<String?> setRoomOccupantAffiliation(
    String roomJid,
    String jid,
    String affiliation, {
    String? reason,
  }) async {
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.SET);
    iqStanza.toJid = Jid.fromFullJid(roomJid);
    final query = XmppElement()..name = 'query';
    query.addAttribute(XmppAttribute('xmlns', mucAdminXmlns));
    final item = XmppElement()..name = 'item';
    item.addAttribute(XmppAttribute('jid', jid));
    item.addAttribute(XmppAttribute('affiliation', affiliation));
    if (reason != null && reason.trim().isNotEmpty) {
      final reasonElement = XmppElement()..name = 'reason';
      reasonElement.textValue = reason.trim();
      item.addChild(reasonElement);
    }
    query.addChild(item);
    iqStanza.addChild(query);
    final result = await _sendIqAndAwait(iqStanza);
    final condition = roomConfigIqErrorCondition(result);
    if (condition == null) {
      return null;
    }
    final text = roomConfigIqErrorText(result);
    return text != null ? '$condition: $text' : condition;
  }

  // XEP-0425: moderates (retracts, on behalf of a moderator) the message
  // identified by [stanzaId] (the XEP-0359 archive id assigned by the room,
  // surfaced as `ChatMessage.stanzaId`) in [roomJid], optionally giving a
  // human-readable [reason]. If [reason] is empty, no `<reason/>` element
  // is included in the request, per the spec allowing it to be omitted.
  //
  // On success, applies the moderation locally immediately (reusing the
  // same mutation used for the room's own moderation notice) rather than
  // waiting for that notice to arrive.
  //
  // Returns `null` on success, or a human-readable error condition on
  // failure.
  Future<String?> moderateRoomMessage({
    required String roomJid,
    required String stanzaId,
    String? reason,
  }) async {
    if (stanzaId.isEmpty) {
      return 'invalid-stanza-id';
    }
    final normalized = _bareJid(roomJid);
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.SET);
    iqStanza.toJid = Jid.fromFullJid(normalized);
    final moderate = XmppElement()..name = 'moderate';
    moderate.addAttribute(
      XmppAttribute('xmlns', 'urn:xmpp:message-moderate:0'),
    );
    moderate.addAttribute(XmppAttribute('id', stanzaId));
    final retract = XmppElement()..name = 'retract';
    retract.addAttribute(XmppAttribute('xmlns', _retractNamespace));
    moderate.addChild(retract);
    final trimmedReason = reason?.trim();
    if (trimmedReason != null && trimmedReason.isNotEmpty) {
      final reasonElement = XmppElement()..name = 'reason';
      reasonElement.textValue = trimmedReason;
      moderate.addChild(reasonElement);
    }
    iqStanza.addChild(moderate);
    final result = await _sendIqAndAwait(iqStanza);
    final condition = roomConfigIqErrorCondition(result);
    if (condition != null) {
      final text = roomConfigIqErrorText(result);
      return text != null ? '$condition: $text' : condition;
    }
    _applyRoomMessageModeration(
      roomJid: normalized,
      applyToId: stanzaId,
      timestamp: DateTime.now(),
      reason: (trimmedReason != null && trimmedReason.isNotEmpty)
          ? trimmedReason
          : null,
    );
    return null;
  }

  Future<List<JidSuggestion>> _requestJidSearch(
    String searchService,
    String term,
  ) async {
    final formIq = IqStanza(AbstractStanza.getRandomId(), IqStanzaType.GET)
      ..toJid = Jid.fromFullJid(searchService);
    formIq.addChild(
      XmppElement()
        ..name = 'query'
        ..addAttribute(XmppAttribute('xmlns', jidSearchNamespace)),
    );
    final form = await _sendIqAndAwait(formIq);
    final advertised = parseJidSearchFields(form);
    final useDataForm = hasJidSearchDataForm(form);
    // Nick is the most widely implemented legacy field, so retain it as a
    // fallback for directories which do not return a usable search form.
    final fields = advertised.isEmpty
        ? const <String>['nick']
        : sensibleJidSearchFields.where(advertised.contains).toList();
    final resultLists = await Future.wait(
      fields.map(
        (field) => _requestJidSearchField(
          searchService,
          field,
          term,
          useDataForm: useDataForm,
        ),
      ),
    );
    final seen = <String>{};
    return [
      for (final result in resultLists.expand((items) => items))
        if (seen.add(result.jid.toLowerCase())) result,
    ];
  }

  Future<List<JidSuggestion>> _requestJidSearchField(
    String searchService,
    String field,
    String term, {
    required bool useDataForm,
  }) async {
    final iq = IqStanza(AbstractStanza.getRandomId(), IqStanzaType.SET)
      ..toJid = Jid.fromFullJid(searchService);
    final query = XmppElement()..name = 'query';
    query.addAttribute(XmppAttribute('xmlns', jidSearchNamespace));
    if (useDataForm) {
      final form = XmppElement()..name = 'x';
      form.addAttribute(XmppAttribute('xmlns', 'jabber:x:data'));
      form.addAttribute(XmppAttribute('type', 'submit'));
      final formType = XmppElement()..name = 'field';
      formType.addAttribute(XmppAttribute('var', 'FORM_TYPE'));
      formType.addAttribute(XmppAttribute('type', 'hidden'));
      formType.addChild(
        XmppElement()
          ..name = 'value'
          ..textValue = jidSearchNamespace,
      );
      final searchField = XmppElement()..name = 'field';
      searchField.addAttribute(XmppAttribute('var', field));
      searchField.addChild(
        XmppElement()
          ..name = 'value'
          ..textValue = term,
      );
      form.addChild(formType);
      form.addChild(searchField);
      query.addChild(form);
    } else {
      query.addChild(
        XmppElement()
          ..name = field
          ..textValue = term,
      );
    }
    iq.addChild(query);
    return parseJidSearchResults(await _sendIqAndAwait(iq));
  }

  Future<HttpUploadSlot?> _requestHttpUploadSlot({
    required String uploadService,
    required String fileName,
    required int size,
    String? contentType,
  }) async {
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.GET);
    iqStanza.toJid = Jid.fromFullJid(uploadService);
    iqStanza.addChild(
      buildHttpUploadRequest(
        fileName: fileName,
        size: size,
        contentType: contentType,
      ),
    );
    final result = await _sendIqAndAwait(iqStanza);
    if (result == null) {
      return null;
    }
    return HttpUploadSlot.fromIq(result);
  }

  Future<bool> _uploadToSlot({
    required HttpUploadSlot slot,
    required Uint8List bytes,
    String? contentType,
  }) async {
    final headers = Map<String, String>.from(slot.putHeaders);
    if (contentType != null &&
        contentType.isNotEmpty &&
        !_hasHeader(headers, 'content-type')) {
      headers['Content-Type'] = contentType;
    }
    try {
      final response = await http.put(
        slot.putUrl,
        headers: headers,
        body: bytes,
      );
      return response.statusCode >= 200 && response.statusCode < 300;
    } catch (_) {
      return false;
    }
  }

  bool _hasHeader(Map<String, String> headers, String name) {
    final target = name.toLowerCase();
    return headers.keys.any((key) => key.toLowerCase() == target);
  }

  // Builds a file/media-sharing message. Primary mechanism is XEP-0447
  // Stateless File Sharing (`urn:xmpp:sfs:0`), wrapping a XEP-0446 file
  // metadata element (`urn:xmpp:file:metadata:0`) and a XEP-0066-free
  // `<sources/>` pointing at [url]. A legacy `jabber:x:oob` `<x/>` child
  // is always included alongside for older/other clients that don't
  // understand SFS yet (many real-world SFS deployments do the same). For
  // image/video/audio [mimeType]s we additionally add a XEP-0385 Stateless
  // Inline Media Sharing compatibility `<reference/>` per XEP-0447 §4.3.
  // [addFileSharing] lets callers that aren't sharing an actual "file"
  // (e.g. WebXDC widgets) opt out and keep sending plain OOB.
  MessageStanza _buildOobMessageStanza({
    required String targetJid,
    required String messageId,
    required String url,
    String? description,
    required bool isRoom,
    String? body,
    String? threadId,
    String? mimeType,
    int? fileSize,
    String disposition = 'attachment',
    String? hashBase64,
    int? width,
    int? height,
    bool addFileSharing = true,
  }) {
    final stanza = MessageStanza(
      messageId,
      isRoom ? MessageStanzaType.GROUPCHAT : MessageStanzaType.CHAT,
    );
    stanza.toJid = Jid.fromFullJid(targetJid);
    if (!isRoom) {
      stanza.fromJid = _connection?.fullJid;
    }
    stanza.body = (body != null && body.trim().isNotEmpty) ? body.trim() : url;
    final trimmedThreadId = threadId?.trim();
    if (trimmedThreadId != null && trimmedThreadId.isNotEmpty) {
      final thread = XmppElement()..name = 'thread';
      thread.textValue = trimmedThreadId;
      stanza.addChild(thread);
    }
    final trimmedDescription = description?.trim();
    if (addFileSharing) {
      stanza.addChild(
        _buildFileSharingElement(
          url: url,
          description: trimmedDescription,
          disposition: disposition,
          mimeType: mimeType,
          fileName: trimmedDescription,
          fileSize: fileSize,
          hashBase64: hashBase64,
          width: width,
          height: height,
        ),
      );
      final simsReference = _buildSimsCompatReference(
        url: url,
        fileName: trimmedDescription,
        fileSize: fileSize,
        mimeType: mimeType,
        hashBase64: hashBase64,
      );
      if (simsReference != null) {
        stanza.addChild(simsReference);
      }
    }
    final oob = XmppElement()..name = 'x';
    oob.addAttribute(XmppAttribute('xmlns', 'jabber:x:oob'));
    final urlElement = XmppElement()..name = 'url';
    urlElement.textValue = url;
    oob.addChild(urlElement);
    if (trimmedDescription != null && trimmedDescription.isNotEmpty) {
      final descElement = XmppElement()..name = 'desc';
      descElement.textValue = trimmedDescription;
      oob.addChild(descElement);
    }
    stanza.addChild(oob);
    stanza.addChild(
      _buildFallbackElement(start: 0, end: stanza.body!.runes.length),
    );
    if (!isRoom) {
      final receiptRequest = XmppElement()..name = 'request';
      receiptRequest.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:receipts'));
      stanza.addChild(receiptRequest);
      final markable = XmppElement()..name = 'markable';
      markable.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:chat-markers:0'));
      stanza.addChild(markable);
    }
    return stanza;
  }

  // XEP-0447 §3.2/§4: `<file-sharing/>` wrapping a XEP-0446 `<file/>`
  // metadata element and a `<sources/>` list with a single `<url-data/>`
  // source (the only source type we produce, since we always have a
  // plain HTTP(S) URL from HTTP Upload or Jingle-over-HTTP).
  XmppElement _buildFileSharingElement({
    required String url,
    String? description,
    required String disposition,
    String? mimeType,
    String? fileName,
    int? fileSize,
    String? hashBase64,
    int? width,
    int? height,
  }) {
    final fileSharing = XmppElement()..name = 'file-sharing';
    fileSharing.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:sfs:0'));
    fileSharing.addAttribute(XmppAttribute('disposition', disposition));
    fileSharing.addChild(
      _buildFileMetadataElement(
        xmlns: 'urn:xmpp:file:metadata:0',
        description: description,
        mimeType: mimeType,
        fileName: fileName,
        fileSize: fileSize,
        hashBase64: hashBase64,
        width: width,
        height: height,
      ),
    );
    final sources = XmppElement()..name = 'sources';
    final urlData = XmppElement()..name = 'url-data';
    urlData.addAttribute(
      XmppAttribute('xmlns', 'http://jabber.org/protocol/url-data'),
    );
    urlData.addAttribute(XmppAttribute('target', url));
    sources.addChild(urlData);
    fileSharing.addChild(sources);
    return fileSharing;
  }

  // Shared by the XEP-0446 `<file/>` metadata used in SFS and the
  // structurally-similar XEP-0234 Jingle `<file/>` element reused by SIMS.
  XmppElement _buildFileMetadataElement({
    required String xmlns,
    String? description,
    String? mimeType,
    String? fileName,
    int? fileSize,
    String? hashBase64,
    int? width,
    int? height,
  }) {
    final file = XmppElement()..name = 'file';
    file.addAttribute(XmppAttribute('xmlns', xmlns));
    if (mimeType != null && mimeType.isNotEmpty) {
      final mediaType = XmppElement()..name = 'media-type';
      mediaType.textValue = mimeType;
      file.addChild(mediaType);
    }
    if (fileName != null && fileName.isNotEmpty) {
      final name = XmppElement()..name = 'name';
      name.textValue = fileName;
      file.addChild(name);
    }
    if (fileSize != null) {
      final size = XmppElement()..name = 'size';
      size.textValue = fileSize.toString();
      file.addChild(size);
    }
    if (width != null && height != null) {
      final dimensions = XmppElement()..name = 'dimensions';
      dimensions.textValue = '${width}x$height';
      file.addChild(dimensions);
    }
    if (hashBase64 != null && hashBase64.isNotEmpty) {
      final hash = XmppElement()..name = 'hash';
      hash.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:hashes:2'));
      hash.addAttribute(XmppAttribute('algo', 'sha-256'));
      hash.textValue = hashBase64;
      file.addChild(hash);
    }
    if (description != null && description.isNotEmpty) {
      final desc = XmppElement()..name = 'desc';
      desc.textValue = description;
      file.addChild(desc);
    }
    return file;
  }

  // XEP-0447 §4.3: for image/video/audio shares, add a XEP-0385 Stateless
  // Inline Media Sharing compatibility `<reference/>` alongside the SFS
  // `<file-sharing/>` element, so clients that only understand SIMS can
  // still render an inline preview. Returns null for non-media types.
  XmppElement? _buildSimsCompatReference({
    required String url,
    String? fileName,
    int? fileSize,
    String? mimeType,
    String? hashBase64,
  }) {
    if (mimeType == null ||
        !(mimeType.startsWith('image/') ||
            mimeType.startsWith('video/') ||
            mimeType.startsWith('audio/'))) {
      return null;
    }
    final mediaSharing = XmppElement()..name = 'media-sharing';
    mediaSharing.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:sims:1'));
    mediaSharing.addChild(
      _buildFileMetadataElement(
        xmlns: 'urn:xmpp:jingle:apps:file-transfer:5',
        mimeType: mimeType,
        fileName: fileName,
        fileSize: fileSize,
        hashBase64: hashBase64,
      ),
    );
    final sources = XmppElement()..name = 'sources';
    final sourceReference = XmppElement()..name = 'reference';
    sourceReference.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:reference:0'));
    sourceReference.addAttribute(XmppAttribute('type', 'data'));
    sourceReference.addAttribute(XmppAttribute('uri', url));
    sources.addChild(sourceReference);
    mediaSharing.addChild(sources);
    final reference = XmppElement()..name = 'reference';
    reference.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:reference:0'));
    reference.addAttribute(XmppAttribute('type', 'data'));
    reference.addChild(mediaSharing);
    return reference;
  }

  // XEP-0491: build a state-update message reusing [threadId] with a
  // <x xmlns='urn:xmpp:webxdc:0'/> child (and optional human-readable body).
  MessageStanza _buildWebxdcUpdateMessageStanza({
    required String targetJid,
    required String messageId,
    required String threadId,
    required bool isRoom,
    WebxdcUpdatePayload? update,
    String? body,
  }) {
    final stanza = MessageStanza(
      messageId,
      isRoom ? MessageStanzaType.GROUPCHAT : MessageStanzaType.CHAT,
    );
    stanza.toJid = Jid.fromFullJid(targetJid);
    if (!isRoom) {
      stanza.fromJid = _connection?.fullJid;
    }
    final trimmedBody = body?.trim();
    if (trimmedBody != null && trimmedBody.isNotEmpty) {
      stanza.body = trimmedBody;
    }
    final thread = XmppElement()..name = 'thread';
    thread.textValue = threadId;
    stanza.addChild(thread);
    stanza.addChild(
      buildWebxdcUpdateElement(
        document: update?.document,
        summary: update?.summary,
        json: update?.json,
      ),
    );
    if (!isRoom) {
      final receiptRequest = XmppElement()..name = 'request';
      receiptRequest.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:receipts'));
      stanza.addChild(receiptRequest);
      final markable = XmppElement()..name = 'markable';
      markable.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:chat-markers:0'));
      stanza.addChild(markable);
    }
    return stanza;
  }

  MessageStanza _buildChatMessageStanza({
    required String toBareJid,
    required String messageId,
    required String body,
    ReplyReference? reply,
  }) {
    final stanza = MessageStanza(messageId, MessageStanzaType.CHAT);
    stanza.toJid = Jid.fromFullJid(toBareJid);
    final connectionFullJid = _connection?.fullJid;
    if (connectionFullJid != null) {
      stanza.fromJid = connectionFullJid;
    }
    final payloadBody = _buildReplyBody(reply, body);
    stanza.body = payloadBody;
    if (reply != null) {
      stanza.addChild(_buildReplyElement(reply));
      stanza.addChild(
        _buildFallbackElement(
          start: 0,
          end: reply.fallback.runes.length,
          forNamespace: _replyNamespace,
        ),
      );
    }
    final receiptRequest = XmppElement()..name = 'request';
    receiptRequest.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:receipts'));
    stanza.addChild(receiptRequest);
    final markable = XmppElement()..name = 'markable';
    markable.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:chat-markers:0'));
    stanza.addChild(markable);
    final pendingLabel = _pendingSecurityLabel[_bareJid(toBareJid)];
    if (pendingLabel != null) {
      stanza.addChild(_deepCopyElement(pendingLabel.element));
    }
    return stanza;
  }

  /// Deep-copies an [XmppElement] subtree (round-tripping through XML text)
  /// so a staged XEP-0258 `<securitylabel/>` (or any other element) can be
  /// attached to an outgoing stanza without the two sharing mutable state.
  XmppElement _deepCopyElement(XmppElement element) {
    return _xmlElementFromString(element.buildXmlString());
  }

  XmppElement _buildReplyElement(ReplyReference reply) {
    final element = XmppElement()..name = 'reply';
    element.addAttribute(XmppAttribute('xmlns', _replyNamespace));
    element.addAttribute(XmppAttribute('id', reply.id));
    if (reply.toJid.isNotEmpty) {
      element.addAttribute(XmppAttribute('to', reply.toJid));
    }
    return element;
  }

  XmppElement _buildFallbackElement({
    required int start,
    required int end,
    String? forNamespace,
  }) {
    final fallback = XmppElement()..name = 'fallback';
    fallback.addAttribute(XmppAttribute('xmlns', _fallbackNamespace));
    if (forNamespace != null && forNamespace.isNotEmpty) {
      fallback.addAttribute(XmppAttribute('for', forNamespace));
    }
    final bodyFallback = XmppElement()..name = 'body';
    bodyFallback.addAttribute(XmppAttribute('start', start.toString()));
    bodyFallback.addAttribute(XmppAttribute('end', end.toString()));
    fallback.addChild(bodyFallback);
    return fallback;
  }

  String _buildReplyBody(ReplyReference? reply, String body) {
    if (reply == null) {
      return body;
    }
    return '${reply.fallback}$body';
  }

  Future<IqStanza?> _sendIqAndAwait(
    IqStanza stanza, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final connection = _connection;
    final id = stanza.id;
    if (connection == null || id == null || id.isEmpty) {
      return null;
    }
    final router = IqRouter.getInstance(connection);
    final completer = Completer<IqStanza?>();
    Timer? timer;
    timer = Timer(timeout, () {
      router.unregisterResponseHandler(id);
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    });
    router.registerResponseHandler(id, (response) {
      timer?.cancel();
      if (!completer.isCompleted) {
        completer.complete(response);
      }
    });
    connection.writeStanza(stanza);
    return completer.future;
  }

  XmppElement _buildReplaceElement(String replaceId) {
    final replace = XmppElement()..name = 'replace';
    replace.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:message-correct:0'));
    replace.addAttribute(XmppAttribute('id', replaceId));
    return replace;
  }

  // XEP-0424: builds the `<retract id='.../>` element. For MUC this
  // targets the XEP-0359 stanza-id of the message being retracted, as
  // the spec requires; for 1:1 (or when a room message has no confirmed
  // stanza-id yet) it falls back to the stanza id attribute instead -
  // see the caller in main.dart.
  XmppElement _buildRetractElement(String retractId) {
    final retract = XmppElement()..name = 'retract';
    retract.addAttribute(XmppAttribute('xmlns', _retractNamespace));
    retract.addAttribute(XmppAttribute('id', retractId));
    return retract;
  }

  // XEP-0491: derives a simple display filename for a widget offer's
  // `.xdc` attachment arriving in a room, where (unlike the 1:1 path) no
  // separate oob `<desc/>` is surfaced - just the last path segment of
  // the oob URL.
  String? _deriveRoomWebxdcFileName(String? oobUrl) {
    if (oobUrl == null || oobUrl.isEmpty) {
      return null;
    }
    final uri = Uri.tryParse(oobUrl);
    final segments = uri?.pathSegments ?? const <String>[];
    for (final segment in segments.reversed) {
      if (segment.isNotEmpty) {
        return segment;
      }
    }
    return null;
  }

  String _buildIncomingGroupFallbackXml(MucMessage message) {
    final id =
        message.messageId ?? message.stanzaId ?? AbstractStanza.getRandomId();
    final stanza = MessageStanza(id, MessageStanzaType.GROUPCHAT);
    stanza.fromJid = Jid.fromFullJid('${message.roomJid}/${message.nick}');
    stanza.body = message.body;
    return _serializeStanza(stanza);
  }

  bool _isArchivedStanza(MessageStanza stanza) {
    for (final child in stanza.children) {
      if (child.name == 'result') {
        return true;
      }
      if (child.name == 'delay' &&
          child.getAttribute('xmlns')?.value == 'urn:xmpp:delay') {
        return true;
      }
    }
    return false;
  }

  void _sendReceipt(String toBareJid, String messageId) {
    final operation = ControlMessageOperation(
      kind: ControlMessageKind.receipt,
      toJid: toBareJid,
      referencedId: messageId,
    );
    _controlMessageOutbox.put(operation);
    _writeControlMessage(operation);
  }

  void _writeControlMessage(ControlMessageOperation operation) {
    final connection = _connection;
    if (connection == null || operation.kind == ControlMessageKind.mds) return;
    final stanzaId = AbstractStanza.getRandomId();
    final stanza = MessageStanza(stanzaId, MessageStanzaType.CHAT);
    stanza.toJid = Jid.fromFullJid(operation.toJid);
    stanza.fromJid = connection.fullJid;
    final element = XmppElement()
      ..name = operation.kind == ControlMessageKind.receipt
          ? 'received'
          : operation.markerName!;
    element.addAttribute(
      XmppAttribute(
        'xmlns',
        operation.kind == ControlMessageKind.receipt
            ? 'urn:xmpp:receipts'
            : 'urn:xmpp:chat-markers:0',
      ),
    );
    element.addAttribute(XmppAttribute('id', operation.referencedId));
    stanza.addChild(element);
    _controlMessageOutbox.correlate(stanzaId, operation);
    connection.writeStanza(stanza);
  }

  void _sendMarker(String toBareJid, String messageId, String name) {
    final operation = ControlMessageOperation(
      kind: ControlMessageKind.marker,
      toJid: toBareJid,
      referencedId: messageId,
      markerName: name,
    );
    _controlMessageOutbox.put(operation);
    _writeControlMessage(operation);
  }

  void _replayControlMessageOutbox() {
    for (final operation in _controlMessageOutbox.pending) {
      if (operation.kind == ControlMessageKind.mds) {
        _retryPendingMdsPublish(operation);
      } else {
        _writeControlMessage(operation);
      }
    }
  }

  /// Retries a previously-failed XEP-0490 "displayed" publish for
  /// [operation.toJid] on reconnect.
  ///
  /// Crucially, this does **not** blindly resend the frozen
  /// `operation.referencedId` that was cached in the outbox whenever the
  /// original publish was queued - possibly a long time ago, for a chat
  /// that hasn't been reopened since. The MDS node is a single, per-user
  /// PEP item per chat shared by every one of the account's devices, so
  /// republishing a stale snapshot risks asserting a *regressed* "displayed"
  /// position the moment we reconnect - making an already-read chat look
  /// unread again on other devices (see the "Message Displayed Sync"
  /// investigation).
  ///
  /// Instead, we only retry once this chat's MAM history is known to be
  /// fully caught up (so the local message list is authoritative, not
  /// behind what other devices may have already advanced to), and even
  /// then we recompute the "displayed" stanza-id fresh from the current
  /// local message list rather than trusting the cached value.
  void _retryPendingMdsPublish(ControlMessageOperation operation) {
    final selfBareJid = _currentUserBareJid;
    if (selfBareJid == null || selfBareJid.isEmpty) {
      return;
    }
    final bareJid = operation.toJid;
    final isRoom = _roomMessages.containsKey(bareJid) || isBookmark(bareJid);
    if (!_isMamCatchUpComplete(bareJid, isRoom: isRoom)) {
      // Local history for this chat isn't confirmed current yet - leave the
      // operation pending rather than publish a possibly-stale position.
      // It will be retried on a later reconnect once catch-up completes, or
      // superseded as soon as the chat is opened or a new message arrives.
      return;
    }
    final list = isRoom ? _roomMessages[bareJid] : _messages[bareJid];
    if (list == null || list.isEmpty) {
      return;
    }
    ChatMessage? latest;
    for (final message in list.reversed) {
      if (!message.outgoing &&
          message.stanzaId != null &&
          message.stanzaId!.isNotEmpty) {
        latest = message;
        break;
      }
    }
    if (latest == null) {
      return;
    }
    final byValue = isRoom ? bareJid : selfBareJid;
    unawaited(
      _doPublishMdsDisplayed(
        chatJid: bareJid,
        stanzaId: latest.stanzaId!,
        byValue: byValue,
        selfBareJid: selfBareJid,
      ),
    );
  }

  void _setupPresence() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final presenceManager = PresenceManager.getInstance(connection);
    _presenceSubscription?.cancel();
    _presenceSubscription = presenceManager.presenceStream.listen((presence) {
      final jid = presence.jid?.userAtDomain;
      if (jid == null || jid.isEmpty) {
        return;
      }
      final fullJid = presence.jid?.fullJid;
      final normalized = _bareJid(jid);
      _presenceByBareJid[normalized] = presence;
      final status = presence.status?.toLowerCase();
      if (fullJid != null && fullJid.isNotEmpty) {
        if (status == 'unavailable') {
          _presenceByFullJid.remove(fullJid);
        } else {
          _presenceByFullJid[fullJid] = presence;
        }
      }
      if (status != 'unavailable') {
        _lastSeenAt[normalized] = DateTime.now();
        _serverNotFound.remove(normalized);
      }
      notifyListeners();
    });
    _presenceErrorSubscription?.cancel();
    _presenceErrorSubscription = presenceManager.errorStream.listen((error) {
      final stanza = error.presenceStanza;
      final jid = stanza?.fromJid?.userAtDomain;
      if (jid == null || jid.isEmpty) {
        return;
      }
      final normalized = _bareJid(jid);
      final errorElement = stanza?.getChild('error');
      final hasServerNotFound =
          errorElement?.children.any(
            (child) =>
                child.name == 'remote-server-not-found' ||
                child.name == 'server-not-found',
          ) ??
          false;
      if (hasServerNotFound) {
        _serverNotFound.add(normalized);
        notifyListeners();
      }
    });
  }

  /// Currently selected end-to-end-encryption protocol for the 1:1
  /// conversation with [bareJid] (defaults to [EncryptionProtocol.none]
  /// before a connection/[EncryptionManager] has been set up).
  EncryptionProtocol encryptionProtocolFor(String bareJid) {
    return _encryptionManager?.protocolFor(_bareJid(bareJid)) ??
        EncryptionProtocol.none;
  }

  /// Selects [protocol] as the end-to-end-encryption protocol to use for
  /// the 1:1 conversation with [bareJid], persisting the choice. See
  /// `lib/widgets/encryption_selector.dart` for the UI entry point.
  Future<void> setEncryptionProtocolFor(
    String bareJid,
    EncryptionProtocol protocol,
  ) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return;
    }
    await manager.setProtocolFor(_bareJid(bareJid), protocol);
  }

  /// Aggregate trust state for the 1:1 conversation with [bareJid]'s
  /// currently selected encryption protocol (e.g. for a chat-header trust
  /// indicator), or `null` when encryption is off for that conversation.
  Future<TrustState?> encryptionTrustSummaryFor(String bareJid) async {
    return _encryptionManager?.trustSummaryFor(_bareJid(bareJid));
  }

  /// Best-effort, purely local guess at whether [bareJid]'s client
  /// supports [protocol], based only on cached device-list/key-fingerprint
  /// data -- see `EncryptionManager.isProtocolLikelySupported`. Used by
  /// [EncryptionSelector] to grey out (but still allow selecting) a
  /// protocol option for which we have no evidence of remote support.
  /// Defaults to `true` (i.e. not greyed out) before a connection/
  /// [EncryptionManager] has been set up.
  bool isEncryptionProtocolLikelySupported(
    String bareJid,
    EncryptionProtocol protocol,
  ) {
    return _encryptionManager?.isProtocolLikelySupported(
          _bareJid(bareJid),
          protocol,
        ) ??
        true;
  }

  /// The global default encryption policy (never / if-supported / always),
  /// applied to conversations with no explicit per-contact protocol choice.
  /// Defaults to [EncryptionDefaultPolicy.never] before a connection has
  /// been established.
  EncryptionDefaultPolicy get encryptionDefaultPolicy {
    return _encryptionManager?.defaultPolicy ?? EncryptionDefaultPolicy.never;
  }

  /// Sets the global default encryption policy, persisting it and syncing
  /// it to other devices via a private PEP node. See
  /// `lib/encryption/encryption_manager.dart`.
  Future<void> setEncryptionDefaultPolicy(
    EncryptionDefaultPolicy policy,
  ) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return;
    }
    await manager.setDefaultPolicy(policy);
    notifyListeners();
  }

  /// Whether [protocol] is currently enabled as a cryptosystem. A disabled
  /// cryptosystem must be hidden from menus/screens (e.g.
  /// [EncryptionSelector]/`FingerprintVerificationScreen`) and is never
  /// auto-selected by [encryptionDefaultPolicy]. Defaults to `true` before
  /// a connection has been established.
  bool isEncryptionProtocolEnabled(EncryptionProtocol protocol) {
    return _encryptionManager?.isProtocolEnabled(protocol) ?? true;
  }

  /// Enables/disables [protocol] as a cryptosystem, persisting the choice
  /// and syncing it to other devices via a private PEP node.
  Future<void> setEncryptionProtocolEnabled(
    EncryptionProtocol protocol,
    bool enabled,
  ) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return;
    }
    await manager.setProtocolEnabled(protocol, enabled);
    notifyListeners();
  }

  /// Every known OMEMO2 device (and its fingerprint/trust state) of
  /// [bareJid]. See `lib/widgets/fingerprint_verification_screen.dart`.
  Future<List<Omemo2DeviceFingerprint>> omemo2FingerprintsFor(
    String bareJid,
  ) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return const [];
    }
    return manager.omemo2FingerprintsFor(_bareJid(bareJid));
  }

  /// Our own OMEMO2 device's fingerprint, for display as a QR code in the
  /// fingerprint verification screen. Returns `null` before a connection
  /// has been established.
  Future<String?> omemo2OwnFingerprint() async {
    return _encryptionManager?.omemo2OwnFingerprint();
  }

  /// Our own OMEMO2 device id, paired with [omemo2OwnFingerprint] to build
  /// a proper `xmpp:<jid>?omemo-sid-<id>=<fingerprint>` QR code that real
  /// clients (e.g. Conversations) can actually scan. Returns `null` before
  /// a connection has been established.
  Future<int?> omemo2OwnDeviceId() async {
    return _encryptionManager?.omemo2OwnDeviceId();
  }

  /// Marks [deviceId] of [bareJid] as [state] (e.g. [TrustState.verified]
  /// after the user confirms a fingerprint match).
  Future<void> setOmemo2DeviceTrust(
    String bareJid,
    int deviceId,
    TrustState state,
  ) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return;
    }
    await manager.setOmemo2DeviceTrust(_bareJid(bareJid), deviceId, state);
    notifyListeners();
  }

  /// Wipes the locally cached OMEMO2 device list/bundles for [bareJid]
  /// and re-fetches both live from PEP (the fingerprint verification
  /// screen's "Refresh devices" action). Returns `false` if the live PEP
  /// fetch failed (e.g. offline), in which case nothing was touched.
  Future<bool> refreshOmemo2DevicesFor(String bareJid) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return false;
    }
    final refreshed = await manager.refreshOmemo2Devices(_bareJid(bareJid));
    notifyListeners();
    return refreshed;
  }

  /// Every known legacy-OMEMO (XEP-0384 v0.3.0,
  /// `eu.siacs.conversations.axolotl`) device (and its fingerprint/trust
  /// state) of [bareJid]. This is a *different* identity key from OMEMO2's
  /// -- a contact speaking only legacy OMEMO (e.g. Conversations, Gajim,
  /// Dino) must be verified against this fingerprint, not
  /// [omemo2FingerprintsFor]'s. See
  /// `lib/widgets/fingerprint_verification_screen.dart`.
  Future<List<Omemo2DeviceFingerprint>> legacyOmemoFingerprintsFor(
    String bareJid,
  ) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return const [];
    }
    return manager.legacyOmemoFingerprintsFor(_bareJid(bareJid));
  }

  /// Our own legacy-OMEMO device's fingerprint, for display as a QR code
  /// in the fingerprint verification screen. Distinct from
  /// [omemo2OwnFingerprint]. Returns `null` before a connection has been
  /// established.
  Future<String?> legacyOmemoOwnFingerprint() async {
    return _encryptionManager?.legacyOmemoOwnFingerprint();
  }

  /// Our own legacy-OMEMO device id, paired with
  /// [legacyOmemoOwnFingerprint] to build a proper
  /// `xmpp:<jid>?omemo-sid-<id>=<fingerprint>` QR code. Returns `null`
  /// before a connection has been established.
  Future<int?> legacyOmemoOwnDeviceId() async {
    return _encryptionManager?.legacyOmemoOwnDeviceId();
  }

  /// Marks [deviceId] of [bareJid] as [state] via the legacy-OMEMO backend
  /// (e.g. [TrustState.verified] after the user confirms a fingerprint
  /// match).
  Future<void> setLegacyOmemoDeviceTrust(
    String bareJid,
    int deviceId,
    TrustState state,
  ) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return;
    }
    await manager.setLegacyOmemoDeviceTrust(_bareJid(bareJid), deviceId, state);
    notifyListeners();
  }

  /// Wipes the locally cached legacy-OMEMO device list/bundles for
  /// [bareJid] and re-fetches both live from PEP (the fingerprint
  /// verification screen's "Refresh devices" action). Returns `false` if
  /// the live PEP fetch failed (e.g. offline), in which case nothing was
  /// touched.
  Future<bool> refreshLegacyOmemoDevicesFor(String bareJid) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return false;
    }
    final refreshed = await manager.refreshLegacyOmemoDevices(
      _bareJid(bareJid),
    );
    notifyListeners();
    return refreshed;
  }

  /// Completely resets all locally-held OMEMO2 state for [bareJid] (every
  /// session, cached bundle, trust decision, and the device list itself)
  /// -- the fingerprint verification screen's "Reset OMEMO state" action,
  /// for when a contact's OMEMO state is permanently stuck/corrupted and
  /// [refreshOmemo2DevicesFor] alone doesn't fix it. See
  /// `Omemo2Backend.resetDeviceState` for details.
  Future<void> resetOmemo2DeviceStateFor(String bareJid) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return;
    }
    await manager.resetOmemo2DeviceState(_bareJid(bareJid));
    notifyListeners();
  }

  /// Completely resets all locally-held legacy-OMEMO state for [bareJid].
  /// See [resetOmemo2DeviceStateFor]/`OmemoBackend.resetDeviceState` for
  /// details.
  Future<void> resetLegacyOmemoDeviceStateFor(String bareJid) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return;
    }
    await manager.resetLegacyOmemoDeviceState(_bareJid(bareJid));
    notifyListeners();
  }

  /// Every known OX key fingerprint (and its trust state) of [bareJid].
  /// See `lib/widgets/fingerprint_verification_screen.dart`.
  Future<List<OxKeyFingerprint>> oxFingerprintsFor(String bareJid) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return const [];
    }
    return manager.oxFingerprintsFor(_bareJid(bareJid));
  }

  /// Our own OX key's fingerprint, for display in the fingerprint
  /// verification screen. Returns `null` before a connection has been
  /// established.
  Future<String?> oxOwnFingerprint() async {
    return _encryptionManager?.oxOwnFingerprint();
  }

  /// Marks [fingerprint] of [bareJid] as [state] (e.g. [TrustState.verified]
  /// after the user confirms an OX fingerprint match).
  Future<void> setOxKeyTrust(
    String bareJid,
    String fingerprint,
    TrustState state,
  ) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return;
    }
    await manager.setOxKeyTrust(_bareJid(bareJid), fingerprint, state);
    notifyListeners();
  }

  /// Exports our own OMEMO2 long-term identity key as a PEM-style block
  /// (see `Omemo2Backend.exportIdentityKey`), for the user to copy
  /// somewhere safe (e.g. a password manager). Returns `null` before a
  /// connection has been established.
  Future<String?> exportOmemo2IdentityKey() async {
    return _encryptionManager?.exportOmemo2IdentityKey();
  }

  /// Exports our own legacy-OMEMO long-term identity key as a PEM-style
  /// block (see `OmemoBackend.exportIdentityKey`), for the user to copy
  /// somewhere safe (e.g. a password manager). Returns `null` before a
  /// connection has been established.
  Future<String?> exportLegacyOmemoIdentityKey() async {
    return _encryptionManager?.exportLegacyOmemoIdentityKey();
  }

  /// Restores our own OMEMO2 identity from a previously exported identity
  /// key [pem] (see [exportOmemo2IdentityKey]), so it keeps the same
  /// fingerprint it had before. Throws a [FormatException] if [pem] isn't
  /// a valid OMEMO2 identity key export. No-op before a connection has
  /// been established.
  Future<void> importOmemo2IdentityKey(String pem) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return;
    }
    await manager.importOmemo2IdentityKey(pem);
    notifyListeners();
  }

  /// Restores our own legacy-OMEMO identity from a previously exported
  /// identity key [pem] (see [exportLegacyOmemoIdentityKey]). Mirrors
  /// [importOmemo2IdentityKey].
  Future<void> importLegacyOmemoIdentityKey(String pem) async {
    final manager = _encryptionManager;
    if (manager == null) {
      return;
    }
    await manager.importLegacyOmemoIdentityKey(pem);
    notifyListeners();
  }

  void _setupPep() {
    final connection = _connection;
    final storage = _storage;
    if (connection == null || storage == null || _currentUserBareJid == null) {
      return;
    }
    _encryptionManager = EncryptionManager(
      connection: connection,
      storage: storage,
      selfBareJid: _currentUserBareJid!,
      onUpdate: () => notifyListeners(),
    );
    // Publish our own OMEMO2/legacy-OMEMO device list and key bundle to
    // PEP as soon as we connect, instead of waiting for the user to
    // explicitly turn on encryption or send/receive an encrypted message
    // in some conversation. Without this, a user who never did either of
    // those from this device/account would have their device list/bundle
    // permanently unpublished, making them invisible to contacts trying
    // to establish an OMEMO session with them (even though we ourselves
    // can happily read contacts' device lists, since that's a plain IQ
    // fetch that doesn't require our own backend to exist).
    _encryptionManager?.publishAllIdentities();
    // Pick up any global default-policy/cryptosystem-enable changes and
    // per-contact protocol choices made from another device. See
    // `EncryptionSettingsPep`.
    _encryptionManager?.requestSettingsSync();
    _pepManager = PepManager(
      connection: connection,
      storage: storage,
      selfBareJid: _currentUserBareJid!,
      onUpdate: () {
        _handlePepAvatarUpdate();
        notifyListeners();
      },
      allowAvatarFetch: () => !_lowBandwidthMode,
    );
    _pepCapsManager = PepCapsManager(
      connection: connection,
      pepManager: _pepManager!,
      // R5: persist the XEP-0115 caps cache across restarts so MUC
      // presence storms don't trigger a `disco#info` fan-out for caps
      // we already verified in a previous session.
      storage: storage,
    );
    _requestRecentReactionEmojis();
    _pepManager?.requestMetadataIfMissing(_currentUserBareJid!);
    for (final contact in _contacts) {
      _pepManager?.requestMetadataIfMissing(contact.jid);
    }
    _pepSubscription?.cancel();
    _pepSubscription = connection.inStanzasStream.listen((stanza) {
      if (stanza == null) {
        return;
      }
      _handleDisplayedSyncStanza(stanza);
      _handleRecentReactionsStanza(stanza);
      _handlePepNodeConfigurationStanza(stanza);
      _handleLocationStanza(stanza);
      _pepManager?.handleStanza(stanza);
      _pepCapsManager?.handleStanza(stanza);
      _bookmarksManager?.handleStanza(stanza);
      _encryptionManager?.handleStanza(stanza);
      if (stanza is PresenceStanza) {
        _handleVcardPresenceUpdate(stanza);
      }
    });
  }

  void _setupBookmarks() {
    final connection = _connection;
    if (connection == null || _currentUserBareJid == null) {
      return;
    }
    _bookmarksManager = BookmarksManager(
      connection: connection,
      selfBareJid: _currentUserBareJid!,
      onUpdate: (bookmarks) {
        if (_bookmarksSpan != null) {
          _finishSpan(_bookmarksSpan);
          _bookmarksSpan = null;
        }
        _bookmarks
          ..clear()
          ..addAll(bookmarks);
        _bookmarkPersistor?.call(List.unmodifiable(_bookmarks));
        _autojoinRooms();
        notifyListeners();
      },
    );
    _bookmarksManager?.seedBookmarks(_bookmarks);
    _bookmarksSpan = _startSpan(_connectTransaction, 'xmpp.bookmarks.fetch');
    _bookmarksManager?.requestBookmarks();
  }

  /// Send the bootstrap `urn:xmpp:mds:displayed:0` PubSub items GET.
  ///
  /// R1.1: Skip the IQ entirely when `_displayedStanzaIdByChat` was
  /// successfully restored from disk on startup. PEP +notify pushes (which
  /// we already handle in `_handleDisplayedSyncEvent`) keep the cache live
  /// after that, so the bootstrap fetch is only needed on a true cold
  /// start — i.e. when the in-memory map is still empty.
  ///
  /// We also expose [force] for tests and for hypothetical callers that
  /// want to refresh the entire MDS state regardless of the local cache.
  void _setupDisplayedSync({bool force = false}) {
    final connection = _connection;
    if (connection == null || _currentUserBareJid == null) {
      return;
    }
    if (!shouldFetchDisplayedSyncBootstrap(
      hasCachedDisplayedSync: _displayedStanzaIdByChat.isNotEmpty,
      force: force,
    )) {
      // Cache was seeded from disk; rely on +notify for live updates.
      return;
    }
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.GET);
    iqStanza.toJid = Jid.fromFullJid(_currentUserBareJid!);
    final pubsub = XmppElement()..name = 'pubsub';
    pubsub.addAttribute(
      XmppAttribute('xmlns', 'http://jabber.org/protocol/pubsub'),
    );
    final items = XmppElement()..name = 'items';
    items.addAttribute(XmppAttribute('node', 'urn:xmpp:mds:displayed:0'));
    pubsub.addChild(items);
    iqStanza.addChild(pubsub);
    connection.writeStanza(iqStanza);
  }

  void _requestRecentReactionEmojis() {
    final connection = _connection;
    final selfBareJid = _currentUserBareJid;
    if (connection == null || selfBareJid == null || selfBareJid.isEmpty) {
      return;
    }
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.GET);
    iqStanza.toJid = Jid.fromFullJid(selfBareJid);
    final pubsub = XmppElement()..name = 'pubsub';
    pubsub.addAttribute(
      XmppAttribute('xmlns', 'http://jabber.org/protocol/pubsub'),
    );
    final items = XmppElement()..name = 'items';
    items.addAttribute(XmppAttribute('node', _recentReactionsNode));
    items.addAttribute(XmppAttribute('max_items', '1'));
    pubsub.addChild(items);
    iqStanza.addChild(pubsub);
    _pendingRecentReactionRequests.add(id);
    connection.writeStanza(iqStanza);
  }

  void _publishRecentReactionEmojis() {
    final selfBareJid = _currentUserBareJid;
    if (_connection == null || selfBareJid == null || selfBareJid.isEmpty) {
      return;
    }
    // Capture the current emoji list before going async so we publish a
    // consistent snapshot even if the list is mutated before the retry.
    final emojis = List<String>.unmodifiable(_recentReactionEmojis);

    IqStanza buildPublishIq() {
      final recent = XmppElement()..name = 'recent';
      recent.addAttribute(XmppAttribute('xmlns', _recentReactionsNode));
      for (final emoji in emojis) {
        final element = XmppElement()..name = 'emoji';
        element.textValue = emoji;
        recent.addChild(element);
      }
      return buildPrivatePepPublishIq(
        node: _recentReactionsNode,
        itemId: 'recent',
        payload: recent,
        selfBareJid: selfBareJid,
        serverSupportsConfigNodeMax: _serverSupportsConfigNodeMax(),
        supportedConfigFields: _pepNodeConfigFields[_recentReactionsNode],
      );
    }

    unawaited(
      _doPrivatePepPublish(
        publishIqBuilder: buildPublishIq,
        node: _recentReactionsNode,
        selfBareJid: selfBareJid,
      ),
    );
  }

  void _handleRecentReactionsStanza(AbstractStanza stanza) {
    if (stanza is MessageStanza) {
      _handleRecentReactionsEvent(stanza);
      return;
    }
    if (stanza is IqStanza) {
      _handleRecentReactionsResult(stanza);
    }
  }

  /// Handles a PEP `#configuration` event (XEP-0060 §4.3), which a server
  /// pushes when a node's configuration changes (or, for some servers, on
  /// initial subscription). The event's `<x xmlns='jabber:x:data'>` form
  /// lists every `pubsub#*` field the node actually supports, which we cache
  /// in [_pepNodeConfigFields] so future publishes/reconfigures to that node
  /// can omit fields the node doesn't expose (see
  /// [pubsubSendLastPublishedItemField]) instead of looping forever on
  /// `precondition-not-met`.
  void _handlePepNodeConfigurationStanza(AbstractStanza stanza) {
    if (stanza is! MessageStanza) {
      return;
    }
    final event = stanza.children.firstWhere(
      (child) =>
          child.name == 'event' &&
          child.getAttribute('xmlns')?.value ==
              'http://jabber.org/protocol/pubsub#event',
      orElse: () => XmppElement(),
    );
    if (event.name != 'event') {
      return;
    }
    final configuration = event.getChild('configuration');
    if (configuration == null) {
      return;
    }
    final node = configuration.getAttribute('node')?.value;
    if (node == null || node.isEmpty) {
      return;
    }
    final configForm = configuration.getChild('x');
    if (configForm == null) {
      return;
    }
    final fields = extractNodeConfigFieldVars(configForm);
    if (fields.isEmpty) {
      return;
    }
    _pepNodeConfigFields[node] = fields;
  }

  void _handleRecentReactionsEvent(MessageStanza stanza) {
    final event = stanza.children.firstWhere(
      (child) =>
          child.name == 'event' &&
          child.getAttribute('xmlns')?.value ==
              'http://jabber.org/protocol/pubsub#event',
      orElse: () => XmppElement(),
    );
    if (event.name != 'event') {
      return;
    }
    final items = event.getChild('items');
    if (items == null ||
        items.getAttribute('node')?.value != _recentReactionsNode) {
      return;
    }
    _applyRecentReactionsItems(items);
  }

  void _handleRecentReactionsResult(IqStanza stanza) {
    final id = stanza.id;
    if (id == null || !_pendingRecentReactionRequests.remove(id)) {
      return;
    }
    if (stanza.type != IqStanzaType.RESULT) {
      return;
    }
    final pubsub = stanza.getChild('pubsub');
    if (pubsub == null ||
        pubsub.getAttribute('xmlns')?.value !=
            'http://jabber.org/protocol/pubsub') {
      return;
    }
    final items = pubsub.getChild('items');
    if (items == null ||
        items.getAttribute('node')?.value != _recentReactionsNode) {
      return;
    }
    _applyRecentReactionsItems(items);
  }

  void _applyRecentReactionsItems(XmppElement items) {
    for (final item in items.children.where((child) => child.name == 'item')) {
      final payload = item.children.firstWhere(
        (child) =>
            child.name == 'recent' &&
            child.getAttribute('xmlns')?.value == _recentReactionsNode,
        orElse: () => XmppElement(),
      );
      if (payload.name != 'recent') {
        continue;
      }
      final next = <String>[];
      for (final emojiNode in payload.children.where(
        (child) => child.name == 'emoji',
      )) {
        final emoji = emojiNode.textValue?.trim() ?? '';
        if (!_isLikelyEmoji(emoji) || next.contains(emoji)) {
          continue;
        }
        next.add(emoji);
        if (next.length == _maxRecentReactionEmojis) {
          break;
        }
      }
      if (_listEquals(next, _recentReactionEmojis)) {
        return;
      }
      _recentReactionEmojis
        ..clear()
        ..addAll(next);
      notifyListeners();
      return;
    }
  }

  void _handlePepAvatarUpdate() {
    final selfBareJid = _currentUserBareJid;
    if (selfBareJid == null) {
      return;
    }
    final hash = _pepManager?.avatarHashFor(selfBareJid) ?? '';
    if (hash == _lastSelfAvatarHash) {
      return;
    }
    _lastSelfAvatarHash = hash;
    if (_pepVcardConversionSupported) {
      _sendDirectedPresenceToJoinedRooms();
    }
  }

  void _handleDisplayedSyncStanza(AbstractStanza stanza) {
    if (stanza is MessageStanza) {
      _handleDisplayedSyncEvent(stanza);
      return;
    }
    if (stanza is IqStanza) {
      _handleDisplayedSyncResult(stanza);
    }
  }

  void _handleDisplayedSyncEvent(MessageStanza stanza) {
    final event = stanza.children.firstWhere(
      (child) =>
          child.name == 'event' &&
          child.getAttribute('xmlns')?.value ==
              'http://jabber.org/protocol/pubsub#event',
      orElse: () => XmppElement(),
    );
    if (event.name != 'event') {
      return;
    }
    final items = event.getChild('items');
    if (items == null ||
        items.getAttribute('node')?.value != 'urn:xmpp:mds:displayed:0') {
      return;
    }
    // Log the delay stamp if present — a delayed MDS event means the server
    // is replaying an old PEP notification from a previous session. The delay
    // stamp is the time the marker was originally published, which is a useful
    // fallback cutoff when the referenced stanzaId has been evicted from cache.
    final delay = stanza.children
        .where(
          (c) =>
              c.name == 'delay' &&
              c.getAttribute('xmlns')?.value == 'urn:xmpp:delay',
        )
        .firstOrNull;
    final delayStamp = delay?.getAttribute('stamp')?.value;
    debugPrint(
      'DisplayedSync[event]: from=${stanza.fromJid} '
      'itemCount=${items.children.where((c) => c.name == "item").length} '
      'delayStamp=$delayStamp '
      '(${delayStamp != null ? "REPLAYED offline event" : "live event"})',
    );
    _applyDisplayedSyncItems(items);
  }

  void _handleDisplayedSyncResult(IqStanza stanza) {
    if (stanza.type != IqStanzaType.RESULT) {
      return;
    }
    final pubsub = stanza.getChild('pubsub');
    if (pubsub == null ||
        pubsub.getAttribute('xmlns')?.value !=
            'http://jabber.org/protocol/pubsub') {
      return;
    }
    final items = pubsub.getChild('items');
    if (items == null ||
        items.getAttribute('node')?.value != 'urn:xmpp:mds:displayed:0') {
      return;
    }
    _applyDisplayedSyncItems(items);
  }

  void _applyDisplayedSyncItems(XmppElement items) {
    var updated = false;
    for (final item in items.children.where((child) => child.name == 'item')) {
      final id = item.getAttribute('id')?.value?.trim() ?? '';
      if (id.isEmpty) {
        continue;
      }
      final payload = item.getChild('displayed');
      if (payload == null ||
          payload.getAttribute('xmlns')?.value != 'urn:xmpp:mds:displayed:0') {
        continue;
      }
      final stanzaIdElement = payload.getChild('stanza-id');
      final stanzaId = stanzaIdElement?.getAttribute('id')?.value?.trim() ?? '';
      if (stanzaId.isEmpty) {
        continue;
      }
      final existingStanzaId = _displayedStanzaIdByChat[id];
      debugPrint(
        'DisplayedSync[apply]: id=$id incomingStanzaId=$stanzaId '
        'existingStanzaId=$existingStanzaId '
        'existingDisplayedAt=${_displayedAtByChat[id]} '
        '${existingStanzaId == stanzaId ? "SKIP (same)" : "APPLY (changed)"}',
      );
      if (existingStanzaId == stanzaId) {
        continue;
      }
      _displayedStanzaIdByChat[id] = stanzaId;
      if (_applyDisplayedStateForChat(id)) {
        updated = true;
      }
    }
    if (updated) {
      _storage?.storeDisplayedSync(
        Map<String, String>.from(_displayedStanzaIdByChat),
      );
      _storage?.storeDisplayedSyncTimestamps(
        Map<String, DateTime>.from(_displayedAtByChat),
      );
      notifyListeners();
    }
  }

  bool _applyDisplayedStateForChat(String bareJid) {
    final normalized = _bareJid(bareJid);
    final stanzaId = _displayedStanzaIdByChat[normalized];
    if (stanzaId == null || stanzaId.isEmpty) {
      return false;
    }
    final list = isBookmark(normalized)
        ? _roomMessages[normalized]
        : _messages[normalized];
    if (list == null || list.isEmpty) {
      // R1.3: persist the pending marker so we can resolve it later.
      _markDisplayedSyncPending(normalized, stanzaId);
      return false;
    }
    ChatMessage? matched;
    for (final message in list) {
      // R1.3: the MDS marker's stanza-id is assigned `by` the archiving
      // entity (the room, for MUCs). Some MUC services don't duplicate
      // that id into a <stanza-id> child on every archived message — it's
      // only guaranteed to equal the message's MAM archive id (XEP-0313)
      // — so match against either field rather than stanzaId alone.
      if (message.stanzaId == stanzaId || message.mamId == stanzaId) {
        matched = message;
      }
    }
    if (matched == null) {
      final knownStanzaIds = list
          .map((message) => message.stanzaId ?? message.mamId)
          .where((id) => id != null && id.isNotEmpty)
          .cast<String>()
          .take(5)
          .toList(growable: false);
      Log.w(
        'XmppService',
        'Displayed sync miss for chat=$normalized stanzaId=$stanzaId '
            'messages=${list.length} knownStanzaIds=$knownStanzaIds',
      );
      // R1.3: persist the (chat, stanzaId) pair. We will retry resolution
      // every time a new message is appended (live or via MAM) for this
      // chat — see `_resolveDisplayedSyncPending`.
      final fallbackTs = _displayedAtByChat[normalized];
      debugPrint(
        'DisplayedSync[miss]: chat=$normalized stanzaId=$stanzaId '
        'messages=${list.length} fallbackTimestamp=$fallbackTs '
        '(${fallbackTs == null ? "NO FALLBACK — will treat all messages as unseen" : "fallback present — unread cutoff preserved"})',
      );
      _markDisplayedSyncPending(normalized, stanzaId);
      return false;
    }
    final existing = _displayedAtByChat[normalized];
    if (existing != null && !matched.timestamp.isAfter(existing)) {
      // Even if we don't update the timestamp, we *did* successfully match
      // the marker — so clear the pending entry.
      _clearDisplayedSyncPending(normalized);
      return false;
    }
    _displayedAtByChat[normalized] = matched.timestamp;
    final isRoom =
        _roomMessages.containsKey(normalized) || isBookmark(normalized);
    _markMamCatchUpCompleted(normalized, isRoom: isRoom);
    _clearDisplayedSyncPending(normalized);
    return true;
  }

  /// R1.3: record an unresolved (chat, stanza-id) pair and persist it so
  /// the next session (or the next MAM page in this session) can resolve
  /// it as messages arrive.
  void _markDisplayedSyncPending(String bareJid, String stanzaId) {
    if (bareJid.isEmpty || stanzaId.isEmpty) {
      return;
    }
    if (_displayedSyncPending[bareJid] == stanzaId) {
      return;
    }
    _displayedSyncPending[bareJid] = stanzaId;
    _storage?.storeDisplayedSyncPending(
      Map<String, String>.from(_displayedSyncPending),
    );
  }

  /// R1.3: clear a resolved pending marker and persist the smaller map.
  void _clearDisplayedSyncPending(String bareJid) {
    if (!_displayedSyncPending.containsKey(bareJid)) {
      return;
    }
    _displayedSyncPending.remove(bareJid);
    _storage?.storeDisplayedSyncPending(
      Map<String, String>.from(_displayedSyncPending),
    );
  }

  /// R1.3: called from the message-append code paths whenever we add a
  /// message with a known [stanzaId] to [bareJid]'s list. If the stanza-id
  /// matches the chat's pending displayed-sync marker, kick the marker
  /// resolution path. Cheap O(1) lookup; safe to call unconditionally.
  void _resolveDisplayedSyncPending(
    String bareJid,
    String? stanzaId, [
    String? mamId,
  ]) {
    final normalized = _bareJid(bareJid);
    final pending = _displayedSyncPending[normalized];
    if (pending == null) {
      return;
    }
    // R1.3: the pending marker may reference either the message's
    // <stanza-id> or its MAM archive id — see `_applyDisplayedStateForChat`.
    final hasStanzaMatch =
        stanzaId != null && stanzaId.isNotEmpty && pending == stanzaId;
    final hasMamMatch = mamId != null && mamId.isNotEmpty && pending == mamId;
    if (!hasStanzaMatch && !hasMamMatch) {
      return;
    }
    // Re-run the matcher; on success it clears the pending entry, sets the
    // displayed timestamp, and marks MAM catch-up complete for this chat.
    if (_applyDisplayedStateForChat(normalized)) {
      _storage?.storeDisplayedSync(
        Map<String, String>.from(_displayedStanzaIdByChat),
      );
      _storage?.storeDisplayedSyncTimestamps(
        Map<String, DateTime>.from(_displayedAtByChat),
      );
      notifyListeners();
    }
  }

  void _setupPrivacyLists() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    _privacyListsManager = PrivacyListsManager.getInstance(connection);
    _refreshBlockList();
  }

  void _setupBlocking() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    if (_blockingSupported) {
      _registerBlockingHandler(connection);
      _refreshBlockingList();
      return;
    }
    _setupPrivacyLists();
  }

  void _registerBlockingHandler(Connection connection) {
    if (_blockingHandlerRegistered) {
      return;
    }
    _blockingHandlerRegistered = true;
    final router = IqRouter.getInstance(connection);
    router.registerNamespaceHandler(blockingNamespace, _handleBlockingIq);
  }

  Future<IqStanza?> _handleBlockingIq(IqStanza request) async {
    if (request.type != IqStanzaType.GET && request.type != IqStanzaType.SET) {
      return null;
    }
    final response = IqStanza(request.id, IqStanzaType.RESULT);
    if (request.type == IqStanzaType.GET) {
      final blocklist = XmppElement()..name = 'blocklist';
      blocklist.addAttribute(XmppAttribute('xmlns', blockingNamespace));
      for (final jid in _blockedJids) {
        final item = XmppElement()..name = 'item';
        item.addAttribute(XmppAttribute('jid', jid));
        blocklist.addChild(item);
      }
      response.addChild(blocklist);
      return response;
    }
    final update = parseBlockingUpdate(request);
    if (update == null) {
      return response;
    }
    if (update.isBlock) {
      _blockedJids.addAll(update.items);
    } else {
      if (update.items.isEmpty) {
        _blockedJids.clear();
      } else {
        _blockedJids.removeAll(update.items);
      }
    }
    notifyListeners();
    return response;
  }

  Future<void> _refreshBlockingList() async {
    final list = await _requestBlocklist();
    if (list == null) {
      return;
    }
    _blockedJids
      ..clear()
      ..addAll(list);
    notifyListeners();
  }

  Future<List<String>?> _requestBlocklist() async {
    final connection = _connection;
    if (connection == null) {
      return null;
    }
    final id = AbstractStanza.getRandomId();
    final iq = IqStanza(id, IqStanzaType.GET);
    iq.toJid = Jid.fromFullJid(connection.serverName.userAtDomain);
    final blocklist = XmppElement()..name = 'blocklist';
    blocklist.addAttribute(XmppAttribute('xmlns', blockingNamespace));
    iq.addChild(blocklist);
    final result = await _sendIqAndAwait(iq);
    if (result == null) {
      return null;
    }
    return parseBlocklistIq(result);
  }

  Future<bool> _sendBlock(String bareJid) async {
    final connection = _connection;
    if (connection == null) {
      return false;
    }
    final id = AbstractStanza.getRandomId();
    final iq = IqStanza(id, IqStanzaType.SET);
    iq.toJid = Jid.fromFullJid(connection.serverName.userAtDomain);
    final block = XmppElement()..name = 'block';
    block.addAttribute(XmppAttribute('xmlns', blockingNamespace));
    final item = XmppElement()..name = 'item';
    item.addAttribute(XmppAttribute('jid', bareJid));
    block.addChild(item);
    iq.addChild(block);
    final result = await _sendIqAndAwait(iq);
    return result?.type == IqStanzaType.RESULT;
  }

  Future<bool> _sendUnblock(String bareJid) async {
    final connection = _connection;
    if (connection == null) {
      return false;
    }
    final id = AbstractStanza.getRandomId();
    final iq = IqStanza(id, IqStanzaType.SET);
    iq.toJid = Jid.fromFullJid(connection.serverName.userAtDomain);
    final unblock = XmppElement()..name = 'unblock';
    unblock.addAttribute(XmppAttribute('xmlns', blockingNamespace));
    final item = XmppElement()..name = 'item';
    item.addAttribute(XmppAttribute('jid', bareJid));
    unblock.addChild(item);
    iq.addChild(unblock);
    final result = await _sendIqAndAwait(iq);
    return result?.type == IqStanzaType.RESULT;
  }

  Future<void> _refreshBlockList() async {
    final manager = _privacyListsManager;
    if (manager == null || !manager.isPrivacyListsSupported()) {
      return;
    }
    try {
      final lists = await manager.getAllLists();
      if (lists.allPrivacyLists?.contains(_blockListName) != true) {
        return;
      }
      final items = await manager.getListByName(_blockListName);
      _blockedJids
        ..clear()
        ..addAll(
          items
              .where(
                (item) =>
                    item.type == PrivacyType.JID &&
                    item.action == PrivacyAction.DENY,
              )
              .map((item) => item.value ?? '')
              .where((jid) => jid.isNotEmpty),
        );
      notifyListeners();
    } catch (_) {
      // Ignore privacy list failures.
    }
  }

  Future<bool> _applyBlockList() async {
    final manager = _privacyListsManager;
    if (manager == null || !manager.isPrivacyListsSupported()) {
      return false;
    }
    try {
      final items = <PrivacyListItem>[];
      var order = 1;
      for (final jid in _blockedJids) {
        items.add(
          PrivacyListItem(
            type: PrivacyType.JID,
            value: jid,
            action: PrivacyAction.DENY,
            order: order++,
            controlStanzas: const [
              PrivacyControlStanza.MESSAGE,
              PrivacyControlStanza.IQ,
              PrivacyControlStanza.PRESENCE_IN,
              PrivacyControlStanza.PRESENCE_OUT,
            ],
          ),
        );
      }
      final list = PrivacyList(_blockListName, items);
      await manager.createPrivacyList(list);
      await manager.setActiveList(_blockListName);
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    }
  }

  void _setupQuicStats() {
    _quicStatsTimer?.cancel();
    _quicRttHistory.clear();
    _quicLossHistory.clear();
    _quicSentHistory.clear();
    _quicOutstandingHistory.clear();
    _quicAcknowledgedHistory.clear();
    _quicAcknowledgedByWrite.clear();
    _quicNewlyAcknowledgedBytes = 0;
    _lastQuicLostPackets = BigInt.zero;
    _lastQuicSentPackets = BigInt.zero;
    _lastQuicReceivedDatagrams = BigInt.zero;
    _bandwidthUpHistory.clear();
    _bandwidthDownHistory.clear();
    _lastBandwidthBytesSent = BigInt.zero;
    _lastBandwidthBytesReceived = BigInt.zero;

    final socket = _connection?.socket;
    if (socket == null) return;

    // Start the QUIC PING timer. The interval is half the effective idle
    // timeout so we always send a PING well before the connection would be
    // dropped. The effective timeout is the minimum of:
    //   • the negotiated QUIC idle timeout (from the peer's transport params)
    //   • the XMPP stream idle timeout (XEP-0478 <idle-seconds>)
    // If neither is advertised we default to 5 minutes.
    if (socket is QuicCapableXmppSocket && socket.isQuic) {
      final defaultPingInterval = _keepaliveTuning.quicPingIntervalDefault;
      final minFloorMs =
          _keepaliveTuning.quicPingIntervalMinFloor.inMilliseconds;
      Duration pingInterval = defaultPingInterval;

      final quicIdleMs = socket.quicNegotiatedIdleTimeoutMs;
      final xmppIdleSec = _connection?.xmppIdleSeconds;

      // Convert both timeouts to milliseconds for comparison, taking the
      // minimum so we respect whichever limit is tighter.
      int? effectiveMs;
      if (quicIdleMs != null) {
        effectiveMs = quicIdleMs;
      }
      if (xmppIdleSec != null) {
        final xmppMs = xmppIdleSec * 1000;
        effectiveMs = effectiveMs != null
            ? effectiveMs.clamp(0, xmppMs)
            : xmppMs;
      }

      if (effectiveMs != null && effectiveMs > 0) {
        // Use half the effective timeout as the ping interval, clamped to
        // [KeepaliveTuning.quicPingIntervalMinFloor] to avoid excessive
        // traffic.
        final halfMs = (effectiveMs ~/ 2).clamp(minFloorMs, effectiveMs);
        pingInterval = Duration(milliseconds: halfMs);
      }

      final quicDesc = quicIdleMs != null
          ? '${(quicIdleMs / 1000).toStringAsFixed(1)}s'
          : 'infinite';
      final xmppDesc = xmppIdleSec != null ? '${xmppIdleSec}s' : 'none';
      Log.i(
        'XmppService',
        'QUIC PING timer: interval=${pingInterval.inSeconds}s '
            '(quic_idle=$quicDesc xmpp_idle=$xmppDesc)',
      );
      socket.startPingTimer(pingInterval);
    }

    _quicStatsTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      if (socket is QuicCapableXmppSocket && socket.isQuic) {
        try {
          await socket.pollQuicWriteTracking();
        } catch (_) {
          // Connection teardown can race a final statistics sample.
        }
        _quicOutstandingHistory.add(socket.quicOutstandingBytes);
        _quicAcknowledgedHistory.add(_quicNewlyAcknowledgedBytes);
        _quicNewlyAcknowledgedBytes = 0;
        if (_quicOutstandingHistory.length > _maxQuicHistory) {
          _quicOutstandingHistory.removeAt(0);
          _quicAcknowledgedHistory.removeAt(0);
        }
      }
      final stats = await socket.getQuicStats();
      _sampleBandwidth(socket: socket, stats: stats);
      if (stats == null) return;

      _quicRttHistory.add(stats.path.rttMillis.toInt());
      if (_quicRttHistory.length > _maxQuicHistory) {
        _quicRttHistory.removeAt(0);
      }

      final currentLoss = stats.path.lostPackets;
      final deltaLoss = currentLoss - _lastQuicLostPackets;
      _lastQuicLostPackets = currentLoss;
      _quicLossHistory.add(deltaLoss.toInt());
      final currentSent = stats.path.sentPackets;
      final deltaSent = currentSent - _lastQuicSentPackets;
      _lastQuicSentPackets = currentSent;
      _quicSentHistory.add(deltaSent.toInt());
      if (_quicLossHistory.length > _maxQuicHistory) {
        _quicLossHistory.removeAt(0);
        _quicSentHistory.removeAt(0);
      }

      final receivedDatagrams = stats.udpRx.datagrams;
      if (receivedDatagrams > _lastQuicReceivedDatagrams) {
        _livenessController?.observeProgress();
      }
      _lastQuicReceivedDatagrams = receivedDatagrams;
      final sent = deltaSent.toInt();
      final lost = deltaLoss.toInt();
      _livenessController?.updateMetrics(
        smoothedRtt: Duration(milliseconds: stats.path.rttMillis.toInt()),
        loss: sent <= 0 ? 0 : lost / sent,
      );
      _livenessController?.checkSilence();

      notifyListeners();
    });
  }

  /// Samples one second's worth of upload/download traffic into
  /// [_bandwidthUpHistory]/[_bandwidthDownHistory].
  ///
  /// On QUIC, bandwidth is derived from the cumulative UDP byte counters
  /// Quinn tracks ([QuicConnectionStats.udpTx]/[udpRx]). On TCP, WebSocket
  /// and WebTransport there is no equivalent connection-level counter, so
  /// bandwidth is estimated from cumulative bytes written to/read from the
  /// socket (see [XmppWebSocketIo.bytesSent]/[bytesReceived]).
  void _sampleBandwidth({
    required XmppWebSocket socket,
    required QuicConnectionStats? stats,
  }) {
    BigInt sentNow;
    BigInt receivedNow;
    if (stats != null) {
      sentNow = stats.udpTx.bytes;
      receivedNow = stats.udpRx.bytes;
    } else {
      sentNow = BigInt.from(socket.bytesSent);
      receivedNow = BigInt.from(socket.bytesReceived);
    }

    // The very first sample has no prior baseline to diff against; record
    // it as the baseline only, so the first displayed rate reflects actual
    // per-second traffic rather than a spike of bytes sent since connect.
    if (_lastBandwidthBytesSent == BigInt.zero &&
        _lastBandwidthBytesReceived == BigInt.zero) {
      _lastBandwidthBytesSent = sentNow;
      _lastBandwidthBytesReceived = receivedNow;
      return;
    }

    final deltaUp = sentNow - _lastBandwidthBytesSent;
    final deltaDown = receivedNow - _lastBandwidthBytesReceived;
    _lastBandwidthBytesSent = sentNow;
    _lastBandwidthBytesReceived = receivedNow;

    _bandwidthUpHistory.add(deltaUp < BigInt.zero ? 0 : deltaUp.toInt());
    _bandwidthDownHistory.add(deltaDown < BigInt.zero ? 0 : deltaDown.toInt());
    if (_bandwidthUpHistory.length > _maxQuicHistory) {
      _bandwidthUpHistory.removeAt(0);
      _bandwidthDownHistory.removeAt(0);
    }
  }

  void _setupKeepalive() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    _smNonzaSubscription?.cancel();
    _smNonzaSubscription = connection.inNonzasStream.listen((nonza) {
      final xmlns = nonza.getAttribute('xmlns')?.value;
      if (nonza.name == 'enabled' && xmlns == 'urn:xmpp:sm:3') {
        return;
      }
      if (nonza.name == 'error' &&
          xmlns == 'http://etherx.jabber.org/streams') {
        _handleStreamError(nonza);
      }
    });

    _pingSubscription?.cancel();
    _pingSubscription = connection.inStanzasStream.listen((stanza) {
      if (stanza is IqStanza) {
        final carbonsId = _carbonsRequestId;
        if (carbonsId != null && stanza.id == carbonsId) {
          _carbonsEnabled = stanza.type == IqStanzaType.RESULT;
          _carbonsRequestId = null;
          notifyListeners();
          return;
        }
        final selfPingRoom = _pendingMucSelfPings.remove(stanza.id);
        if (selfPingRoom != null) {
          final timer = _mucSelfPingTimeouts.remove(stanza.id);
          timer?.cancel();
          _handleMucSelfPingResponse(selfPingRoom, stanza);
          return;
        }
      }
    });
    _keepaliveStateSubscription?.cancel();
    _keepaliveStateSubscription = connection.keepaliveStateStream.listen((
      state,
    ) {
      _lastPingLatency = state.lastLatency;
      if (state.lastSuccessAt != null) {
        _lastPingAt = state.lastSuccessAt;
        _livenessController?.observeProgress(now: state.lastSuccessAt);
      }
      notifyListeners();
    });
    _keepaliveFailureSubscription?.cancel();
    _keepaliveFailureSubscription = connection.keepaliveFailureStream.listen((
      failure,
    ) {
      _lastPingLatency = null;
      _lastPingAt = failure.occurredAt;
      _livenessController?.reportProbeFailure(now: failure.occurredAt);
      notifyListeners();
    });
    connection.setKeepaliveBackgroundMode(_backgroundMode);
    _applyKeepaliveTuningToConnection(connection);
    // Only probe on non-QUIC connections. On QUIC the transport-level PING
    // timer handles keepalive; an XMPP-level probe here would use the 10 s
    // floor timeout (no prior latency baseline) and disconnect under
    // high-latency paths before the ping reply can arrive.
    if (!connection.isQuic) {
      connection.probeKeepalive(shortTimeout: false);
    }
    _requestCarbons();
  }

  void _setupLiveness(Connection connection) {
    _connectionHealth = ConnectionHealth.healthy;
    _livenessController = LivenessController(
      minimumDeadline: _keepaliveTuning.livenessMinimumDeadline,
      highLossDeadline: _keepaliveTuning.livenessHighLossDeadline,
      maximumDeadline: _backgroundMode
          ? _keepaliveTuning.livenessMaximumDeadlineBackground
          : _keepaliveTuning.livenessMaximumDeadlineForeground,
      failuresBeforeDead: _keepaliveTuning.livenessFailuresBeforeDead,
      onProbeRequested: () {
        final socket = connection.socket;
        if (socket is QuicCapableXmppSocket) {
          unawaited(socket.sendPingProbe());
        } else {
          connection.probeKeepalive(shortTimeout: false);
        }
      },
      onHealthChanged: (health) {
        if (!identical(_connection, connection)) return;
        _connectionHealth = health;
        if (health == ConnectionHealth.degraded) {
          _suspendBulkWork();
        } else if (health == ConnectionHealth.healthy) {
          _resumeBulkWork();
        } else if (health == ConnectionHealth.dead) {
          connection.requestReconnect(
            reason: ReconnectionReason.keepaliveTimeout,
            immediate: true,
          );
        }
        notifyListeners();
      },
    );
  }

  /// The keepalive/ping/reconnect/call timer tuning currently in effect.
  ///
  /// Defaults to [KeepaliveTuning.defaults] until [applyKeepaliveTuning] is
  /// called (typically once at startup with the persisted value from a
  /// control panel).
  KeepaliveTuning get keepaliveTuning => _keepaliveTuning;

  /// Updates every keepalive/ping/reconnect/call timer at once.
  ///
  /// This is the single entry point a settings control panel should call.
  /// It updates the local copies used by [XmppService] itself (MUC
  /// self-ping, CSI idle, connect retry, call timeouts) and, if a
  /// connection is currently active, pushes the Stream Management/ping and
  /// reconnection values down into it immediately.
  void applyKeepaliveTuning(KeepaliveTuning tuning) {
    _keepaliveTuning = tuning;
    final connection = _connection;
    if (connection != null) {
      _applyKeepaliveTuningToConnection(connection);
    }
    notifyListeners();
  }

  void _applyKeepaliveTuningToConnection(Connection connection) {
    connection.configureKeepalive(
      smAckIntervalForeground: _keepaliveTuning.smAckIntervalForeground,
      smAckIntervalBackground: _keepaliveTuning.smAckIntervalBackground,
      pingIntervalForeground: _keepaliveTuning.pingIntervalForeground,
      pingIntervalBackground: _keepaliveTuning.pingIntervalBackground,
      pendingAckRequestDelay: _keepaliveTuning.pendingAckRequestDelay,
      keepaliveMaxTimeout: _keepaliveTuning.keepaliveMaxTimeout,
    );
    connection.setReconnectPolicy(
      ReconnectionPolicy(
        baseDelay: _keepaliveTuning.reconnectBaseDelay,
        maxDelay: _keepaliveTuning.reconnectMaxDelay,
        jitterRatio: _keepaliveTuning.reconnectJitterRatio,
      ),
    );
    _applyLivenessTuningToController();
  }

  /// Pushes the foreground or background liveness profile (per
  /// [_backgroundMode]) into the active [_livenessController], if any.
  ///
  /// The minimum deadline stays tied to `smoothedRtt * 12` in both profiles;
  /// only the ceiling (and the failure threshold) differ, so the background
  /// profile can tolerate much longer silence windows without waking the
  /// radio, while the foreground profile stays responsive.
  void _applyLivenessTuningToController() {
    _livenessController?.updateTuning(
      minimumDeadline: _keepaliveTuning.livenessMinimumDeadline,
      highLossDeadline: _keepaliveTuning.livenessHighLossDeadline,
      maximumDeadline: _backgroundMode
          ? _keepaliveTuning.livenessMaximumDeadlineBackground
          : _keepaliveTuning.livenessMaximumDeadlineForeground,
      failuresBeforeDead: _keepaliveTuning.livenessFailuresBeforeDead,
    );
  }

  Future<void> _handleStreamError(Nonza nonza) async {
    Log.w('XmppService', 'Stream error received: ${nonza.name}');
    _connection?.requestReconnect(
      reason: ReconnectionReason.streamError,
      immediate: true,
      shortTimeout: true,
    );
  }

  void _ensureChatSubscription(Chat chat) {
    final buddyJid = chat.jid.userAtDomain;
    if (_chatMessageSubscriptions.containsKey(buddyJid)) {
      return;
    }
    _ensureContact(buddyJid);
    final existing = _messages[buddyJid];
    if (existing == null || existing.isEmpty) {
      for (final message in chat.messages ?? const <Message>[]) {
        final from = message.from?.userAtDomain ?? 'unknown';
        final to = message.to?.userAtDomain ?? '';
        final parsedReply = _messageStanzaParser.extractReplyPayload(
          message.messageStanza,
          body: message.text,
        );
        var body = parsedReply?.cleanedBody ?? message.text ?? '';
        final oobInfo = _messageStanzaParser.extractOobInfo(
          message.messageStanza,
        );
        final oobUrl = oobInfo?.url;
        final oobDescription = oobInfo?.description;
        final securityLabel = _messageStanzaParser.extractSecurityLabel(
          message.messageStanza,
        );
        final rawXml = _serializeStanza(message.innerMessageStanza);
        final replaceId = _messageStanzaParser.extractReplaceId(
          message.messageStanza,
        );
        final retractId = _messageStanzaParser.extractRetractId(
          message.messageStanza,
        );
        final tombstone = _messageStanzaParser.extractRetractionTombstone(
          message.messageStanza,
        );
        final reaction = _messageStanzaParser.extractReactionUpdate(
          message.messageStanza,
        );
        final invite = parseMucDirectInvite(message.messageStanza);
        if (invite != null) {
          body = stripMucDirectInviteFallback(message.messageStanza, body);
          // Surface the invite regardless of whether it was observed live
          // or replayed from a XEP-0313 MAM catch-up (e.g. an invite
          // received while this device was offline), so it isn't missed.
          if (from != (_currentUserBareJid ?? '')) {
            _handleDirectInvite(from, invite);
          }
        }
        if (reaction != null) {
          final targetBare = _reactionChatTarget(from, to);
          if (targetBare.isNotEmpty) {
            _applyReactionUpdate(targetBare, from, reaction);
          }
          continue;
        }
        final outgoing = from == (_currentUserBareJid ?? '');
        final targetBare = outgoing ? to : from;
        if (tombstone != null && targetBare.isNotEmpty) {
          final tombstoneMessageId = message.messageId;
          if (tombstoneMessageId != null && tombstoneMessageId.isNotEmpty) {
            final timestamp = tombstone.stamp ?? message.time;
            _addIncomingDmMessage(
              bareJid: targetBare,
              from: from,
              to: to,
              body: _tombstoneBody(tombstone),
              rawXml: rawXml,
              outgoing: outgoing,
              timestamp: timestamp,
              messageId: tombstoneMessageId,
              mamId: message.mamResultId,
              stanzaId: message.stanzaId,
              stanza: message.messageStanza,
              source: message.source,
            );
            _markDmTombstone(
              bareJid: targetBare,
              messageId: tombstoneMessageId,
              timestamp: timestamp,
              isModeration: tombstone.isModeration,
              reason: tombstone.reason,
            );
          }
          continue;
        }
        if (retractId != null &&
            retractId.isNotEmpty &&
            targetBare.isNotEmpty) {
          final applied = _applyMessageRetraction(
            bareJid: targetBare,
            sender: from,
            retractId: retractId,
            timestamp: message.time,
          );
          if (applied) {
            continue;
          }
        }
        if (body.trim().isEmpty &&
            (oobUrl == null || oobUrl.isEmpty) &&
            _messageStanzaParser.extractLocation(message.messageStanza) ==
                null &&
            invite == null) {
          continue;
        }
        if (replaceId != null &&
            replaceId.isNotEmpty &&
            targetBare.isNotEmpty) {
          final applied = _applyMessageCorrection(
            bareJid: targetBare,
            sender: from,
            replaceId: replaceId,
            newBody: body,
            oobUrl: oobUrl,
            oobDescription: oobDescription,
            rawXml: rawXml,
            timestamp: message.time,
          );
          if (applied) {
            continue;
          }
        }
        _addIncomingDmMessage(
          bareJid: targetBare,
          from: from,
          to: to,
          body: body,
          rawXml: rawXml,
          oobUrl: oobUrl,
          oobDescription: oobDescription,
          outgoing: outgoing,
          timestamp: message.time,
          messageId: message.messageId,
          mamId: message.mamResultId,
          stanzaId: message.stanzaId,
          inviteRoomJid: invite?.roomJid,
          inviteReason: invite?.reason,
          invitePassword: invite?.password,
          replyToId: parsedReply?.replyToId,
          replyToJid: parsedReply?.replyToJid,
          replyFallback: parsedReply?.fallbackBody,
          securityLabelText: securityLabel?.text,
          securityLabelFgColor: securityLabel?.fgColor,
          securityLabelBgColor: securityLabel?.bgColor,
          securityLabelIsFallback: securityLabel?.isFallback ?? false,
          stanza: message.messageStanza,
          source: message.source,
        );
      }
    }
    _chatMessageSubscriptions[buddyJid] = chat.newMessageStream.listen((
      message,
    ) {
      final from = message.from?.userAtDomain ?? 'unknown';
      final to = message.to?.userAtDomain ?? '';
      final parsedReply = _messageStanzaParser.extractReplyPayload(
        message.messageStanza,
        body: message.text,
      );
      var body = parsedReply?.cleanedBody ?? message.text ?? '';
      final oobInfo = _messageStanzaParser.extractOobInfo(
        message.messageStanza,
      );
      final oobUrl = oobInfo?.url;
      final oobDescription = oobInfo?.description;
      final securityLabel = _messageStanzaParser.extractSecurityLabel(
        message.messageStanza,
      );
      final rawXml = _serializeStanza(message.innerMessageStanza);
      final replaceId = _messageStanzaParser.extractReplaceId(
        message.messageStanza,
      );
      final retractId = _messageStanzaParser.extractRetractId(
        message.messageStanza,
      );
      final tombstone = _messageStanzaParser.extractRetractionTombstone(
        message.messageStanza,
      );
      final reaction = _messageStanzaParser.extractReactionUpdate(
        message.messageStanza,
      );
      final invite = parseMucDirectInvite(message.messageStanza);
      if (invite != null) {
        body = stripMucDirectInviteFallback(message.messageStanza, body);
      }
      final outgoing = from == (_currentUserBareJid ?? '');
      // As above, don't gate this on message.source: carbons of an invite
      // received on another resource should surface here too.
      if (invite != null && !outgoing) {
        _handleDirectInvite(from, invite);
      }
      final targetBare = outgoing ? to : from;
      if (tombstone != null && targetBare.isNotEmpty) {
        final tombstoneMessageId = message.messageId;
        if (tombstoneMessageId != null && tombstoneMessageId.isNotEmpty) {
          final timestamp = tombstone.stamp ?? message.time;
          _addIncomingDmMessage(
            bareJid: targetBare,
            from: from,
            to: to,
            body: _tombstoneBody(tombstone),
            rawXml: rawXml,
            outgoing: outgoing,
            timestamp: timestamp,
            messageId: tombstoneMessageId,
            mamId: message.mamResultId,
            stanzaId: message.stanzaId,
            stanza: message.messageStanza,
            source: message.source,
          );
          _markDmTombstone(
            bareJid: targetBare,
            messageId: tombstoneMessageId,
            timestamp: timestamp,
            isModeration: tombstone.isModeration,
            reason: tombstone.reason,
          );
        }
        return;
      }
      if (retractId != null && retractId.isNotEmpty && targetBare.isNotEmpty) {
        final applied = _applyMessageRetraction(
          bareJid: targetBare,
          sender: from,
          retractId: retractId,
          timestamp: message.time,
        );
        if (applied) {
          return;
        }
      }
      if (replaceId != null && replaceId.isNotEmpty && targetBare.isNotEmpty) {
        final applied = _applyMessageCorrection(
          bareJid: targetBare,
          sender: from,
          replaceId: replaceId,
          newBody: body,
          oobUrl: oobUrl,
          oobDescription: oobDescription,
          rawXml: rawXml,
          timestamp: message.time,
        );
        if (applied) {
          return;
        }
      }
      if (reaction != null) {
        final targetBare = _reactionChatTarget(from, to);
        if (targetBare.isNotEmpty) {
          _applyReactionUpdate(targetBare, from, reaction);
        }
        return;
      }
      if (body.trim().isEmpty &&
          (oobUrl == null || oobUrl.isEmpty) &&
          _messageStanzaParser.extractLocation(message.messageStanza) == null &&
          invite == null) {
        return;
      }
      _addIncomingDmMessage(
        bareJid: targetBare,
        from: from,
        to: to,
        body: body,
        rawXml: rawXml,
        oobUrl: oobUrl,
        oobDescription: oobDescription,
        outgoing: outgoing,
        timestamp: message.time,
        messageId: message.messageId,
        mamId: message.mamResultId,
        stanzaId: message.stanzaId,
        inviteRoomJid: invite?.roomJid,
        inviteReason: invite?.reason,
        invitePassword: invite?.password,
        replyToId: parsedReply?.replyToId,
        replyToJid: parsedReply?.replyToJid,
        replyFallback: parsedReply?.fallbackBody,
        securityLabelText: securityLabel?.text,
        securityLabelFgColor: securityLabel?.fgColor,
        securityLabelBgColor: securityLabel?.bgColor,
        securityLabelIsFallback: securityLabel?.isFallback ?? false,
        stanza: message.messageStanza,
        source: message.source,
      );
    });

    _chatStateSubscriptions[buddyJid]?.cancel();
    _chatStateSubscriptions[buddyJid] = chat.remoteStateStream.listen((state) {
      _chatStates[buddyJid] = state;
      notifyListeners();
    });
  }

  /// Thin wrapper around [_addMessage] for the live/historical 1:1 chat
  /// message pipeline: if [stanza] carries a top-level `<encrypted/>` child
  /// (`urn:xmpp:omemo:2` or legacy OMEMO's `eu.siacs.conversations.axolotl`
  /// are understood, see `EncryptionManager.decryptIncomingByNamespace`),
  /// attempts to decrypt it via [_encryptionManager] before adding the
  /// message, so downstream code always sees plaintext (or an
  /// `encryptionError` placeholder).
  /// Plaintext/unencrypted stanzas are forwarded synchronously, unchanged.
  void _addIncomingDmMessage({
    required String bareJid,
    required String from,
    required String to,
    required String body,
    required String rawXml,
    String? oobUrl,
    String? oobDescription,
    required bool outgoing,
    required DateTime timestamp,
    String? messageId,
    String? mamId,
    String? stanzaId,
    String? inviteRoomJid,
    String? inviteReason,
    String? invitePassword,
    String? replyToId,
    String? replyToJid,
    String? replyFallback,
    String? securityLabelText,
    String? securityLabelFgColor,
    String? securityLabelBgColor,
    bool securityLabelIsFallback = false,
    required MessageStanza stanza,
    String source = MessageSource.live,
  }) {
    final encryptionManager = _encryptionManager;
    final hasEncrypted = stanza.getChild('encrypted') != null;
    if (!outgoing && hasEncrypted && encryptionManager != null) {
      unawaited(() async {
        DecryptResult? result;
        try {
          result = await encryptionManager.decryptIncomingByNamespace(stanza);
          if (result == null) {
            Log.w(
              'XmppService',
              'Incoming <encrypted/> stanza from $from was not recognised '
                  'by any encryption backend (unknown/unsupported '
                  'namespace)',
            );
          } else if (result.error != null) {
            Log.w(
              'XmppService',
              'Failed to decrypt incoming ${result.protocolId} message from '
                  '$from: ${result.error}',
            );
          } else {
            Log.d(
              'XmppService',
              'Decrypted incoming ${result.protocolId} message from $from',
            );
          }
        } catch (error) {
          Log.w('XmppService', 'Failed to decrypt incoming message: $error');
        }
        _addMessage(
          bareJid: bareJid,
          from: from,
          to: to,
          body: result?.plaintext ?? body,
          rawXml: rawXml,
          oobUrl: oobUrl,
          oobDescription: oobDescription,
          outgoing: outgoing,
          timestamp: timestamp,
          messageId: messageId,
          mamId: mamId,
          stanzaId: stanzaId,
          inviteRoomJid: inviteRoomJid,
          inviteReason: inviteReason,
          invitePassword: invitePassword,
          replyToId: replyToId,
          replyToJid: replyToJid,
          replyFallback: replyFallback,
          securityLabelText: securityLabelText,
          securityLabelFgColor: securityLabelFgColor,
          securityLabelBgColor: securityLabelBgColor,
          securityLabelIsFallback: securityLabelIsFallback,
          encryptionProtocol: result?.protocolId,
          encryptionError: result?.error,
          plaintext: (result?.error == null) ? result?.plaintext : null,
          source: source,
        );
      }());
      return;
    }
    _addMessage(
      bareJid: bareJid,
      from: from,
      to: to,
      body: body,
      rawXml: rawXml,
      oobUrl: oobUrl,
      oobDescription: oobDescription,
      outgoing: outgoing,
      timestamp: timestamp,
      messageId: messageId,
      mamId: mamId,
      stanzaId: stanzaId,
      inviteRoomJid: inviteRoomJid,
      inviteReason: inviteReason,
      invitePassword: invitePassword,
      replyToId: replyToId,
      replyToJid: replyToJid,
      replyFallback: replyFallback,
      securityLabelText: securityLabelText,
      securityLabelFgColor: securityLabelFgColor,
      securityLabelBgColor: securityLabelBgColor,
      securityLabelIsFallback: securityLabelIsFallback,
      source: source,
    );
  }

  void _addMessage({
    required String bareJid,
    required String from,
    required String to,
    required String body,
    required String rawXml,
    required bool outgoing,
    required DateTime timestamp,
    String? messageId,
    String? mamId,
    String? stanzaId,
    String? oobUrl,
    String? oobDescription,
    String? inviteRoomJid,
    String? inviteReason,
    String? invitePassword,
    String? replyToId,
    String? replyToJid,
    String? replyFallback,
    String? securityLabelText,
    String? securityLabelFgColor,
    String? securityLabelBgColor,
    bool securityLabelIsFallback = false,
    String? webxdcThreadId,
    bool isWebxdcWidget = false,
    String? webxdcDocument,
    String? webxdcSummary,
    String? webxdcJsonPayload,
    bool locallyOriginated = false,
    String? encryptionProtocol,
    String? encryptionError,
    String? plaintext,
    bool fromMamResult = true,
    String source = MessageSource.live,
  }) {
    final normalized = _bareJid(bareJid);
    _ensureContact(normalized);
    // Advance the persisted per-scope mam-id cursor regardless of how this
    // message ends up being merged/deduped below - what matters is that we
    // have now observed this id (see _bumpScopeLastMamId).
    _bumpScopeLastMamId(
      _mamScopeKey(normalized, isRoom: false),
      mamId,
      fromMamResult: fromMamResult,
    );

    final list = _messages.putIfAbsent(normalized, () => <ChatMessage>[]);
    if (messageId != null && messageId.isNotEmpty) {
      final existingIndex = list.indexWhere(
        (message) =>
            message.messageId == messageId &&
            _bareJid(message.from) == _bareJid(from),
      );
      if (existingIndex != -1) {
        final existing = list[existingIndex];
        // A later call for the same messageId carries the "best known"
        // rendering of this message's content - e.g. the async OMEMO
        // decrypt result arriving after the synchronous placeholder/
        // fallback-body add in [_addIncomingDmMessage]. Without updating
        // body/encryptionProtocol/encryptionError here, that decrypted
        // text would be silently discarded by this "merge existing, early
        // return" path and the UI would be stuck showing the original
        // ciphertext fallback body forever.
        // If this message was already successfully decrypted (e.g. live,
        // before a restart) and this call is a *failed* re-decrypt attempt
        // of the exact same message -- e.g. MAM catch-up/history replay on
        // reconnect re-delivering a stanza we already decrypted, whose
        // Double Ratchet message key was already consumed and removed the
        // first time around -- we must not let the resulting fallback
        // <body>/encryptionError clobber the good cached plaintext. This
        // was the actual cause of decrypted messages reverting to the
        // undecryptable-fallback text after an app restart.
        final existingDecryptedOk =
            existing.encryptionProtocol != null &&
            existing.encryptionError == null;
        final isFailedRedecryptOfDecryptedMessage =
            existingDecryptedOk &&
            (encryptionProtocol == null || encryptionProtocol.isEmpty) &&
            encryptionError != null &&
            encryptionError.isNotEmpty;
        // [plaintext] is the authoritative decrypted text for this
        // message, once known - unlike [body], a later call that doesn't
        // carry a freshly-decrypted result (e.g. a MAM catch-up/carbon
        // replay of an already-handled message, which for *outgoing*
        // messages never attempts decryption at all and only ever sees the
        // wire-level XEP-0380 fallback text) must never clear or replace
        // it. This is what keeps both inbound and outbound decrypted
        // message text stable across restarts/history replays, regardless
        // of what the replay's own body/encryptionError happen to be.
        final nextPlaintext = (plaintext != null && plaintext.isNotEmpty)
            ? plaintext
            : existing.plaintext;
        final nextBody = (nextPlaintext != null && nextPlaintext.isNotEmpty)
            ? nextPlaintext
            : (isFailedRedecryptOfDecryptedMessage
                  ? existing.body
                  : (body.isNotEmpty ? body : existing.body));
        final nextEncryptionProtocol = isFailedRedecryptOfDecryptedMessage
            ? existing.encryptionProtocol
            : (encryptionProtocol != null && encryptionProtocol.isNotEmpty)
            ? encryptionProtocol
            : existing.encryptionProtocol;
        final nextEncryptionError = isFailedRedecryptOfDecryptedMessage
            ? existing.encryptionError
            : (encryptionError != null && encryptionError.isNotEmpty)
            ? encryptionError
            : existing.encryptionError;
        final nextMamId = (mamId != null && mamId.isNotEmpty)
            ? mamId
            : existing.mamId;
        final nextStanzaId = (stanzaId != null && stanzaId.isNotEmpty)
            ? stanzaId
            : existing.stanzaId;
        final nextOobUrl = (oobUrl != null && oobUrl.isNotEmpty)
            ? oobUrl
            : existing.oobUrl;
        final nextRawXml = rawXml.isNotEmpty ? rawXml : existing.rawXml;
        final nextOobDescription =
            (oobDescription != null && oobDescription.isNotEmpty)
            ? oobDescription
            : existing.oobDescription;
        final nextInviteRoomJid =
            (inviteRoomJid != null && inviteRoomJid.isNotEmpty)
            ? inviteRoomJid
            : existing.inviteRoomJid;
        final nextInviteReason =
            (inviteReason != null && inviteReason.isNotEmpty)
            ? inviteReason
            : existing.inviteReason;
        final nextInvitePassword =
            (invitePassword != null && invitePassword.isNotEmpty)
            ? invitePassword
            : existing.invitePassword;
        final nextReplyToId = (replyToId != null && replyToId.isNotEmpty)
            ? replyToId
            : existing.replyToId;
        final nextReplyToJid = (replyToJid != null && replyToJid.isNotEmpty)
            ? replyToJid
            : existing.replyToJid;
        final nextReplyFallback =
            (replyFallback != null && replyFallback.isNotEmpty)
            ? replyFallback
            : existing.replyFallback;
        final nextSecurityLabelText =
            (securityLabelText != null && securityLabelText.isNotEmpty)
            ? securityLabelText
            : existing.securityLabelText;
        final nextSecurityLabelFgColor =
            (securityLabelFgColor != null && securityLabelFgColor.isNotEmpty)
            ? securityLabelFgColor
            : existing.securityLabelFgColor;
        final nextSecurityLabelBgColor =
            (securityLabelBgColor != null && securityLabelBgColor.isNotEmpty)
            ? securityLabelBgColor
            : existing.securityLabelBgColor;
        final nextSecurityLabelIsFallback =
            (securityLabelText != null && securityLabelText.isNotEmpty)
            ? securityLabelIsFallback
            : existing.securityLabelIsFallback;
        final nextWebxdcThreadId =
            (webxdcThreadId != null && webxdcThreadId.isNotEmpty)
            ? webxdcThreadId
            : existing.webxdcThreadId;
        final nextIsWebxdcWidget = isWebxdcWidget || existing.isWebxdcWidget;
        final nextWebxdcDocument =
            (webxdcDocument != null && webxdcDocument.isNotEmpty)
            ? webxdcDocument
            : existing.webxdcDocument;
        final nextWebxdcSummary =
            (webxdcSummary != null && webxdcSummary.isNotEmpty)
            ? webxdcSummary
            : existing.webxdcSummary;
        final nextWebxdcJsonPayload =
            (webxdcJsonPayload != null && webxdcJsonPayload.isNotEmpty)
            ? webxdcJsonPayload
            : existing.webxdcJsonPayload;
        // A message is locally originated if any observation of it (this
        // device's own send, or a later carbon/MAM echo of the same id) was
        // locally originated - once true it must never be downgraded back
        // to false by a later merge.
        final nextLocallyOriginated =
            locallyOriginated || existing.locallyOriginated;
        final nextSource =
            source == MessageSource.carbon ||
                existing.source != MessageSource.carbon
            ? source
            : existing.source;
        final nextAcked =
            existing.acked || (outgoing && source == MessageSource.carbon);
        if (nextBody != existing.body ||
            nextEncryptionProtocol != existing.encryptionProtocol ||
            nextEncryptionError != existing.encryptionError ||
            nextMamId != existing.mamId ||
            nextStanzaId != existing.stanzaId ||
            nextOobUrl != existing.oobUrl ||
            nextRawXml != existing.rawXml ||
            nextOobDescription != existing.oobDescription ||
            nextInviteRoomJid != existing.inviteRoomJid ||
            nextInviteReason != existing.inviteReason ||
            nextInvitePassword != existing.invitePassword ||
            nextReplyToId != existing.replyToId ||
            nextReplyToJid != existing.replyToJid ||
            nextReplyFallback != existing.replyFallback ||
            nextSecurityLabelText != existing.securityLabelText ||
            nextSecurityLabelFgColor != existing.securityLabelFgColor ||
            nextSecurityLabelBgColor != existing.securityLabelBgColor ||
            nextSecurityLabelIsFallback != existing.securityLabelIsFallback ||
            nextWebxdcThreadId != existing.webxdcThreadId ||
            nextIsWebxdcWidget != existing.isWebxdcWidget ||
            nextWebxdcDocument != existing.webxdcDocument ||
            nextWebxdcSummary != existing.webxdcSummary ||
            nextWebxdcJsonPayload != existing.webxdcJsonPayload ||
            nextLocallyOriginated != existing.locallyOriginated ||
            nextPlaintext != existing.plaintext ||
            nextSource != existing.source ||
            nextAcked != existing.acked) {
          list[existingIndex] = existing.copyWith(
            body: nextBody,
            plaintext: nextPlaintext,
            encryptionProtocol: nextEncryptionProtocol,
            encryptionError: nextEncryptionError,
            mamId: nextMamId,
            stanzaId: nextStanzaId,
            oobUrl: nextOobUrl,
            oobDescription: nextOobDescription,
            rawXml: nextRawXml,
            inviteRoomJid: nextInviteRoomJid,
            inviteReason: nextInviteReason,
            invitePassword: nextInvitePassword,
            replyToId: nextReplyToId,
            replyToJid: nextReplyToJid,
            replyFallback: nextReplyFallback,
            securityLabelText: nextSecurityLabelText,
            securityLabelFgColor: nextSecurityLabelFgColor,
            securityLabelBgColor: nextSecurityLabelBgColor,
            securityLabelIsFallback: nextSecurityLabelIsFallback,
            webxdcThreadId: nextWebxdcThreadId,
            isWebxdcWidget: nextIsWebxdcWidget,
            webxdcDocument: nextWebxdcDocument,
            webxdcSummary: nextWebxdcSummary,
            webxdcJsonPayload: nextWebxdcJsonPayload,
            locallyOriginated: nextLocallyOriginated,
            acked: nextAcked,
            source: nextSource,
          );
          notifyListeners();
          _messagePersistor?.call(normalized, List.unmodifiable(list));
        }
        debugPrint(
          'NewMsg[DM-dedup] chat=$normalized outgoing=$outgoing '
          'messageId=$messageId mamId=$mamId — merged existing, early return',
        );
        return;
      }
    }
    if (mamId != null &&
        mamId.isNotEmpty &&
        list.any((message) => message.mamId == mamId)) {
      debugPrint(
        'NewMsg[DM-dedup] chat=$normalized outgoing=$outgoing '
        'mamId=$mamId — duplicate mamId, early return',
      );
      return;
    }
    if (stanzaId != null &&
        stanzaId.isNotEmpty &&
        list.any(
          (message) =>
              message.stanzaId == stanzaId &&
              _bareJid(message.from) == _bareJid(from),
        )) {
      debugPrint(
        'NewMsg[DM-dedup] chat=$normalized outgoing=$outgoing '
        'stanzaId=$stanzaId — duplicate stanzaId, early return',
      );
      return;
    }
    final hasIncomingIds =
        (mamId != null && mamId.isNotEmpty) ||
        (stanzaId != null && stanzaId.isNotEmpty);
    if (hasIncomingIds) {
      final merged = mergeMamIdsIntoExisting(
        list,
        from: from,
        to: to,
        body: body,
        oobUrl: oobUrl,
        oobDescription: oobDescription,
        rawXml: rawXml,
        outgoing: outgoing,
        timestamp: timestamp,
        messageId: messageId,
        mamId: mamId,
        stanzaId: stanzaId,
        source: source,
      );
      if (merged) {
        debugPrint(
          'NewMsg[DM-dedup] chat=$normalized outgoing=$outgoing '
          'mamId=$mamId stanzaId=$stanzaId — mergeMamIds matched, early return',
        );
        notifyListeners();
        _messagePersistor?.call(normalized, List.unmodifiable(list));
        return;
      }
    }
    final prependOffset = _mamCursorStore.prependOffsetFor(normalized);
    if (mamId != null && mamId.isNotEmpty && prependOffset != null) {
      final insertIndex = prependOffset.clamp(0, list.length);
      debugPrint(
        'NewMsg[DM-prepend] chat=$normalized outgoing=$outgoing '
        'mamId=$mamId stanzaId=$stanzaId timestamp=$timestamp '
        'insertIndex=$insertIndex — early return, no handler fired',
      );
      list.insert(
        insertIndex,
        ChatMessage(
          from: from,
          to: to,
          body: (plaintext != null && plaintext.isNotEmpty) ? plaintext : body,
          outgoing: outgoing,
          acked: outgoing && source == MessageSource.carbon,
          // An outgoing message returned by MAM reached the server.
          receiptReceived: outgoing,
          timestamp: timestamp,
          messageId: messageId,
          mamId: mamId,
          stanzaId: stanzaId,
          oobUrl: oobUrl,
          oobDescription: oobDescription,
          rawXml: rawXml,
          inviteRoomJid: inviteRoomJid,
          inviteReason: inviteReason,
          invitePassword: invitePassword,
          reactions: const {},
          replyToId: replyToId,
          replyToJid: replyToJid,
          replyFallback: replyFallback,
          securityLabelText: securityLabelText,
          securityLabelFgColor: securityLabelFgColor,
          securityLabelBgColor: securityLabelBgColor,
          securityLabelIsFallback: securityLabelIsFallback,
          webxdcThreadId: webxdcThreadId,
          isWebxdcWidget: isWebxdcWidget,
          webxdcDocument: webxdcDocument,
          webxdcSummary: webxdcSummary,
          webxdcJsonPayload: webxdcJsonPayload,
          locallyOriginated: locallyOriginated,
          encryptionProtocol: encryptionProtocol,
          encryptionError: encryptionError,
          plaintext: plaintext,
          source: source,
        ),
      );
      _mamCursorStore.incrementPrependOffset(normalized);
      if (!outgoing) {
        _lastSeenAt[normalized] ??= timestamp;
      }
      notifyListeners();
      _messagePersistor?.call(normalized, List.unmodifiable(list));
      return;
    }
    final newMessage = ChatMessage(
      from: from,
      to: to,
      body: (plaintext != null && plaintext.isNotEmpty) ? plaintext : body,
      outgoing: outgoing,
      acked: outgoing && source == MessageSource.carbon,
      // An outgoing message returned by MAM reached the server.
      receiptReceived: outgoing && mamId != null && mamId.isNotEmpty,
      timestamp: timestamp,
      messageId: messageId,
      mamId: mamId,
      stanzaId: stanzaId,
      oobUrl: oobUrl,
      oobDescription: oobDescription,
      rawXml: rawXml,
      inviteRoomJid: inviteRoomJid,
      inviteReason: inviteReason,
      invitePassword: invitePassword,
      reactions: const {},
      replyToId: replyToId,
      replyToJid: replyToJid,
      replyFallback: replyFallback,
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
      source: source,
    );
    _insertMessageOrdered(list, newMessage);
    if (!outgoing) {
      _lastSeenAt[normalized] ??= timestamp;
    }
    // R1.3: resolve pending displayed-sync marker BEFORE notifyListeners so
    // that _displayedAtByChat is populated before the UI reads unread counts.
    _resolveDisplayedSyncPending(normalized, stanzaId, mamId);
    notifyListeners();
    _messagePersistor?.call(normalized, List.unmodifiable(list));
    // R2.1: bump the global MAM-id anchor.
    _bumpLastMamIdSeen(mamId);
    final hasMamId = mamId != null && mamId.isNotEmpty;
    final catchUpComplete = _isMamCatchUpComplete(normalized, isRoom: false);
    debugPrint(
      'NewMsg[DM] chat=$normalized outgoing=$outgoing '
      'hasMamId=$hasMamId catchUpComplete=$catchUpComplete '
      'messageId=$messageId mamId=$mamId stanzaId=$stanzaId '
      'timestamp=$timestamp',
    );
    if (!outgoing && !hasMamId && catchUpComplete) {
      debugPrint(
        'NewMsg[DM] firing incomingMessageHandler for chat=$normalized '
        'messageId=$messageId',
      );
      _incomingMessageHandler?.call(normalized, newMessage);
    } else if (!outgoing) {
      debugPrint(
        'NewMsg[DM] suppressing incomingMessageHandler for chat=$normalized: '
        'outgoing=$outgoing hasMamId=$hasMamId catchUpComplete=$catchUpComplete',
      );
    }
    // R6: if the chat is already open while this message arrives — whether
    // it's a genuinely live message or one delivered by a MAM catch-up page
    // that just backfilled history for the chat we're actively looking at —
    // the user is implicitly displaying it. Keep the XEP-0490 MDS state (and
    // the XEP-0333 marker sent to the peer) current instead of only
    // publishing once when the chat was first opened via selectChat(),
    // which runs *before* any catch-up response has arrived and would
    // otherwise leave later, caught-up messages marked unread forever.
    if (!outgoing && normalized == _activeChatBareJid) {
      _sendDisplayedForChat(normalized);
      _publishDisplayedState(normalized);
    }
  }

  void _addRoomMessage({
    required String roomJid,
    required String from,
    required String body,
    required String rawXml,
    required bool outgoing,
    required DateTime timestamp,
    bool receivedFromRoom = false,
    String? messageId,
    String? mamId,
    String? stanzaId,
    String? oobUrl,
    String? oobDescription,
    String? replyToId,
    String? replyToJid,
    String? replyFallback,
    String? securityLabelText,
    String? securityLabelFgColor,
    String? securityLabelBgColor,
    bool securityLabelIsFallback = false,
    String? webxdcThreadId,
    bool isWebxdcWidget = false,
    String? webxdcDocument,
    String? webxdcSummary,
    String? webxdcJsonPayload,
    bool locallyOriginated = false,
    bool fromMamResult = true,
    String source = MessageSource.live,
    String? senderOccupantId,
  }) {
    final normalized = _bareJid(roomJid);
    // Advance the persisted per-scope mam-id cursor regardless of how this
    // message ends up being merged/deduped below - what matters is that we
    // have now observed this id (see _bumpScopeLastMamId). Rooms pass
    // fromMamResult: false for ids only trusted via a live stanza-id, not
    // yet confirmed by an actual MAM result.
    _bumpScopeLastMamId(
      _mamScopeKey(normalized, isRoom: true),
      mamId,
      fromMamResult: fromMamResult,
    );
    final list = _roomMessages.putIfAbsent(normalized, () => <ChatMessage>[]);
    if (messageId != null && messageId.isNotEmpty) {
      final existingIndex = list.indexWhere(
        (message) =>
            message.messageId == messageId &&
            _bareJid(message.from) == _bareJid(from),
      );
      if (existingIndex != -1) {
        final existing = list[existingIndex];
        final nextMamId = (mamId != null && mamId.isNotEmpty)
            ? mamId
            : existing.mamId;
        final nextStanzaId = (stanzaId != null && stanzaId.isNotEmpty)
            ? stanzaId
            : existing.stanzaId;
        // The room's first reflection replaces the optimistic send time,
        // even though it remains an outgoing message in the UI. Replays must
        // not move a message that has already been confirmed by the room.
        final confirmsOutgoing = receivedFromRoom && existing.outgoing;
        final firstReflection = confirmsOutgoing && !existing.receiptReceived;
        final nextReceiptReceived =
            existing.receiptReceived || confirmsOutgoing;
        final nextTimestamp = firstReflection ? timestamp : existing.timestamp;
        final nextOobUrl = (oobUrl != null && oobUrl.isNotEmpty)
            ? oobUrl
            : existing.oobUrl;
        final nextRawXml = rawXml.isNotEmpty ? rawXml : existing.rawXml;
        final nextOobDescription =
            (oobDescription != null && oobDescription.isNotEmpty)
            ? oobDescription
            : existing.oobDescription;
        final nextReplyToId = (replyToId != null && replyToId.isNotEmpty)
            ? replyToId
            : existing.replyToId;
        final nextReplyToJid = (replyToJid != null && replyToJid.isNotEmpty)
            ? replyToJid
            : existing.replyToJid;
        final nextReplyFallback =
            (replyFallback != null && replyFallback.isNotEmpty)
            ? replyFallback
            : existing.replyFallback;
        final nextSecurityLabelText =
            (securityLabelText != null && securityLabelText.isNotEmpty)
            ? securityLabelText
            : existing.securityLabelText;
        final nextSecurityLabelFgColor =
            (securityLabelFgColor != null && securityLabelFgColor.isNotEmpty)
            ? securityLabelFgColor
            : existing.securityLabelFgColor;
        final nextSecurityLabelBgColor =
            (securityLabelBgColor != null && securityLabelBgColor.isNotEmpty)
            ? securityLabelBgColor
            : existing.securityLabelBgColor;
        final nextSecurityLabelIsFallback =
            (securityLabelText != null && securityLabelText.isNotEmpty)
            ? securityLabelIsFallback
            : existing.securityLabelIsFallback;
        final nextWebxdcThreadId =
            (webxdcThreadId != null && webxdcThreadId.isNotEmpty)
            ? webxdcThreadId
            : existing.webxdcThreadId;
        final nextIsWebxdcWidget = isWebxdcWidget || existing.isWebxdcWidget;
        final nextWebxdcDocument =
            (webxdcDocument != null && webxdcDocument.isNotEmpty)
            ? webxdcDocument
            : existing.webxdcDocument;
        final nextWebxdcSummary =
            (webxdcSummary != null && webxdcSummary.isNotEmpty)
            ? webxdcSummary
            : existing.webxdcSummary;
        final nextWebxdcJsonPayload =
            (webxdcJsonPayload != null && webxdcJsonPayload.isNotEmpty)
            ? webxdcJsonPayload
            : existing.webxdcJsonPayload;
        // See _addMessage: once locally originated it must never be
        // downgraded back to false by a later (e.g. room reflection) merge.
        final nextLocallyOriginated =
            locallyOriginated || existing.locallyOriginated;
        if (nextMamId != existing.mamId ||
            nextStanzaId != existing.stanzaId ||
            nextReceiptReceived != existing.receiptReceived ||
            nextTimestamp != existing.timestamp ||
            nextOobUrl != existing.oobUrl ||
            nextOobDescription != existing.oobDescription ||
            nextRawXml != existing.rawXml ||
            nextReplyToId != existing.replyToId ||
            nextReplyToJid != existing.replyToJid ||
            nextReplyFallback != existing.replyFallback ||
            nextSecurityLabelText != existing.securityLabelText ||
            nextSecurityLabelFgColor != existing.securityLabelFgColor ||
            nextSecurityLabelBgColor != existing.securityLabelBgColor ||
            nextSecurityLabelIsFallback != existing.securityLabelIsFallback ||
            nextWebxdcThreadId != existing.webxdcThreadId ||
            nextIsWebxdcWidget != existing.isWebxdcWidget ||
            nextWebxdcDocument != existing.webxdcDocument ||
            nextWebxdcSummary != existing.webxdcSummary ||
            nextWebxdcJsonPayload != existing.webxdcJsonPayload ||
            nextLocallyOriginated != existing.locallyOriginated) {
          final updated = existing.copyWith(
            timestamp: nextTimestamp,
            mamId: nextMamId,
            stanzaId: nextStanzaId,
            oobUrl: nextOobUrl,
            oobDescription: nextOobDescription,
            rawXml: nextRawXml,
            replyToId: nextReplyToId,
            replyToJid: nextReplyToJid,
            replyFallback: nextReplyFallback,
            receiptReceived: nextReceiptReceived,
            securityLabelText: nextSecurityLabelText,
            securityLabelFgColor: nextSecurityLabelFgColor,
            securityLabelBgColor: nextSecurityLabelBgColor,
            securityLabelIsFallback: nextSecurityLabelIsFallback,
            webxdcThreadId: nextWebxdcThreadId,
            isWebxdcWidget: nextIsWebxdcWidget,
            webxdcDocument: nextWebxdcDocument,
            webxdcSummary: nextWebxdcSummary,
            webxdcJsonPayload: nextWebxdcJsonPayload,
            locallyOriginated: nextLocallyOriginated,
            source: source,
          );
          if (firstReflection) {
            list.removeAt(existingIndex);
            _insertMessageOrdered(list, updated);
          } else {
            list[existingIndex] = updated;
          }
          notifyListeners();
          _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
        }
        return;
      }
    }
    if (mamId != null &&
        mamId.isNotEmpty &&
        list.any((message) => message.mamId == mamId)) {
      return;
    }
    if (stanzaId != null &&
        stanzaId.isNotEmpty &&
        list.any((message) => message.stanzaId == stanzaId)) {
      return;
    }
    final prependOffset = _mamCursorStore.prependOffsetFor(normalized);
    if (mamId != null && mamId.isNotEmpty && prependOffset != null) {
      final insertIndex = prependOffset.clamp(0, list.length);
      list.insert(
        insertIndex,
        ChatMessage(
          from: from,
          to: normalized,
          body: body,
          outgoing: outgoing,
          // Outgoing messages in the MAM archive were received by the server.
          receiptReceived: outgoing,
          timestamp: timestamp,
          messageId: messageId,
          mamId: mamId,
          stanzaId: stanzaId,
          oobUrl: oobUrl,
          oobDescription: oobDescription,
          rawXml: rawXml,
          reactions: const {},
          replyToId: replyToId,
          replyToJid: replyToJid,
          replyFallback: replyFallback,
          securityLabelText: securityLabelText,
          securityLabelFgColor: securityLabelFgColor,
          securityLabelBgColor: securityLabelBgColor,
          securityLabelIsFallback: securityLabelIsFallback,
          webxdcThreadId: webxdcThreadId,
          isWebxdcWidget: isWebxdcWidget,
          webxdcDocument: webxdcDocument,
          webxdcSummary: webxdcSummary,
          webxdcJsonPayload: webxdcJsonPayload,
          locallyOriginated: locallyOriginated,
          source: source,
          senderOccupantId: senderOccupantId,
        ),
      );
      _mamCursorStore.incrementPrependOffset(normalized);
      // R1.3: resolve pending displayed-sync marker BEFORE notifyListeners so
      // that _displayedAtByChat is populated before the UI reads unread counts.
      _resolveDisplayedSyncPending(normalized, stanzaId);
      notifyListeners();
      _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
      debugPrint(
        'NewMsg[MUC-prepend] chat=$normalized outgoing=$outgoing '
        'mamId=$mamId stanzaId=$stanzaId timestamp=$timestamp '
        'insertIndex=$insertIndex — will fire handler: ${!outgoing}',
      );
      if (!outgoing) {
        debugPrint(
          'NewMsg[MUC-prepend] firing incomingRoomMessageHandler for '
          'chat=$normalized mamId=$mamId (no catchup/cutoff check)',
        );
        _incomingRoomMessageHandler?.call(normalized, list[insertIndex]);
      }
      return;
    }
    final newMessage = ChatMessage(
      from: from,
      to: normalized,
      body: body,
      outgoing: outgoing,
      // Self-reflections and outgoing archive entries confirm room delivery.
      receiptReceived:
          outgoing && (receivedFromRoom || (mamId != null && mamId.isNotEmpty)),
      timestamp: timestamp,
      messageId: messageId,
      mamId: mamId,
      stanzaId: stanzaId,
      oobUrl: oobUrl,
      oobDescription: oobDescription,
      rawXml: rawXml,
      reactions: const {},
      replyToId: replyToId,
      replyToJid: replyToJid,
      replyFallback: replyFallback,
      securityLabelText: securityLabelText,
      securityLabelFgColor: securityLabelFgColor,
      securityLabelBgColor: securityLabelBgColor,
      securityLabelIsFallback: securityLabelIsFallback,
      webxdcThreadId: webxdcThreadId,
      isWebxdcWidget: isWebxdcWidget,
      webxdcDocument: webxdcDocument,
      webxdcSummary: webxdcSummary,
      webxdcJsonPayload: webxdcJsonPayload,
      locallyOriginated: locallyOriginated,
      source: source,
      senderOccupantId: senderOccupantId,
    );
    _insertMessageOrdered(list, newMessage);
    // R1.3: resolve pending displayed-sync marker BEFORE notifyListeners so
    // that _displayedAtByChat is populated before the UI reads unread counts.
    _resolveDisplayedSyncPending(normalized, stanzaId, mamId);
    notifyListeners();
    _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
    final hasMamIdRoom = mamId != null && mamId.isNotEmpty;
    final catchUpCompleteRoom = _isMamCatchUpComplete(normalized, isRoom: true);
    final shouldNotifyRoom = _shouldNotifyRoomMessage(normalized, timestamp);
    debugPrint(
      'NewMsg[MUC] chat=$normalized outgoing=$outgoing '
      'hasMamId=$hasMamIdRoom catchUpComplete=$catchUpCompleteRoom '
      'shouldNotifyRoom=$shouldNotifyRoom '
      'messageId=$messageId mamId=$mamId stanzaId=$stanzaId '
      'timestamp=$timestamp',
    );
    if (!outgoing && !hasMamIdRoom && catchUpCompleteRoom && shouldNotifyRoom) {
      debugPrint(
        'NewMsg[MUC] firing incomingRoomMessageHandler for chat=$normalized '
        'messageId=$messageId',
      );
      _incomingRoomMessageHandler?.call(normalized, newMessage);
    }
    // R1.4/R6: keep the XEP-0490 MDS marker current while the room is open,
    // for both live messages and ones delivered via a MAM catch-up page that
    // just backfilled history for the room we're actively looking at —
    // instead of only publishing once when the room was first opened via
    // selectChat(), which runs *before* any catch-up response has arrived
    // and would otherwise leave later, caught-up messages marked unread
    // forever.
    if (!outgoing && normalized == _activeChatBareJid) {
      _publishDisplayedState(normalized);
    }
    if (!outgoing &&
        !(!hasMamIdRoom && catchUpCompleteRoom && shouldNotifyRoom)) {
      debugPrint(
        'NewMsg[MUC] suppressing incomingRoomMessageHandler for chat=$normalized: '
        'outgoing=$outgoing hasMamId=$hasMamIdRoom '
        'catchUpComplete=$catchUpCompleteRoom shouldNotify=$shouldNotifyRoom',
      );
    }
  }

  /// Decides whether an incoming groupchat [message] for [roomJid] should
  /// trigger a notification, based on that room's [MucNotifySettings]: all
  /// messages, only ones mentioning the user's in-room nickname, or any
  /// message received during/after a window following the user's own last
  /// message to the room.
  bool shouldNotifyForRoomContent(String roomJid, ChatMessage message) {
    final normalized = _bareJid(roomJid);
    final bookmark = _bookmarks.firstWhere(
      (entry) => entry.jid == normalized,
      orElse: () => ContactEntry(jid: ''),
    );
    final settings = bookmark.jid.isNotEmpty
        ? bookmark.effectiveMucNotifySettings
        : MucNotifySettings.defaultSettings;

    final lastOwnMessageAt = _rooms[normalized]?.lastOwnMessageAt;
    if (lastOwnMessageAt != null &&
        !message.timestamp.isBefore(lastOwnMessageAt)) {
      if (settings.alwaysAfterOwnMessage) {
        return true;
      }
      final period = settings.afterOwnMessagePeriod;
      if (period != null &&
          message.timestamp.difference(lastOwnMessageAt) <= period) {
        return true;
      }
    }

    if (settings.mode == MucNotifyMode.all) {
      return true;
    }
    return roomMessageIsMention(normalized, message);
  }

  /// Returns true if [message] should be considered a mention of the
  /// current user within [roomJid]: either its body mentions the user's
  /// in-room nickname (see [MucNotifySettings.bodyMentionsNick]), or it is a
  /// reply to a message that the user themself previously sent to the room.
  bool roomMessageIsMention(String roomJid, ChatMessage message) {
    final normalized = _bareJid(roomJid);
    final nick = _roomNickFor(normalized);
    if (MucNotifySettings.bodyMentionsNick(message.body, nick)) {
      return true;
    }
    return _isReplyToOwnRoomMessage(normalized, message);
  }

  /// Returns true if [message]'s [ChatMessage.replyToId] refers to a message
  /// in [roomJid] that was sent by the current user.
  bool _isReplyToOwnRoomMessage(String roomJid, ChatMessage message) {
    final replyToId = message.replyToId;
    if (replyToId == null || replyToId.isEmpty) {
      return false;
    }
    final list = _roomMessages[roomJid];
    if (list == null) {
      return false;
    }
    for (final candidate in list) {
      if (candidate.messageId == replyToId ||
          candidate.stanzaId == replyToId ||
          candidate.mamId == replyToId) {
        return candidate.outgoing;
      }
    }
    return false;
  }

  bool _shouldNotifyRoomMessage(String roomJid, DateTime timestamp) {
    final cutoff = _roomHistoryCutoffAt[_bareJid(roomJid)];
    if (cutoff == null) {
      debugPrint(
        'NewMsg[MUC] _shouldNotifyRoomMessage: chat=$roomJid '
        'cutoff=null → true (no cutoff set)',
      );
      return true;
    }
    final result = timestamp.isAfter(cutoff);
    debugPrint(
      'NewMsg[MUC] _shouldNotifyRoomMessage: chat=$roomJid '
      'timestamp=$timestamp cutoff=$cutoff → $result',
    );
    return result;
  }

  void _applyAckByMessageId(String messageId) {
    for (final entry in _messages.entries) {
      final normalized = _bareJid(entry.key);
      if (_updateOutgoingStatus(normalized, messageId, acked: true)) {
        break;
      }
    }
  }

  void _applyRoomAckByMessageId(String messageId) {
    for (final entry in _roomMessages.entries) {
      final normalized = _bareJid(entry.key);
      if (_updateOutgoingRoomStatus(normalized, messageId, acked: true)) {
        break;
      }
    }
  }

  void _applyReceipt(String bareJid, String messageId) {
    final normalized = _bareJid(bareJid);
    _updateOutgoingStatus(normalized, messageId, receiptReceived: true);
  }

  void _applyDisplayed(String bareJid, String messageId) {
    final normalized = _bareJid(bareJid);
    _updateOutgoingStatus(normalized, messageId, displayed: true);
  }

  void _insertMessageOrdered(List<ChatMessage> list, ChatMessage message) {
    if (list.isEmpty) {
      list.add(message);
      return;
    }
    final insertIndex = list.indexWhere(
      (existing) => message.timestamp.isBefore(existing.timestamp),
    );
    if (insertIndex == -1) {
      list.add(message);
    } else {
      list.insert(insertIndex, message);
    }
  }

  void _addFileTransferMessage({
    required String bareJid,
    required _FileTransferSession session,
    required bool outgoing,
    required String rawXml,
    required String state,
  }) {
    _fileTransferStateBySid[session.sid] = state;
    final normalized = _bareJid(bareJid);
    final list = _messages.putIfAbsent(normalized, () => <ChatMessage>[]);
    final message = ChatMessage(
      from: outgoing ? (_currentUserBareJid ?? normalized) : normalized,
      to: outgoing ? normalized : (_currentUserBareJid ?? normalized),
      body: '',
      outgoing: outgoing,
      timestamp: DateTime.now(),
      messageId: session.sid,
      rawXml: rawXml,
      fileTransferId: session.sid,
      fileName: session.fileName,
      fileSize: session.fileSize,
      fileMime: session.fileMime,
      fileBytes: session.bytesTransferred,
      fileState: state,
      reactions: const {},
    );
    _insertMessageOrdered(list, message);
    notifyListeners();
    _messagePersistor?.call(normalized, List.unmodifiable(list));
    if (!outgoing) {
      _incomingMessageHandler?.call(normalized, message);
    }
  }

  void _updateFileTransferMessage({
    required String bareJid,
    required String transferId,
    String? state,
    int? fileBytes,
  }) {
    if (state != null) {
      _fileTransferStateBySid[transferId] = state;
    }
    final normalized = _bareJid(bareJid);
    final list = _messages[normalized];
    if (list == null || list.isEmpty) {
      return;
    }
    for (var i = list.length - 1; i >= 0; i--) {
      final existing = list[i];
      if (existing.fileTransferId != transferId &&
          existing.messageId != transferId) {
        continue;
      }
      final nextState = state ?? existing.fileState;
      final nextBytes = fileBytes ?? existing.fileBytes;
      list[i] = existing.copyWith(fileBytes: nextBytes, fileState: nextState);
      notifyListeners();
      _messagePersistor?.call(normalized, List.unmodifiable(list));
      return;
    }
  }

  Future<void> _sendIbbData(_FileTransferSession session) async {
    final ibb = _ibbManager;
    if (ibb == null) {
      _updateFileTransferMessage(
        bareJid: session.peerBareJid,
        transferId: session.sid,
        state: _fileTransferStateFailed,
      );
      return;
    }
    final bytes = session.bytes;
    if (bytes == null || bytes.isEmpty) {
      return;
    }
    final target = Jid.fromFullJid(session.peerBareJid);
    final opened = await ibb.sendOpen(
      to: target,
      sid: session.ibbSid,
      blockSize: session.blockSize,
    );
    if (!opened) {
      _updateFileTransferMessage(
        bareJid: session.peerBareJid,
        transferId: session.sid,
        state: _fileTransferStateFailed,
      );
      await _sendJingleTerminate(target, session.sid, 'failed-application');
      return;
    }
    session.bytesTransferred = 0;
    _updateFileTransferMessage(
      bareJid: session.peerBareJid,
      transferId: session.sid,
      state: _fileTransferStateInProgress,
      fileBytes: session.bytesTransferred,
    );
    var seq = 0;
    for (var offset = 0; offset < bytes.length; offset += session.blockSize) {
      final end = (offset + session.blockSize).clamp(0, bytes.length);
      final chunk = bytes.sublist(offset, end);
      final sent = await ibb.sendData(
        to: target,
        sid: session.ibbSid,
        seq: seq,
        bytes: chunk,
      );
      if (!sent) {
        _updateFileTransferMessage(
          bareJid: session.peerBareJid,
          transferId: session.sid,
          state: _fileTransferStateFailed,
        );
        await _sendJingleTerminate(target, session.sid, 'failed-application');
        return;
      }
      seq += 1;
      session.bytesTransferred += chunk.length;
      _updateFileTransferMessage(
        bareJid: session.peerBareJid,
        transferId: session.sid,
        state: _fileTransferStateInProgress,
        fileBytes: session.bytesTransferred,
      );
    }
    await ibb.sendClose(to: target, sid: session.ibbSid);
    _updateFileTransferMessage(
      bareJid: session.peerBareJid,
      transferId: session.sid,
      state: _fileTransferStateCompleted,
      fileBytes: session.bytesTransferred,
    );
    await _sendJingleTerminate(target, session.sid, 'success');
    _finalizeTransfer(session);
  }

  Future<void> _sendJingleTerminate(Jid to, String sid, String reason) async {
    final jingle = _jingleManager;
    if (jingle == null) {
      return;
    }
    final iq = jingle.buildSessionTerminate(to: to, sid: sid, reason: reason);
    await _sendIqAndAwait(iq);
  }

  String? _iqErrorCondition(IqStanza stanza) {
    final error = stanza.getChild('error');
    if (error == null) {
      return null;
    }
    for (final child in error.children) {
      if (child.getAttribute('xmlns')?.value ==
          'urn:ietf:params:xml:ns:xmpp-stanzas') {
        return child.name;
      }
    }
    return null;
  }

  String? _iqPubsubErrorCondition(IqStanza stanza) {
    final error = stanza.getChild('error');
    if (error == null) {
      return null;
    }
    for (final child in error.children) {
      if (child.getAttribute('xmlns')?.value ==
          'http://jabber.org/protocol/pubsub#errors') {
        return child.name;
      }
    }
    return null;
  }

  bool _isJingleUnsupportedError(String? condition) {
    switch (condition) {
      case 'feature-not-implemented':
      case 'service-unavailable':
      case 'item-not-found':
      case 'not-acceptable':
        return true;
    }
    return false;
  }

  _FileTransferSession? _findTransferByIbbSid(String ibbSid) {
    for (final session in _fileTransfers.values) {
      if (session.ibbSid == ibbSid) {
        return session;
      }
    }
    return null;
  }

  void _finalizeTransfer(_FileTransferSession session) {
    if (session.sink != null) {
      session.sink!.close();
      session.sink = null;
    }
    _fileTransfers.remove(session.sid);
    final span = _fileTransferTransactions.remove(session.sid);
    if (span != null) {
      final state = _fileTransferStateBySid.remove(session.sid) ?? '';
      final status = switch (state) {
        _fileTransferStateCompleted => const SpanStatus.ok(),
        _fileTransferStateDeclined => const SpanStatus.cancelled(),
        _fileTransferStateFailed => const SpanStatus.internalError(),
        _ => const SpanStatus.ok(),
      };
      _finishSpan(span, status: status);
    }
  }

  bool _updateOutgoingStatus(
    String bareJid,
    String messageId, {
    bool? acked,
    bool? receiptReceived,
    bool? displayed,
  }) {
    final list = _messages[bareJid];
    if (list == null || list.isEmpty) {
      return false;
    }
    // A XEP-0184 receipt/ack/marker is scoped only by message id, but a
    // stream hiccup can occasionally leave more than one outgoing message
    // sharing the same id in this chat (e.g. a resend-on-reconnect that
    // raced with the original's own confirmation). Apply the update to
    // every matching copy rather than stopping at the first one found, so
    // a late confirmation can never leave a duplicate permanently looking
    // unacknowledged and primed for yet another resend.
    var matched = false;
    var changed = false;
    for (var i = list.length - 1; i >= 0; i--) {
      final existing = list[i];
      if (!existing.outgoing || existing.messageId != messageId) {
        continue;
      }
      matched = true;
      final nextAcked = acked ?? existing.acked;
      final nextReceipt = receiptReceived ?? existing.receiptReceived;
      final nextDisplayed = displayed ?? existing.displayed;
      if (nextAcked == existing.acked &&
          nextReceipt == existing.receiptReceived &&
          nextDisplayed == existing.displayed) {
        continue;
      }
      changed = true;
      list[i] = existing.copyWith(
        acked: nextAcked,
        receiptReceived: nextReceipt,
        displayed: nextDisplayed,
      );
    }
    if (changed) {
      notifyListeners();
      _messagePersistor?.call(bareJid, List.unmodifiable(list));
    }
    return matched;
  }

  bool _updateOutgoingRoomStatus(
    String roomJid,
    String messageId, {
    bool? acked,
    bool? receiptReceived,
    bool? displayed,
  }) {
    final normalized = _bareJid(roomJid);
    final list = _roomMessages[normalized];
    if (list == null || list.isEmpty) {
      return false;
    }
    // See _updateOutgoingStatus: apply the update to every outgoing message
    // sharing this id in the room, not just the first one found, so a late
    // confirmation can never leave a duplicate copy permanently looking
    // unacknowledged.
    var matched = false;
    var changed = false;
    for (var i = list.length - 1; i >= 0; i--) {
      final existing = list[i];
      if (!existing.outgoing || existing.messageId != messageId) {
        continue;
      }
      matched = true;
      final nextAcked = acked ?? existing.acked;
      final nextReceipt = receiptReceived ?? existing.receiptReceived;
      final nextDisplayed = displayed ?? existing.displayed;
      if (nextAcked == existing.acked &&
          nextReceipt == existing.receiptReceived &&
          nextDisplayed == existing.displayed) {
        continue;
      }
      changed = true;
      list[i] = existing.copyWith(
        acked: nextAcked,
        receiptReceived: nextReceipt,
        displayed: nextDisplayed,
      );
    }
    if (changed) {
      notifyListeners();
      _roomMessagePersistor?.call(normalized, List.unmodifiable(list));
    }
    return matched;
  }

  void _sendDisplayedForChat(String bareJid) {
    if (_currentUserBareJid == null) {
      return;
    }
    final normalized = _bareJid(bareJid);
    final list = _messages[normalized];
    if (list == null || list.isEmpty) {
      return;
    }
    for (var i = list.length - 1; i >= 0; i--) {
      final message = list[i];
      if (message.outgoing ||
          message.messageId == null ||
          message.messageId!.isEmpty) {
        continue;
      }
      final lastSent = _lastDisplayedMarkerIdByChat[normalized];
      if (lastSent == message.messageId) {
        return;
      }
      _lastDisplayedMarkerIdByChat[normalized] = message.messageId!;
      _sendMarker(normalized, message.messageId!, 'displayed');
      // Record that the XEP-0333 displayed marker has been sent for this message.
      if (!message.markerSent) {
        list[i] = message.copyWith(markerSent: true);
        _messagePersistor?.call(normalized, List.unmodifiable(list));
      }
      return;
    }
  }

  /// Whether the connected server advertises [pubsubConfigNodeMaxFeature],
  /// i.e. whether it honors the literal string `"max"` for `pubsub#max_items`
  /// (and similar node-configuration fields). This is an OPTIONAL XEP-0060
  /// feature, so callers must not assume `max` works without checking it;
  /// when unsupported we fall back to [pubsubMaxItemsFallback] to avoid an
  /// endless reconfigure/precondition-not-met loop.
  bool _serverSupportsConfigNodeMax() {
    final connection = _connection;
    if (connection == null) {
      return false;
    }
    return connection.getSupportedFeatures().any(
      (feature) => feature.xmppVar == pubsubConfigNodeMaxFeature,
    );
  }

  /// Generic helper that publishes to a private PEP node and automatically
  /// recovers from a `<precondition-not-met/>` error (XEP-0060 §7.1.3.3).
  ///
  /// When the server responds with `<precondition-not-met/>` it means the
  /// node's configuration doesn't match the `<publish-options>` we sent.
  /// We fix this by sending a `pubsub#owner configure` IQ (built by
  /// [buildPrivatePepConfigureIq]) to align the node configuration, then
  /// retrying [publishIqBuilder] once.
  ///
  /// [publishIqBuilder] is called twice (initial attempt + retry) so it must
  /// produce a fresh IQ each time (with a new stanza id). It must use the
  /// same `pubsub#max_items` value (`max` or the numeric fallback) as the
  /// `<configure/>` IQ this helper sends on `precondition-not-met`, so
  /// callers should derive both from [_serverSupportsConfigNodeMax].
  Future<bool> _doPrivatePepPublish({
    required IqStanza Function() publishIqBuilder,
    required String node,
    required String selfBareJid,
  }) async {
    final result = await _sendIqAndAwait(publishIqBuilder());
    if (result == null) return false;
    if (result.type != IqStanzaType.ERROR) {
      return true;
    }
    final condition = _iqErrorCondition(result);
    final pubsubError = _iqPubsubErrorCondition(result);
    if (pubsubError != 'precondition-not-met') {
      Log.w(
        'XmppService',
        'PEP publish to $node failed: $condition / $pubsubError',
      );
      return false;
    }
    // The node exists but its configuration does not match our publish-options.
    // Reconfigure the node to the required settings, then retry once.
    //
    // Several publishes to the same node can race in here concurrently (e.g.
    // [_replayControlMessageOutbox] kicks off one MDS publish per chat with
    // a pending "displayed" marker). Only the first caller actually sends
    // the reconfigure IQ; the rest await that same in-flight reconfigure
    // instead of each sending their own redundant one.
    final existingReconfigure = _pepNodeReconfigureInFlight[node];
    if (existingReconfigure != null) {
      Log.w(
        'XmppService',
        'PEP node $node misconfigured (precondition-not-met); '
            'awaiting in-flight reconfigure and retrying',
      );
      await existingReconfigure;
    } else {
      Log.w(
        'XmppService',
        'PEP node $node misconfigured (precondition-not-met); reconfiguring and retrying',
      );
      final reconfigure = _sendIqAndAwait(
        buildPrivatePepConfigureIq(
          node: node,
          selfBareJid: selfBareJid,
          serverSupportsConfigNodeMax: _serverSupportsConfigNodeMax(),
          supportedConfigFields: _pepNodeConfigFields[node],
        ),
      );
      _pepNodeReconfigureInFlight[node] = reconfigure.then((_) {});
      try {
        await reconfigure;
      } finally {
        _pepNodeReconfigureInFlight.remove(node);
      }
    }
    final retryResult = await _sendIqAndAwait(publishIqBuilder());
    if (retryResult != null && retryResult.type == IqStanzaType.ERROR) {
      final retryCondition = _iqErrorCondition(retryResult);
      final retryPubsubError = _iqPubsubErrorCondition(retryResult);
      Log.w(
        'XmppService',
        'PEP publish to $node still failed after reconfiguring: '
            '$retryCondition / $retryPubsubError',
      );
      return false;
    }
    return retryResult != null;
  }

  /// Publishes an MDS displayed marker for [chatJid] via [_doPrivatePepPublish].
  Future<void> _doPublishMdsDisplayed({
    required String chatJid,
    required String stanzaId,
    required String byValue,
    required String selfBareJid,
  }) async {
    final operation = ControlMessageOperation(
      kind: ControlMessageKind.mds,
      toJid: chatJid,
      referencedId: stanzaId,
      byValue: byValue,
    );
    _controlMessageOutbox.put(operation);
    final succeeded = await _doPrivatePepPublish(
      publishIqBuilder: () {
        final iq = buildMdsPublishIq(
          chatJid: chatJid,
          stanzaId: stanzaId,
          byValue: byValue,
          selfBareJid: selfBareJid,
          serverSupportsConfigNodeMax: _serverSupportsConfigNodeMax(),
          supportedConfigFields: _pepNodeConfigFields[mdsNodeName],
        );
        final id = iq.id;
        if (id != null && id.isNotEmpty) {
          _controlMessageOutbox.correlate(id, operation);
        }
        return iq;
      },
      node: mdsNodeName,
      selfBareJid: selfBareJid,
    );
    if (succeeded) {
      _controlMessageOutbox.complete(operation);
    } else {
      // A transport acknowledgement may have optimistically removed it.
      // Restore it when the application-level IQ operation failed.
      _controlMessageOutbox.put(operation);
    }
  }

  void _publishDisplayedState(String bareJid) {
    if (_currentUserBareJid == null) {
      return;
    }
    final normalized = _bareJid(bareJid);
    final list = isBookmark(normalized)
        ? _roomMessages[normalized]
        : _messages[normalized];
    if (list == null || list.isEmpty) {
      return;
    }
    ChatMessage? latest;
    for (final message in list.reversed) {
      if (!message.outgoing &&
          message.stanzaId != null &&
          message.stanzaId!.isNotEmpty) {
        latest = message;
        break;
      }
    }
    if (latest == null) {
      return;
    }
    final stanzaId = latest.stanzaId!;
    if (_displayedStanzaIdByChat[normalized] == stanzaId) {
      return;
    }
    _displayedStanzaIdByChat[normalized] = stanzaId;
    _displayedAtByChat[normalized] = latest.timestamp;
    _storage?.storeDisplayedSync(
      Map<String, String>.from(_displayedStanzaIdByChat),
    );
    _storage?.storeDisplayedSyncTimestamps(
      Map<String, DateTime>.from(_displayedAtByChat),
    );
    final byValue = isBookmark(normalized)
        ? normalized
        : (_currentUserBareJid ?? '');
    unawaited(
      _doPublishMdsDisplayed(
        chatJid: normalized,
        stanzaId: stanzaId,
        byValue: byValue,
        selfBareJid: _currentUserBareJid!,
      ),
    );
    notifyListeners();
  }

  void _ensureContact(
    String bareJid, {
    String? name,
    List<String>? groups,
    String? subscriptionType,
  }) {
    final normalized = _bareJid(bareJid);
    if (isBookmark(normalized)) {
      return;
    }
    final index = _contacts.indexWhere((entry) => entry.jid == normalized);
    if (index == -1) {
      final entry = ContactEntry(
        jid: normalized,
        name: name,
        groups: groups ?? const [],
        subscriptionType: subscriptionType,
      );
      _contacts.add(entry);
      _contacts.sort((a, b) => a.displayName.compareTo(b.displayName));
      notifyListeners();
      _rosterPersistor?.call(List.unmodifiable(_contacts));
      _pepManager?.requestMetadataIfMissing(entry.jid);
      _requestVcardAvatar(entry.jid);
      return;
    }
    final existing = _contacts[index];
    final nextName = (name != null && name.trim().isNotEmpty)
        ? name
        : existing.name;
    final nextGroups = (groups != null && groups.isNotEmpty)
        ? groups
        : existing.groups;
    final nextSubscription =
        (subscriptionType != null && subscriptionType.isNotEmpty)
        ? subscriptionType
        : existing.subscriptionType;
    if (nextName != existing.name ||
        !_listEquals(nextGroups, existing.groups) ||
        nextSubscription != existing.subscriptionType) {
      _contacts[index] = existing.copyWith(
        name: nextName,
        groups: nextGroups,
        subscriptionType: nextSubscription,
      );
      _contacts.sort((a, b) => a.displayName.compareTo(b.displayName));
      notifyListeners();
      _rosterPersistor?.call(List.unmodifiable(_contacts));
    }
  }

  void _ensureRoom(String roomJid) {
    final normalized = _bareJid(roomJid);
    if (_rooms.containsKey(normalized)) {
      return;
    }
    _rooms[normalized] = RoomEntry(roomJid: normalized);
  }

  String _roomNickFor(String roomJid) {
    final existing = _rooms[roomJid]?.nick;
    if (existing != null && existing.isNotEmpty) {
      return existing;
    }
    final bookmark = _bookmarks.firstWhere(
      (entry) => entry.jid == roomJid,
      orElse: () => ContactEntry(jid: ''),
    );
    if (bookmark.jid.isNotEmpty && bookmark.bookmarkNick?.isNotEmpty == true) {
      return bookmark.bookmarkNick!;
    }
    return defaultRoomNick;
  }

  String? _roomPasswordFor(String roomJid) {
    final bookmark = _bookmarks.firstWhere(
      (entry) => entry.jid == roomJid,
      orElse: () => ContactEntry(jid: ''),
    );
    if (bookmark.jid.isNotEmpty &&
        bookmark.bookmarkPassword?.isNotEmpty == true) {
      return bookmark.bookmarkPassword;
    }
    return null;
  }

  void _requestRoomMam(
    String roomJid, {
    int max = 25,
    String? before,
    String? after,
    String? beforeId,
    String? afterId,
  }) {
    _dispatchMamPlan(
      isRoom: true,
      jid: roomJid,
      plan: MamQueryPlan(
        max: max,
        before: before,
        after: after,
        beforeId: beforeId,
        afterId: afterId,
      ),
    );
  }

  void _dispatchMamPlan({
    required bool isRoom,
    required String jid,
    required MamQueryPlan plan,
  }) {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final mam = connection.getMamModule();
    if (!mam.enabled) {
      return;
    }
    final supportsMamExtended = _supportsMamExtendedQuery(
      connection,
      mam,
      isRoom: isRoom,
    );
    final beforeId = supportsMamExtended ? plan.beforeId : null;
    final afterId = supportsMamExtended ? plan.afterId : null;
    final before =
        !supportsMamExtended &&
            (plan.before == null || plan.before!.isEmpty) &&
            plan.beforeId != null &&
            plan.beforeId!.isNotEmpty
        ? plan.beforeId
        : plan.before;
    final after =
        !supportsMamExtended &&
            (plan.after == null || plan.after!.isEmpty) &&
            plan.afterId != null &&
            plan.afterId!.isNotEmpty
        ? plan.afterId
        : plan.after;
    final iqId = mam.queryById(
      jid: (!isRoom && plan.useWithJid) ? Jid.fromFullJid(jid) : null,
      toJid: isRoom ? Jid.fromFullJid(jid) : null,
      max: plan.max,
      before: before,
      after: after,
      beforeId: beforeId,
      afterId: afterId,
    );

    // For backwards page requests (before != null or beforeId != null), listen
    // for the fin result and mark the archive exhausted when complete=true.
    // This prevents the scroll handler from issuing further requests once the
    // server confirms there are no older messages.
    final isBackwardsPage =
        (before != null && before.isNotEmpty) ||
        (beforeId != null && beforeId.isNotEmpty) ||
        (plan.before != null &&
            plan.before!.isEmpty); // initial page (before='')
    if (isBackwardsPage) {
      final router = IqRouter.getInstance(connection);
      router.registerResponseHandler(iqId, (response) {
        if (response.type != IqStanzaType.RESULT) {
          return;
        }
        final fin = response.children.firstWhere(
          (child) =>
              child.name == 'fin' &&
              child.getAttribute('xmlns')?.value == 'urn:xmpp:mam:2',
          orElse: () => XmppElement(),
        );
        if (fin.name != 'fin') {
          return;
        }
        final completeAttr = fin.getAttribute('complete')?.value;
        if (completeAttr == 'true' || completeAttr == '1') {
          _mamCoordinator.markArchiveExhausted(jid);
          Log.d(
            'XmppService',
            'MAM archive exhausted (complete=true) for $jid',
          );
        }
      });
      return;
    }

    // For forward/catch-up page requests (after != null or afterId != null),
    // trust the server's explicit <fin complete=.../> answer instead of the
    // local-store heuristic in _runMamCatchUpStep. Relying only on whether
    // the locally-known "latest" id advanced is unreliable: a page whose
    // messages are all already known locally (e.g. re-synced after a
    // restart) never advances that heuristic, even though the server's fin
    // explicitly says more history remains — silently truncating catch-up
    // far short of the real archive size (see gajim MUC catch-up stopping
    // after a single 50-message page out of a 50k+ message archive).
    final isForwardCatchUpPage =
        (after != null && after.isNotEmpty) ||
        (afterId != null && afterId.isNotEmpty);
    if (!isForwardCatchUpPage) {
      return;
    }
    final router = IqRouter.getInstance(connection);
    router.registerResponseHandler(iqId, (response) {
      if (response.type != IqStanzaType.RESULT) {
        return;
      }
      final fin = response.children.firstWhere(
        (child) =>
            child.name == 'fin' &&
            child.getAttribute('xmlns')?.value == 'urn:xmpp:mam:2',
        orElse: () => XmppElement(),
      );
      if (fin.name != 'fin') {
        return;
      }
      final completeAttr = fin.getAttribute('complete')?.value;
      final complete = completeAttr == 'true' || completeAttr == '1';
      final rsmSet = fin.children.firstWhere(
        (child) => child.name == 'set',
        orElse: () => XmppElement(),
      );
      final lastId = rsmSet.name == 'set'
          ? rsmSet.getChild('last')?.textValue?.trim()
          : null;
      final scopeKey = _mamScopeKey(jid, isRoom: isRoom);
      // We now have the server's authoritative answer for this page, so the
      // 2-second local-store heuristic timer is no longer needed — cancel it
      // to avoid a redundant/duplicate continuation request.
      _mamCatchUpTimers.remove(scopeKey)?.cancel();
      if (!complete && lastId != null && lastId.isNotEmpty) {
        Log.d(
          'XmppService',
          'MAM catch-up continuing for $jid (fin complete=false, last=$lastId)',
        );
        _dispatchMamPlan(
          isRoom: isRoom,
          jid: jid,
          plan: MamQueryPlan(
            max: plan.max,
            after: supportsMamExtended ? null : lastId,
            afterId: supportsMamExtended ? lastId : null,
            useWithJid: plan.useWithJid,
          ),
        );
        return;
      }
      _recoverUnacknowledgedMessages(onlyJid: jid, onlyRooms: isRoom);
      _finishMamSyncIfIdle();
    });
  }

  bool _supportsMamExtendedQuery(
    Connection connection,
    MessageArchiveManager mam, {
    required bool isRoom,
  }) {
    // Room archives are queried on room/service endpoints, but xmpp_stone's
    // negotiated MAM capabilities are connection-scoped. Until endpoint-scoped
    // disco is tracked for rooms, avoid using extended-only fields there.
    if (isRoom) {
      return false;
    }
    if (mam.hasExtended == true) {
      return true;
    }
    return connection.getSupportedFeatures().any(
      (feature) => feature.xmppVar == 'urn:xmpp:mam:2#extended',
    );
  }

  void _autojoinRooms() {
    if (_mucManager == null) {
      return;
    }
    for (final bookmark in _bookmarks) {
      if (!bookmark.bookmarkAutoJoin) {
        continue;
      }
      final normalized = _bareJid(bookmark.jid);
      final existing = _rooms[normalized];
      if (existing?.joined == true) {
        continue;
      }
      joinRoom(normalized);
    }
  }

  int _contactSort(ContactEntry a, ContactEntry b) {
    final aLastMessage = _latestTimestampForJid(a.jid);
    final bLastMessage = _latestTimestampForJid(b.jid);
    if (aLastMessage != null || bLastMessage != null) {
      if (aLastMessage == null) {
        return 1;
      }
      if (bLastMessage == null) {
        return -1;
      }
      final compareMessage = bLastMessage.compareTo(aLastMessage);
      if (compareMessage != 0) {
        return compareMessage;
      }
    }
    final aLastSeen = _lastSeenAt[_bareJid(a.jid)];
    final bLastSeen = _lastSeenAt[_bareJid(b.jid)];
    if (aLastSeen != null || bLastSeen != null) {
      if (aLastSeen == null) {
        return 1;
      }
      if (bLastSeen == null) {
        return -1;
      }
      final compareSeen = bLastSeen.compareTo(aLastSeen);
      if (compareSeen != 0) {
        return compareSeen;
      }
    }
    return a.displayName.compareTo(b.displayName);
  }

  DateTime? _latestTimestampForJid(String bareJid) {
    final normalized = _bareJid(bareJid);
    if (isBookmark(normalized)) {
      final roomMessages = _roomMessages[normalized];
      if (roomMessages == null || roomMessages.isEmpty) {
        return null;
      }
      return roomMessages.last.timestamp;
    }
    final messages = _messages[normalized];
    if (messages == null || messages.isEmpty) {
      return null;
    }
    return messages.last.timestamp;
  }

  DateTime? _latestRoomTimestamp(String roomJid) {
    final messages = _roomMessages[_bareJid(roomJid)];
    if (messages == null || messages.isEmpty) {
      return null;
    }
    return messages.last.timestamp;
  }

  bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  void _setError(String message) {
    Log.e('XmppService', message);
    _status = XmppStatus.error;
    _errorMessage = message;
    notifyListeners();
  }

  Future<void> _safeClose({required bool preserveCache}) async {
    _locationSession++;
    _locationTracker = LocationEventTracker();
    _locationSendIqForTesting = null;
    // Cancel any pending retry timer so it doesn't fire during teardown.
    _connectRetryTimer?.cancel();
    _connectRetryTimer = null;
    _quicStatsTimer?.cancel();
    _quicStatsTimer = null;
    _quicRttHistory.clear();
    _quicLossHistory.clear();
    _quicSentHistory.clear();
    _quicOutstandingHistory.clear();
    _quicAcknowledgedHistory.clear();
    _quicAcknowledgedByWrite.clear();
    _quicNewlyAcknowledgedBytes = 0;
    _lastQuicLostPackets = BigInt.zero;
    _lastQuicSentPackets = BigInt.zero;
    _csiIdleTimer?.cancel();
    _csiIdleTimer = null;
    _mucSelfPingTimer?.cancel();
    _mucSelfPingTimer = null;
    for (final timer in _mucSelfPingTimeouts.values) {
      timer.cancel();
    }
    _mucSelfPingTimeouts.clear();
    _pendingMucSelfPings.clear();
    _pendingPings.clear();
    _smNonzaSubscription?.cancel();
    _smNonzaSubscription = null;
    _pingSubscription?.cancel();
    _pingSubscription = null;
    _keepaliveStateSubscription?.cancel();
    _keepaliveStateSubscription = null;
    _keepaliveFailureSubscription?.cancel();
    _keepaliveFailureSubscription = null;
    _messageStanzaSubscription?.cancel();
    _messageStanzaSubscription = null;
    _smDeliveredSubscription?.cancel();
    _smDeliveredSubscription = null;
    _quicWriteSubscription?.cancel();
    _quicWriteSubscription = null;
    _pepSubscription?.cancel();
    _pepSubscription = null;
    _mucPresenceSubscription?.cancel();
    _mucPresenceSubscription = null;
    _jingleSubscription?.cancel();
    _jingleSubscription = null;
    _ibbOpenSubscription?.cancel();
    _ibbOpenSubscription = null;
    _ibbDataSubscription?.cancel();
    _ibbDataSubscription = null;
    _ibbCloseSubscription?.cancel();
    _ibbCloseSubscription = null;
    _pendingRecentReactionRequests.clear();
    _connectionStateSubscription?.cancel();
    _connectionStateSubscription = null;
    _reconnectStateSubscription?.cancel();
    _reconnectStateSubscription = null;
    _rosterSubscription?.cancel();
    _rosterSubscription = null;
    _chatListSubscription?.cancel();
    _chatListSubscription = null;
    _presenceSubscription?.cancel();
    _presenceSubscription = null;
    _presenceErrorSubscription?.cancel();
    _presenceErrorSubscription = null;
    for (final subscription in _roomSubscriptions.values) {
      subscription.cancel();
    }
    _roomSubscriptions.clear();
    for (final subscription in _chatMessageSubscriptions.values) {
      subscription.cancel();
    }
    _chatMessageSubscriptions.clear();
    for (final subscription in _chatStateSubscriptions.values) {
      subscription.cancel();
    }
    _chatStateSubscriptions.clear();
    _roomLastTrafficAt.clear();
    _roomLastPingAt.clear();
    _mucDefaultConfigSent.clear();
    _blockingHandlerRegistered = false;
    _selfVcardPhotoHash = '';
    _selfVcardPhotoKnown = false;

    _activeChatBareJid = null;
    _currentUserBareJid = null;
    _lastConnectionState = null;
    _hasConnectedSession = false;
    _pendingMessages.clear();
    _chatManager = null;
    if (!preserveCache) {
      _contacts.clear();
      _bookmarks.clear();
      _messages.clear();
      _seededMessageJids.clear();
      _roomMessages.clear();
      _oldestRoomMamIdCursor.clear();
      _oldestRoomMamTimestamp.clear();
      _seededRoomMessageJids.clear();
      _rosterVersion = null;
    }
    _presenceByBareJid.clear();
    _presenceByFullJid.clear();
    _rooms.clear();
    _roomOccupants.clear();
    _roomOccupantRealJids.clear();
    _roomOccupantDetails.clear();
    _roomSelfOccupantIds.clear();
    _lastSeenAt.clear();
    _serverNotFound.clear();
    _chatStates.clear();
    _roomHistoryCutoffAt.clear();
    _lastDisplayedMarkerIdByChat.clear();
    // Re-seed displayed-sync state from storage so that the read cutoff
    // survives reconnects. Without this, the maps would be empty after every
    // reconnect and all groupchat messages would appear unread again.
    _displayedStanzaIdByChat
      ..clear()
      ..addAll(_storage?.loadDisplayedSync() ?? {});
    _displayedSyncPending
      ..clear()
      ..addAll(_storage?.loadDisplayedSyncPending() ?? {});
    _displayedAtByChat
      ..clear()
      ..addAll(_storage?.loadDisplayedSyncTimestamps() ?? {});
    if (!preserveCache) {
      _recentReactionEmojis.clear();
    }
    _lastPingLatency = null;
    _lastPingAt = null;
    _carbonsEnabled = false;
    _csiInactive = false;
    _carbonsRequestId = null;
    _mamCursorStore.clear();
    for (final timer in _mamCatchUpTimers.values) {
      timer.cancel();
    }
    _mamCatchUpTimers.clear();
    _lastGlobalMamSyncAt = null;
    _pepManager = null;
    _encryptionManager = null;
    _pepCapsManager = null;
    _bookmarksManager = null;
    _privacyListsManager = null;
    _jingleManager = null;
    _ibbManager = null;
    for (final session in _fileTransfers.values) {
      session.sink?.close();
    }
    _blockedJids.clear();
    _vcardAvatarBytes.clear();
    _vcardDisplayNames.clear();
    _vcardRequests.clear();
    _vcardUnavailable.clear();
    _fileTransfers.clear();

    try {
      final connection = _connection;
      if (connection != null) {
        try {
          connection.dispose();
        } finally {
          Connection.removeInstance(connection.account);
        }
      }
    } catch (_) {
      // Ignore close errors to keep disconnect resilient.
    } finally {
      _connection = null;
    }
  }

  bool _looksLikeJid(String jid) {
    final parsed = Jid.fromFullJid(jid);
    if (!parsed.isValid()) {
      return false;
    }
    return _hasValidBareJidStructure(parsed.userAtDomain);
  }

  bool _hasValidBareJidStructure(String bareJid) {
    final trimmed = bareJid.trim();
    if (trimmed.isEmpty || trimmed.contains(' ')) {
      return false;
    }
    final atIndex = trimmed.indexOf('@');
    if (atIndex <= 0 || atIndex != trimmed.lastIndexOf('@')) {
      return false;
    }
    final local = trimmed.substring(0, atIndex);
    final domain = trimmed.substring(atIndex + 1);
    if (local.isEmpty ||
        domain.isEmpty ||
        domain.startsWith('.') ||
        domain.endsWith('.') ||
        domain.contains('..')) {
      return false;
    }
    return true;
  }

  String _domainFromBareJid(String bareJid) {
    final parts = bareJid.split('@');
    return parts.length == 2 ? parts[1] : '';
  }

  String _bareJid(String jid) {
    final trimmed = jid.trim();
    final parsed = Jid.fromFullJid(trimmed);
    if (parsed.domain.isNotEmpty) {
      return parsed.userAtDomain;
    }
    final slashIndex = trimmed.indexOf('/');
    return (slashIndex == -1 ? trimmed : trimmed.substring(0, slashIndex))
        .toLowerCase();
  }

  String _mamScopeKey(String bareJid, {required bool isRoom}) {
    final normalized = _bareJid(bareJid);
    return isRoom ? 'room:$normalized' : normalized;
  }

  bool _isMamCatchUpComplete(String bareJid, {required bool isRoom}) {
    final scopeKey = _mamScopeKey(bareJid, isRoom: isRoom);
    return _mamCursorStore.isCatchUpComplete(scopeKey);
  }

  void _markMamCatchUpStarted(String bareJid, {required bool isRoom}) {
    final normalized = _bareJid(bareJid);
    final scopeKey = _mamScopeKey(normalized, isRoom: isRoom);
    // A new catch-up is starting for this scope: until it completes again,
    // only ids confirmed by an actual MAM result may advance the persisted
    // cursor (see _bumpScopeLastMamId) - trusted-but-unconfirmed live ids
    // must not shift it forward while a catch-up is in flight.
    _setScopeCatchUpComplete(scopeKey, false);
    final displayedId = _displayedStanzaIdByChat[normalized];
    if (displayedId == null || displayedId.isEmpty) {
      _mamCursorStore.clearCatchUpPending(scopeKey);
      return;
    }
    if (_displayedAtByChat.containsKey(normalized)) {
      _mamCursorStore.clearCatchUpPending(scopeKey);
      return;
    }
    _mamCursorStore.markCatchUpPending(scopeKey);
  }

  void _markMamCatchUpCompleted(String bareJid, {required bool isRoom}) {
    final scopeKey = _mamScopeKey(bareJid, isRoom: isRoom);
    if (_mamCursorStore.clearCatchUpPending(scopeKey)) {
      notifyListeners();
    }
    _setScopeCatchUpComplete(scopeKey, true);
  }

  void _setScopeCatchUpComplete(String scopeKey, bool complete) {
    final changed = complete
        ? _scopeCatchUpComplete.add(scopeKey)
        : _scopeCatchUpComplete.remove(scopeKey);
    if (changed) {
      _storage?.storeMamCatchUpCompleteScopes(
        Set<String>.from(_scopeCatchUpComplete),
      );
    }
  }

  /// Advances the persisted "latest confirmed mam-id" cursor for [scopeKey]
  /// (see _mamScopeKey), used to resume catch-up correctly across a
  /// disconnect or crash.
  ///
  /// [fromMamResult] must be true when [mamId] came from an actual MAM
  /// `<result>` (initial/catch-up/backfill), and false when it is only a
  /// trusted-but-unconfirmed id attached to a live message (e.g. a room's
  /// XEP-0359 stanza-id, trusted ahead of a MAM result per the spec
  /// guarantee - see doc/mam-sync.md). Live ids are only allowed to
  /// advance the cursor once catch-up for this scope has completed in the
  /// current session; otherwise a live message with a later timestamp than
  /// an in-flight catch-up batch could shift the cursor past messages the
  /// catch-up hasn't fetched yet, causing them to be skipped permanently.
  void _bumpScopeLastMamId(
    String scopeKey,
    String? mamId, {
    required bool fromMamResult,
  }) {
    if (mamId == null || mamId.isEmpty) {
      return;
    }
    if (!fromMamResult && !_scopeCatchUpComplete.contains(scopeKey)) {
      return;
    }
    final current = _scopeLastMamId[scopeKey];
    if (current != null && current.compareTo(mamId) >= 0) {
      return;
    }
    _scopeLastMamId[scopeKey] = mamId;
    _storage?.storeMamLastIds(Map<String, String>.from(_scopeLastMamId));
  }

  String _callPeerKeyForJid(String jid) {
    final parsed = Jid.fromFullJid(jid);
    final bare = _bareJid(parsed.userAtDomain);
    final resource = parsed.resource;
    if (resource != null &&
        resource.isNotEmpty &&
        _mujiSessions.containsKey(bare)) {
      return '$bare/$resource';
    }
    return bare;
  }

  bool _isMujiParticipantJid(String jid) {
    final parsed = Jid.fromFullJid(jid);
    final resource = parsed.resource;
    if (resource == null || resource.isEmpty) {
      return false;
    }
    final bare = _bareJid(parsed.userAtDomain);
    return _mujiSessions.containsKey(bare);
  }

  bool _isTerminalError(XmppConnectionState state) {
    return state == XmppConnectionState.AuthenticationFailure ||
        state == XmppConnectionState.AuthenticationNotSupported ||
        state == XmppConnectionState.StartTlsFailed;
  }

  String _connectionErrorMessage(XmppConnectionState state) {
    switch (state) {
      case XmppConnectionState.AuthenticationFailure:
        return 'Authentication failed.';
      case XmppConnectionState.AuthenticationNotSupported:
        return 'Authentication not supported.';
      case XmppConnectionState.StartTlsFailed:
        return 'StartTLS failed.';
      case XmppConnectionState.ForcefullyClosed:
      case XmppConnectionState.Closed:
        return 'Connection closed.';
      default:
        return 'Connection error.';
    }
  }

  void _sendInitialPresence() {
    _sendPresence(_selfPresence);
  }

  void _primeSelfVcardHash() {
    final selfBareJid = _currentUserBareJid;
    if (selfBareJid == null || selfBareJid.isEmpty) {
      return;
    }
    final state = _vcardAvatarState[selfBareJid];
    if (state == _vcardNoAvatar) {
      _selfVcardPhotoHash = '';
      _selfVcardPhotoKnown = true;
      return;
    }
    if (state != null && state.isNotEmpty) {
      _selfVcardPhotoHash = normalizeVcardPhotoHash(state);
      _selfVcardPhotoKnown = true;
      return;
    }
    final bytes = _vcardAvatarBytes[selfBareJid];
    if (bytes != null && bytes.isNotEmpty) {
      vcardPhotoHash(bytes).then((hash) {
        _selfVcardPhotoHash = hash;
        _selfVcardPhotoKnown = true;
      });
    }
  }

  void _sendPresence(PresenceData presence) {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    debugPrint(
      'XMPP sending presence ${presence.showElement} ${presence.status ?? ''}',
    );
    final stanza = PresenceStanza();
    stanza.show = presence.showElement;
    stanza.status = presence.status;
    stanza.addChild(_buildCapsElement());
    stanza.addChild(_buildVcardUpdateElement());
    connection.writeStanza(stanza);
    _sendDirectedPresenceToJoinedRooms();
  }

  XmppElement _buildCapsElement() {
    final caps = XmppElement()..name = 'c';
    caps.addAttribute(
      XmppAttribute('xmlns', 'http://jabber.org/protocol/caps'),
    );
    caps.addAttribute(XmppAttribute('hash', _capsHash));
    caps.addAttribute(XmppAttribute('node', _capsNode));
    caps.addAttribute(XmppAttribute('ver', _capsVerValue()));
    return caps;
  }

  XmppElement _buildVcardUpdateElement() {
    final update = XmppElement()..name = 'x';
    update.addAttribute(XmppAttribute('xmlns', 'vcard-temp:x:update'));
    final hash = normalizeVcardPhotoHash(_selfVcardPhotoHash);
    if (hash.isNotEmpty || _selfVcardPhotoKnown) {
      final photo = XmppElement()..name = 'photo';
      if (hash.isNotEmpty) {
        photo.textValue = hash;
      }
      update.addChild(photo);
    }
    return update;
  }

  void _sendDirectedPresenceToJoinedRooms() {
    final selfBareJid = _currentUserBareJid;
    if (selfBareJid == null) {
      return;
    }
    for (final entry in _rooms.values) {
      if (entry.joined && entry.nick != null && entry.nick!.isNotEmpty) {
        _sendDirectedPresenceToRoom(entry.roomJid, entry.nick!);
      }
    }
  }

  void _sendDirectedPresenceToRoom(String roomJid, String nick) {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final stanza = PresenceStanza();
    stanza.toJid = Jid.fromFullJid('${_bareJid(roomJid)}/$nick');
    stanza.show = _selfPresence.showElement;
    stanza.status = _selfPresence.status;
    stanza.addChild(_buildCapsElement());
    stanza.addChild(_buildVcardUpdateElement());
    connection.writeStanza(stanza);
  }

  String _capsVerValue() {
    final cached = _capsVer;
    if (cached != null) {
      return cached;
    }
    final buffer = StringBuffer();
    final identities =
        SERVICE_DISCOVERY_IDENTITIES.map((identity) {
          return [
            identity['category'] ?? '',
            identity['type'] ?? '',
            identity['lang'] ?? '',
            identity['name'] ?? '',
          ];
        }).toList()..sort((a, b) {
          for (var i = 0; i < 4; i += 1) {
            final cmp = a[i].compareTo(b[i]);
            if (cmp != 0) {
              return cmp;
            }
          }
          return 0;
        });
    for (final identity in identities) {
      buffer.write(identity[0]);
      buffer.write('/');
      buffer.write(identity[1]);
      buffer.write('/');
      buffer.write(identity[2]);
      buffer.write('/');
      buffer.write(identity[3]);
      buffer.write('<');
    }
    final features = List<String>.from(SERVICE_DISCOVERY_SUPPORT_LIST)..sort();
    for (final feature in features) {
      buffer.write(feature);
      buffer.write('<');
    }
    final hash = Sha1().toSync().hashSync(utf8.encode(buffer.toString()));
    final ver = base64Encode(hash.bytes);
    _capsVer = ver;
    return ver;
  }

  void _applyClientState() {
    if (_csiOverrideMode == CsiOverrideMode.inactive) {
      _sendClientState(active: false);
      _csiIdleTimer?.cancel();
      _csiIdleTimer = null;
      return;
    }
    if (_csiOverrideMode == CsiOverrideMode.active) {
      _sendClientState(active: true);
      _csiIdleTimer?.cancel();
      _csiIdleTimer = null;
      return;
    }
    if (_backgroundMode) {
      _sendClientState(active: false);
      _csiIdleTimer?.cancel();
      _csiIdleTimer = null;
      return;
    }
    _sendClientState(active: true);
    _scheduleCsiIdle();
  }

  void _scheduleCsiIdle() {
    if (_csiOverrideMode != CsiOverrideMode.auto) {
      return;
    }
    _csiIdleTimer?.cancel();
    _csiIdleTimer = Timer(_keepaliveTuning.csiIdleDelay, () {
      _sendClientState(active: false);
    });
  }

  void _sendClientState({required bool active}) {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    if (active == !_csiInactive) {
      return;
    }
    final nonza = Nonza();
    nonza.name = active ? 'active' : 'inactive';
    nonza.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:csi:0'));
    connection.writeNonza(nonza);
    _csiInactive = !active;
  }

  void _requestCarbons() {
    final connection = _connection;
    if (connection == null || _carbonsRequestId != null || _carbonsEnabled) {
      return;
    }
    final id = AbstractStanza.getRandomId();
    final iqStanza = IqStanza(id, IqStanzaType.SET);
    iqStanza.addAttribute(XmppAttribute('xmlns', 'jabber:client'));
    final enable = XmppElement();
    enable.name = 'enable';
    enable.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:carbons:2'));
    iqStanza.addChild(enable);
    _carbonsRequestId = id;
    connection.writeStanza(iqStanza);
  }

  void _requestMamOnOpen(String bareJid) {
    final normalized = _bareJid(bareJid);
    final existingMessages = _messages[normalized];
    if (existingMessages == null || existingMessages.isEmpty) {
      _requestMamInitial(normalized);
    }
    // Existing chats are caught up during connection recovery and receive
    // live messages thereafter; selecting one must not restart that sync.
  }

  void _requestMamInitial(String bareJid) {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final mam = connection.getMamModule();
    if (!mam.enabled) {
      return;
    }
    final normalized = _bareJid(bareJid);
    final existingMessages = _messages[normalized];
    _mamCoordinator.requestDmInitial(
      bareJid: normalized,
      hasMessages: existingMessages != null && existingMessages.isNotEmpty,
    );
  }

  void _startMamCatchUp(String bareJid, {required bool isRoom}) {
    _markMamCatchUpStarted(bareJid, isRoom: isRoom);
    _runMamCatchUpStep(bareJid, isRoom: isRoom);
  }

  void _runMamCatchUpStep(
    String bareJid, {
    required bool isRoom,
    bool continuation = false,
  }) {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final mam = connection.getMamModule();
    if (!mam.enabled) {
      return;
    }
    final normalized = _bareJid(bareJid);
    final scopeKey = _mamScopeKey(normalized, isRoom: isRoom);
    // On the very first (non-continuation) step right after a room join,
    // prefer the pre-join snapshot over the live-updated cursor, so the
    // catch-up request is anchored to what we knew before joining (see
    // joinRoom). Any overlap with live messages seen since is resolved by
    // the normal de-dupe logic. The snapshot is consumed once here.
    final joinCursor = (isRoom && !continuation)
        ? _roomJoinMamCursor.remove(normalized)
        : null;
    // Prefer the persisted per-scope cursor (see _bumpScopeLastMamId) so a
    // disconnect or crash mid-catch-up resumes from exactly where it left
    // off, falling back to the value derived from the message cache when
    // no persisted cursor is recorded yet (e.g. before this feature
    // existed, or scopes never previously confirmed via MAM).
    final derived = isRoom
        ? _latestRoomMamIdFor(normalized)
        : latestMamIdFor(normalized);
    final latest = joinCursor ?? _scopeLastMamId[scopeKey] ?? derived;
    final requestedLatest = _mamCoordinator.requestCatchUpStep(
      bareJid: normalized,
      isRoom: isRoom,
      seeded: isRoom
          ? _seededRoomMessageJids.contains(normalized)
          : _seededMessageJids.contains(normalized),
      latestMamId: latest,
      scopeKey: scopeKey,
      continuation: continuation,
      onFallback: () {
        if (isRoom) {
          _dispatchMamPlan(
            isRoom: true,
            jid: normalized,
            plan: MamQueryPlanner.initial(isRoom: true),
          );
        } else {
          _requestMamInitial(normalized);
        }
      },
    );
    if (requestedLatest == null || requestedLatest.isEmpty) {
      return;
    }
    _mamCatchUpTimers[scopeKey]?.cancel();
    _mamCatchUpTimers[scopeKey] = Timer(const Duration(seconds: 2), () {
      final nextLatest = isRoom
          ? _latestRoomMamIdFor(normalized)
          : latestMamIdFor(normalized);
      if (nextLatest != null &&
          nextLatest.isNotEmpty &&
          nextLatest != requestedLatest) {
        _enqueueRecoveryLaunch(
          RecoveryPriority.messages,
          () => _runMamCatchUpStep(
            normalized,
            isRoom: isRoom,
            continuation: true,
          ),
        );
      } else {
        _mamCatchUpTimers.remove(scopeKey);
        _recoverUnacknowledgedMessages(onlyJid: normalized, onlyRooms: isRoom);
        _finishMamSyncIfIdle();
      }
    });
  }

  void _primeMamSync() {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final mam = connection.getMamModule();
    if (!mam.enabled) {
      return;
    }
    _mamSyncTransaction ??= _startLinkedTransaction(
      'xmpp.mam.sync',
      'xmpp.mam',
      _connectTransaction,
    );
    final now = DateTime.now();
    if (_lastGlobalMamSyncAt != null &&
        now.difference(_lastGlobalMamSyncAt!).inSeconds < 30) {
      return;
    }
    _lastGlobalMamSyncAt = now;

    // R2.1: When we have a global MAM anchor (_lastMamIdSeen), issue a single
    // unified catch-up query against the user's own server archive
    // (`afterId=_lastMamIdSeen`, no `to=` JID). The server returns all missed
    // DM messages across every contact in one paginated stream, which the
    // existing _addMessage routing dispatches to the correct chat by JID.
    // This replaces the O(N) per-chat fan-out with a single O(1) IQ.
    //
    // When _lastMamIdSeen is null (fresh install / first session) we fall back
    // to the per-chat fan-out so each chat still gets its initial tail.
    final anchor = _lastMamIdSeen;
    if (anchor != null && anchor.isNotEmpty) {
      _enqueueRecoveryLaunch(
        RecoveryPriority.messages,
        () => _startUnifiedDmCatchUp(anchor),
      );
    } else {
      // Fallback: no anchor yet — fan out per-chat as before.
      for (final entry in _messages.entries) {
        final bareJid = _bareJid(entry.key);
        if (isBookmark(bareJid)) {
          continue;
        }
        if (entry.value.isEmpty) {
          continue;
        }
        // R2.2: skip the catch-up query when MDS already proves we are
        // caught up to the displayed marker for this chat.
        if (!shouldFetchMamCatchUpForChat(
          displayedStanzaId: _displayedStanzaIdByChat[bareJid],
          latestLocalMamId: latestMamIdFor(bareJid),
          stanzaIdAtLatestMamId: _stanzaIdAtLatestMamId(bareJid, isRoom: false),
        )) {
          continue;
        }
        _enqueueRecoveryLaunch(
          RecoveryPriority.messages,
          () => _startMamCatchUp(bareJid, isRoom: false),
        );
      }
      // The loop above only covers chats that already have at least one
      // locally cached message, so after a cold start (wiped storage, or a
      // roster contact we've never opened a chat with) a contact's archive
      // is otherwise never fetched until the user opens that chat — leaving
      // the roster stuck showing no unread badge/preview even though the
      // contact may have unread messages waiting on the server. Request an
      // initial archive page for every roster contact that has no local
      // messages yet, so their unread state populates as soon as the
      // archive (and any synced MDS read marker) resolves, instead of only
      // on demand.
      for (final contact in _contacts) {
        final bareJid = _bareJid(contact.jid);
        final existingMessages = _messages[bareJid];
        if (existingMessages != null && existingMessages.isNotEmpty) {
          continue;
        }
        _enqueueRecoveryLaunch(
          RecoveryPriority.messages,
          () => _requestMamInitial(bareJid),
        );
      }
    }

    for (final bookmark in _bookmarks) {
      final roomJid = _bareJid(bookmark.jid);
      final roomMessages = _roomMessages[roomJid];
      if (roomMessages == null || roomMessages.isEmpty) {
        _enqueueRecoveryLaunch(
          RecoveryPriority.messages,
          () => _requestRoomMam(roomJid, max: 25, before: ''),
        );
        continue;
      }
      // Always issue room catch-up on reconnect.
      //
      // The displayed marker is per-account (our own marker), not a reliable
      // indicator that there are no newer messages in the MUC archive.
      // Skipping MUC catch-up when marker == latest local stanza-id can miss
      // messages sent while this client was offline.
      _enqueueRecoveryLaunch(
        RecoveryPriority.messages,
        () => _startMamCatchUp(roomJid, isRoom: true),
      );
    }
    _enqueueRecoveryLaunch(RecoveryPriority.messages, _finishMamSyncIfIdle);
  }

  void _scheduleMamRecovery() {
    _primeMamSync();
  }

  void _scheduleVcardRecovery(String bareJid) {
    _enqueueRecoveryLaunch(
      RecoveryPriority.bulk,
      () => _requestVcardDetails(bareJid, preferName: true),
    );
  }

  void _enqueueRecoveryLaunch(
    RecoveryPriority priority,
    void Function() launch,
  ) {
    _recoveryWork.add(priority, () async {
      if (_connectionHealth != ConnectionHealth.healthy) return;
      launch();
      // Keep recovery bursts bounded even when the underlying API reports
      // completion by callback rather than by a Future we can await.
      await Future<void>.delayed(const Duration(milliseconds: 250));
    });
  }

  /// R2.1: Issue a single unified MAM catch-up query against the user's own
  /// server archive, starting after [anchor] (the globally newest MAM id we
  /// have seen). Additional RSM pages are requested until the server marks
  /// the result complete. The RSM `<last>` id is used to advance
  /// [_lastMamIdSeen] so the next session's anchor is up to date.
  ///
  /// The query is built manually so we can capture the IQ id and register an
  /// [IqRouter] response handler — [MessageArchiveManager.queryById] writes
  /// the stanza internally and does not expose the id.
  void _startUnifiedDmCatchUp(String anchor, {String? after}) {
    final connection = _connection;
    if (connection == null) {
      return;
    }

    // Build a core MAM + RSM query. XEP-0313 defines MAM archive IDs as RSM
    // IDs, so the mandatory RSM `after` cursor avoids requiring the optional
    // `urn:xmpp:mam:2#extended` feature for `after-id`.
    final id = AbstractStanza.getRandomId();
    final iq = IqStanza(id, IqStanzaType.SET);
    // No toJid — queries the user's own server archive.

    final query = XmppElement()..name = 'query';
    query.addAttribute(XmppAttribute('xmlns', 'urn:xmpp:mam:2'));
    query.addAttribute(XmppAttribute('queryid', AbstractStanza.getRandomId()));

    // RSM: request up to 50 messages per page.
    final set = XmppElement()..name = 'set';
    set.addAttribute(XmppAttribute('xmlns', 'http://jabber.org/protocol/rsm'));
    final max = XmppElement()
      ..name = 'max'
      ..textValue = '50';
    set.addChild(max);
    final afterElement = XmppElement()
      ..name = 'after'
      ..textValue = after ?? anchor;
    set.addChild(afterElement);
    query.addChild(set);

    iq.addChild(query);

    // Register a response handler so we can advance _lastMamIdSeen once the
    // server returns the <fin> result.
    final router = IqRouter.getInstance(connection);
    router.registerResponseHandler(id, (response) {
      final page = MamFinPage.fromIq(response);
      if (page == null) {
        return;
      }
      final lastId = page.lastId;
      if (lastId != null && lastId.isNotEmpty) {
        _bumpLastMamIdSeen(lastId);
      }
      if (!page.complete && lastId != null && lastId != after) {
        _enqueueRecoveryLaunch(
          RecoveryPriority.messages,
          () => _startUnifiedDmCatchUp(anchor, after: lastId),
        );
      } else if (page.complete) {
        _recoverUnacknowledgedMessages(onlyRooms: false);
      }
    });

    connection.writeStanza(iq);
  }

  void _recoverUnacknowledgedMessages({String? onlyJid, bool? onlyRooms}) {
    final connection = _connection;
    if (connection == null) return;
    final resends = _unackedMessageRecovery.reconcile(
      directMessages: _messages,
      roomMessages: _roomMessages,
      now: DateTime.now,
      onlyJid: onlyJid,
      onlyRooms: onlyRooms,
    );
    if (resends.isEmpty) return;

    for (final resend in resends) {
      final message = resend.message;
      final id = message.messageId!;
      final reply = message.replyToId == null
          ? null
          : ReplyReference(
              id: message.replyToId!,
              toJid: message.replyToJid ?? '',
              fallback: message.replyFallback ?? '',
            );
      final MessageStanza stanza;
      if (message.oobUrl != null && message.oobUrl!.isNotEmpty) {
        final mimeType = message.fileMime;
        final isMedia =
            mimeType != null &&
            (mimeType.startsWith('image/') ||
                mimeType.startsWith('video/') ||
                mimeType.startsWith('audio/'));
        stanza = _buildOobMessageStanza(
          targetJid: resend.jid,
          messageId: id,
          url: message.oobUrl!,
          description: message.oobDescription,
          isRoom: resend.isRoom,
          body: message.body,
          mimeType: mimeType,
          fileSize: message.fileSize,
          disposition: isMedia ? 'inline' : 'attachment',
        );
      } else if (resend.isRoom) {
        stanza = MessageStanza(id, MessageStanzaType.GROUPCHAT)
          ..toJid = Jid.fromFullJid(resend.jid)
          ..body = _buildReplyBody(reply, message.body);
        if (reply != null) {
          stanza.addChild(_buildReplyElement(reply));
          stanza.addChild(
            _buildFallbackElement(
              start: 0,
              end: reply.fallback.runes.length,
              forNamespace: _replyNamespace,
            ),
          );
        }
      } else {
        stanza = _buildChatMessageStanza(
          toBareJid: resend.jid,
          messageId: id,
          body: message.body,
          reply: reply,
        );
      }
      final location = message.location;
      if (location != null) {
        stanza.addChild(location.toXmppElement());
      }
      if (resend.isRoom) {
        _roomMessagePersistor?.call(
          resend.jid,
          List.unmodifiable(_roomMessages[resend.jid]!),
        );
      } else {
        _messagePersistor?.call(
          resend.jid,
          List.unmodifiable(_messages[resend.jid]!),
        );
      }
      connection.writeStanza(stanza);
      Log.i(
        'XmppService',
        'Resent message absent from MAM: chat=${resend.jid} id=$id',
      );
    }
    notifyListeners();
  }

  /// Returns the stanza-id of the message in [bareJid]'s message list whose
  /// MAM id equals the chat's latest MAM id. Used by R2.2 to compare the
  /// displayed marker against the newest local message we have. Returns
  /// null when no local message has both a matching MAM id and a non-empty
  /// stanza-id.
  String? _stanzaIdAtLatestMamId(String bareJid, {required bool isRoom}) {
    final normalized = _bareJid(bareJid);
    final list = isRoom ? _roomMessages[normalized] : _messages[normalized];
    if (list == null || list.isEmpty) {
      return null;
    }
    final latestMamId = isRoom
        ? _latestRoomMamIdFor(normalized)
        : latestMamIdFor(normalized);
    if (latestMamId == null || latestMamId.isEmpty) {
      return null;
    }
    for (final message in list.reversed) {
      if (message.mamId == latestMamId) {
        final sid = message.stanzaId;
        if (sid != null && sid.isNotEmpty) {
          return sid;
        }
        return null;
      }
    }
    return null;
  }

  void _seedVcardAvatars(Map<String, String> base64ByJid) {
    for (final entry in base64ByJid.entries) {
      if (entry.value.trim().isEmpty) {
        continue;
      }
      try {
        _vcardAvatarBytes[entry.key] = base64Decode(entry.value);
      } catch (_) {
        // Ignore invalid cached data.
      }
    }
  }

  void _seedVcardAvatarState(Map<String, String> stateByJid) {
    _vcardAvatarState
      ..clear()
      ..addAll(stateByJid);
  }

  void _requestVcardAvatar(String bareJid) {
    if (_lowBandwidthMode) return;
    _requestVcardDetails(bareJid, preferName: false);
  }

  void _requestVcardDetails(
    String bareJid, {
    required bool preferName,
    String? advertisedHash,
  }) {
    if (_lowBandwidthMode && !preferName) return;
    final connection = _connection;
    final storage = _storage;
    if (connection == null || storage == null) {
      return;
    }
    if (_vcardUnavailable.contains(bareJid)) {
      return;
    }
    if (_vcardRequests.contains(bareJid)) {
      return;
    }
    // R4.1: Skip the IQ entirely when we already have the bytes cached for
    // the advertised photo hash. `preferName == true` callers (e.g. self
    // vCard fetch on Ready, or contact list "show details") bypass the cache
    // because they want the FN/NICKNAME fields, not just the avatar.
    if (!shouldFetchVcardForCache(
      bareJid: bareJid,
      preferName: preferName,
      cachedAvatarBytes: _vcardAvatarBytes,
      cachedAvatarState: _vcardAvatarState,
      advertisedHash: advertisedHash,
    )) {
      return;
    }
    _vcardRequests.add(bareJid);
    final manager = VCardManager.getInstance(connection);
    manager
        .getVCardFor(Jid.fromFullJid(bareJid))
        .then((vcard) async {
          _vcardRequests.remove(bareJid);
          if (vcard is InvalidVCard) {
            _vcardUnavailable.add(bareJid);
            return;
          }
          _vcardUnavailable.remove(bareJid);
          _storeVcardDisplayName(bareJid, vcardDisplayName(vcard));
          _applyVcardToContact(bareJid, vcard, preferName: preferName);
          final bytes = vcard.imageData;
          if (bytes is List<int> && bytes.isNotEmpty) {
            final data = base64Encode(bytes);
            _vcardAvatarBytes[bareJid] = Uint8List.fromList(bytes);
            storage.storeVcardAvatar(bareJid, data);
            final hash = await vcardPhotoHash(Uint8List.fromList(bytes));
            _vcardAvatarState[bareJid] = hash;
            storage.storeVcardAvatarState(bareJid, hash);
            notifyListeners();
          } else {
            _vcardAvatarBytes.remove(bareJid);
            _vcardAvatarState[bareJid] = _vcardNoAvatar;
            storage.storeVcardAvatarState(bareJid, _vcardNoAvatar);
            storage.removeVcardAvatar(bareJid);
            notifyListeners();
          }
        })
        .catchError((_) {
          _vcardRequests.remove(bareJid);
        });
  }

  void _storeVcardDisplayName(String bareJid, String name) {
    final normalizedName = name.trim();
    if (normalizedName.isEmpty) {
      return;
    }
    final existing = _vcardDisplayNames[bareJid];
    if (existing == normalizedName) {
      return;
    }
    _vcardDisplayNames[bareJid] = normalizedName;
    notifyListeners();
  }

  void _applyVcardToContact(
    String bareJid,
    VCard vcard, {
    required bool preferName,
  }) {
    if (!preferName) {
      return;
    }
    final name = vcardDisplayName(vcard);
    if (name.isEmpty) {
      return;
    }
    final index = _contacts.indexWhere((entry) => entry.jid == bareJid);
    if (index == -1) {
      return;
    }
    final existing = _contacts[index];
    if (existing.name != null && existing.name!.trim().isNotEmpty) {
      return;
    }
    _contacts[index] = existing.copyWith(name: name);
    _contacts.sort((a, b) => a.displayName.compareTo(b.displayName));
    notifyListeners();
    _rosterPersistor?.call(List.unmodifiable(_contacts));
  }

  void _handleVcardPresenceUpdate(PresenceStanza stanza) {
    final bareJid = _vcardJidFromPresence(stanza);
    final storage = _storage;
    if (bareJid == null || bareJid.isEmpty || storage == null) {
      return;
    }
    final update = stanza.children.firstWhere(
      (child) =>
          child.name == 'x' &&
          child.getAttribute('xmlns')?.value == 'vcard-temp:x:update',
      orElse: () => XmppElement(),
    );
    if (update.name != 'x') {
      return;
    }
    _vcardUnavailable.remove(bareJid);
    final photo = update.getChild('photo');
    final hash = normalizeVcardPhotoHash(photo?.textValue ?? '');
    final existing = _vcardAvatarState[bareJid];
    if (hash.isEmpty) {
      if (existing != _vcardNoAvatar) {
        _vcardAvatarState[bareJid] = _vcardNoAvatar;
        _vcardAvatarBytes.remove(bareJid);
        _vcardRequests.remove(bareJid);
        storage.storeVcardAvatarState(bareJid, _vcardNoAvatar);
        storage.removeVcardAvatar(bareJid);
        notifyListeners();
      }
      return;
    }
    // The centralised guard inside `_requestVcardDetails` (R4.1) handles the
    // "same hash & bytes already cached" case by short-circuiting. Pass the
    // advertised hash so the guard can compare it against the previously
    // recorded hash and refetch when they differ.
    //
    // We only clear the in-flight dedup entry (`_vcardRequests`) when the
    // advertised hash genuinely differs from what we already have recorded,
    // i.e. when a fetch already in flight for the *old* hash would not
    // satisfy this update anyway. A burst of presence stanzas advertising
    // the *same* hash (e.g. every MUC occupant's presence resent after a
    // reconnect) must not reset the guard, or each one would race past the
    // "already requesting" check and fire a duplicate vCard GET for the
    // same JID/hash within milliseconds of each other.
    if (hash != existing) {
      _vcardRequests.remove(bareJid);
    }
    _requestVcardDetails(bareJid, preferName: false, advertisedHash: hash);
  }

  Future<String?> updateSelfVcard({
    required String displayName,
    Uint8List? avatarBytes,
    String? avatarMimeType,
    bool clearAvatar = false,
  }) async {
    final connection = _connection;
    final storage = _storage;
    final selfBareJid = _currentUserBareJid;
    if (connection == null || storage == null || selfBareJid == null) {
      return 'Not connected.';
    }
    final name = displayName.trim();
    final bytes = clearAvatar ? null : avatarBytes;
    final vcard = buildVcardElement(
      displayName: name,
      avatarBytes: bytes,
      avatarMimeType: avatarMimeType,
    );
    final iq = IqStanza(AbstractStanza.getRandomId(), IqStanzaType.SET);
    iq.toJid = Jid.fromFullJid(selfBareJid);
    iq.addChild(vcard);
    final result = await _sendIqAndAwait(iq);
    if (result?.type != IqStanzaType.RESULT) {
      return 'Failed to publish vCard.';
    }
    if (name.isNotEmpty) {
      _applySelfDisplayName(name);
    }
    if (bytes != null && bytes.isNotEmpty) {
      final hash = await vcardPhotoHash(bytes);
      final normalizedHash = normalizeVcardPhotoHash(hash);
      _selfVcardPhotoHash = normalizedHash;
      _selfVcardPhotoKnown = true;
      _vcardAvatarBytes[selfBareJid] = bytes;
      storage.storeVcardAvatar(selfBareJid, base64Encode(bytes));
      _vcardAvatarState[selfBareJid] = normalizedHash;
      storage.storeVcardAvatarState(selfBareJid, normalizedHash);
    } else if (clearAvatar) {
      _selfVcardPhotoHash = '';
      _selfVcardPhotoKnown = true;
      _vcardAvatarBytes.remove(selfBareJid);
      _vcardAvatarState[selfBareJid] = _vcardNoAvatar;
      storage.storeVcardAvatarState(selfBareJid, _vcardNoAvatar);
      storage.removeVcardAvatar(selfBareJid);
    }
    _sendPresence(_selfPresence);
    notifyListeners();
    return null;
  }

  void _applySelfDisplayName(String name) {
    final selfBareJid = _currentUserBareJid;
    if (selfBareJid == null) {
      return;
    }
    final index = _contacts.indexWhere((entry) => entry.jid == selfBareJid);
    if (index == -1) {
      _contacts.add(ContactEntry(jid: selfBareJid, name: name));
    } else {
      final existing = _contacts[index];
      _contacts[index] = existing.copyWith(name: name);
    }
    _contacts.sort((a, b) => a.displayName.compareTo(b.displayName));
    _rosterPersistor?.call(List.unmodifiable(_contacts));
  }

  String? _vcardJidFromPresence(PresenceStanza stanza) {
    final from = stanza.fromJid;
    if (from == null) {
      return null;
    }
    XmppElement? mucUser;
    for (final child in stanza.children) {
      if (child.name == 'x' &&
          child.getAttribute('xmlns')?.value ==
              'http://jabber.org/protocol/muc#user') {
        mucUser = child;
        break;
      }
    }
    if (mucUser != null) {
      final realJid = mucUser.getChild('item')?.getAttribute('jid')?.value;
      if (realJid != null && realJid.isNotEmpty) {
        // Non-anonymous MUC: use the real bare JID.
        return Jid.fromFullJid(realJid).userAtDomain;
      }
      // Anonymous/semi-anonymous MUC: the real JID is hidden. Use the full
      // occupant JID (room@conference/nick) so we can still fetch and cache
      // the vCard under a stable per-occupant key.
      final resource = from.resource;
      if (resource == null || resource.isEmpty) {
        return null;
      }
      return from.fullJid;
    }
    return from.userAtDomain;
  }

  void _sendMucDefaultConfig(String roomJid) {
    final connection = _connection;
    if (connection == null) {
      return;
    }
    final iq = buildMucDefaultConfigIq(roomJid);
    connection.writeStanza(iq);
  }
}

/// Ephemeral transport outcomes keyed by coarse connectivity type (for
/// example `wifi` or `mobile`). No SSID, address, or location is retained.
class TransportAcquisitionHealth {
  int _tcpWins = 0;
  int _quicWins = 0;

  Duration get quicHeadStart => _tcpWins >= 2 && _tcpWins > _quicWins
      ? const Duration(seconds: 15)
      : const Duration(seconds: 12);

  void recordWinner(bool quic) {
    if (quic) {
      _quicWins++;
    } else {
      _tcpWins++;
    }
  }
}

class _FileTransferSession {
  _FileTransferSession({
    required this.sid,
    required this.peerBareJid,
    required this.ibbSid,
    required this.blockSize,
    required this.fileName,
    required this.fileSize,
    required this.incoming,
    this.fileMime,
    this.bytes,
  });

  factory _FileTransferSession.incoming({
    required String sid,
    required String peerBareJid,
    required String ibbSid,
    required int blockSize,
    required String fileName,
    required int fileSize,
    String? fileMime,
  }) {
    return _FileTransferSession(
      sid: sid,
      peerBareJid: peerBareJid,
      ibbSid: ibbSid,
      blockSize: blockSize,
      fileName: fileName,
      fileSize: fileSize,
      fileMime: fileMime,
      incoming: true,
    );
  }

  factory _FileTransferSession.outgoing({
    required String sid,
    required String peerBareJid,
    required String ibbSid,
    required int blockSize,
    required String fileName,
    required int fileSize,
    String? fileMime,
    required Uint8List bytes,
  }) {
    return _FileTransferSession(
      sid: sid,
      peerBareJid: peerBareJid,
      ibbSid: ibbSid,
      blockSize: blockSize,
      fileName: fileName,
      fileSize: fileSize,
      fileMime: fileMime,
      incoming: false,
      bytes: bytes,
    );
  }

  final String sid;
  final String peerBareJid;
  final String ibbSid;
  int blockSize;
  final String fileName;
  final int fileSize;
  final String? fileMime;
  final bool incoming;
  final Uint8List? bytes;
  int bytesTransferred = 0;
  String? savePath;
  IOSink? sink;
}

class _CallStatsTracker {
  DateTime? lastSampleAt;
  int? lastOutboundBytes;
  int? lastInboundBytes;
  int? lastPacketsLost;
  int? lastPacketsReceived;
  int? videoBitrateTargetBps;
  double? lastLocalAudioEnergy;
  double? lastLocalSamplesDuration;
  double? lastRemoteAudioEnergy;
  double? lastRemoteSamplesDuration;
}

enum _JingleFileSendStatus { ok, unsupported, failed }

class _JingleFileSendResult {
  const _JingleFileSendResult(this.status, [this.error]);

  final _JingleFileSendStatus status;
  final String? error;
}
