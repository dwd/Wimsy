import 'package:shared_preferences/shared_preferences.dart';

import '../models/keepalive_tuning.dart';

/// Centralises all [SharedPreferences] access for Wimsy.
///
/// Construct once at app startup via [PreferencesService.load] and pass the
/// instance down to widgets that need it.  All preference key strings live
/// here so there is a single source of truth.
class PreferencesService {
  PreferencesService._(this._prefs);

  /// Loads [SharedPreferences] and returns a ready-to-use [PreferencesService].
  static Future<PreferencesService> load() async {
    final prefs = await SharedPreferences.getInstance();
    return PreferencesService._(prefs);
  }

  final SharedPreferences _prefs;

  // ── Key constants ──────────────────────────────────────────────────────────

  static const _sentryOptInKey = 'sentry_opt_in';
  static const _pinIgnoredKey = 'wimsy_pin_ignored';
  static const _lastJidKey = 'wimsy_last_jid';
  static const _audioInputKey = 'wimsy_audio_input';
  static const _videoInputKey = 'wimsy_video_input';
  static const _lowBandwidthModeKey = 'wimsy_low_bandwidth_mode';
  static const _batteryOptimizationPromptShownKey =
      'wimsy_battery_optimization_prompt_shown';
  static const _locationSharingActiveKey = 'wimsy_location_sharing_active';
  static const _pushNotificationsEnabledKey =
      'wimsy_push_notifications_enabled';

  // ── Sentry opt-in ──────────────────────────────────────────────────────────

  bool get sentryOptIn => _prefs.getBool(_sentryOptInKey) ?? false;

  Future<void> setSentryOptIn(bool value) =>
      _prefs.setBool(_sentryOptInKey, value);

  // ── PIN screen ─────────────────────────────────────────────────────────────

  bool get pinIgnored => _prefs.getBool(_pinIgnoredKey) ?? false;

  Future<void> setPinIgnored(bool value) =>
      _prefs.setBool(_pinIgnoredKey, value);

  // ── Last signed-in JID ─────────────────────────────────────────────────────

  String? get lastJid => _prefs.getString(_lastJidKey);

  Future<void> setLastJid(String jid) => _prefs.setString(_lastJidKey, jid);

  // ── Media device preferences ───────────────────────────────────────────────

  String? get audioInputId => _prefs.getString(_audioInputKey);

  Future<void> setAudioInputId(String deviceId) =>
      _prefs.setString(_audioInputKey, deviceId);

  String? get videoInputId => _prefs.getString(_videoInputKey);

  Future<void> setVideoInputId(String deviceId) =>
      _prefs.setString(_videoInputKey, deviceId);

  bool get lowBandwidthMode => _prefs.getBool(_lowBandwidthModeKey) ?? false;

  Future<void> setLowBandwidthMode(bool value) =>
      _prefs.setBool(_lowBandwidthModeKey, value);

  // ── Background service battery optimization prompt ────────────────────────
  //
  // Tracks whether we've already asked the user to exclude Wimsy from
  // battery optimization, so we only ask once (the OS dialog shown by
  // `requestIgnoreBatteryOptimization()` is intrusive and must not reappear
  // on every app launch/service restart).

  bool get batteryOptimizationPromptShown =>
      _prefs.getBool(_batteryOptimizationPromptShownKey) ?? false;

  Future<void> setBatteryOptimizationPromptShown(bool value) =>
      _prefs.setBool(_batteryOptimizationPromptShownKey, value);

  // ── Continuous location sharing ───────────────────────────────────────────
  //
  // Whether the user last turned on continuous XEP-0080 location sharing
  // (see `_locationSharingDialog` in `main.dart`). `startContinuousLocationSharing`
  // only re-publishes while the app process is alive, so this flag is what
  // lets the periodic background housekeeping task (see
  // `lib/background/housekeeping.dart`) know whether it should refresh the
  // shared location after the OS wakes the app up from a killed state.

  bool get locationSharingActive =>
      _prefs.getBool(_locationSharingActiveKey) ?? false;

  Future<void> setLocationSharingActive(bool value) =>
      _prefs.setBool(_locationSharingActiveKey, value);

  // ── Push notifications (XEP-0357) ─────────────────────────────────────────
  //
  // Whether the user has opted in to XEP-0357 push notifications. Defaults
  // to off since there is no bundled push token backend (e.g. FCM) wired
  // in by default -- see `lib/xmpp/push_notifications.dart`.

  bool get pushNotificationsEnabled =>
      _prefs.getBool(_pushNotificationsEnabledKey) ?? false;

  Future<void> setPushNotificationsEnabled(bool value) =>
      _prefs.setBool(_pushNotificationsEnabledKey, value);

  // ── Keepalive/ping/reconnect timer tuning ─────────────────────────────────
  //
  // Each duration is stored as its millisecond count so the values can be
  // edited from a control panel without needing a custom Hive adapter. The
  // jitter ratio is the only non-duration field and is stored as a double.

  static const _smAckIntervalForegroundMsKey = 'keepalive_sm_ack_fg_ms';
  static const _smAckIntervalBackgroundMsKey = 'keepalive_sm_ack_bg_ms';
  static const _pingIntervalForegroundMsKey = 'keepalive_ping_fg_ms';
  static const _pingIntervalBackgroundMsKey = 'keepalive_ping_bg_ms';
  static const _pendingAckRequestDelayMsKey = 'keepalive_pending_ack_delay_ms';
  static const _keepaliveMaxTimeoutMsKey = 'keepalive_max_timeout_ms';
  static const _mucSelfPingIdleMsKey = 'keepalive_muc_self_ping_idle_ms';
  static const _mucSelfPingCheckIntervalMsKey =
      'keepalive_muc_self_ping_check_interval_ms';
  static const _mucSelfPingTimeoutMsKey = 'keepalive_muc_self_ping_timeout_ms';
  static const _csiIdleDelayMsKey = 'keepalive_csi_idle_delay_ms';
  static const _connectRetryDelayMsKey = 'keepalive_connect_retry_delay_ms';
  static const _reconnectBaseDelayMsKey = 'keepalive_reconnect_base_delay_ms';
  static const _reconnectMaxDelayMsKey = 'keepalive_reconnect_max_delay_ms';
  static const _reconnectJitterRatioKey = 'keepalive_reconnect_jitter_ratio';
  static const _quicPingIntervalDefaultMsKey =
      'keepalive_quic_ping_interval_default_ms';
  static const _quicPingIntervalMinFloorMsKey =
      'keepalive_quic_ping_interval_min_floor_ms';
  static const _outgoingCallTimeoutMsKey = 'keepalive_outgoing_call_timeout_ms';
  static const _incomingCallTimeoutMsKey = 'keepalive_incoming_call_timeout_ms';
  static const _callStatsIntervalMsKey = 'keepalive_call_stats_interval_ms';
  static const _livenessMinimumDeadlineMsKey =
      'keepalive_liveness_minimum_deadline_ms';
  static const _livenessHighLossDeadlineMsKey =
      'keepalive_liveness_high_loss_deadline_ms';
  static const _livenessMaximumDeadlineForegroundMsKey =
      'keepalive_liveness_maximum_deadline_fg_ms';
  static const _livenessMaximumDeadlineBackgroundMsKey =
      'keepalive_liveness_maximum_deadline_bg_ms';
  static const _livenessFailuresBeforeDeadKey =
      'keepalive_liveness_failures_before_dead';

  Duration _durationOrDefault(String key, Duration fallback) {
    final ms = _prefs.getInt(key);
    return ms == null ? fallback : Duration(milliseconds: ms);
  }

  /// The currently persisted keepalive tuning, falling back to
  /// [KeepaliveTuning.defaults] for any value that has never been set.
  KeepaliveTuning get keepaliveTuning {
    const d = KeepaliveTuning.defaults;
    return KeepaliveTuning(
      smAckIntervalForeground: _durationOrDefault(
        _smAckIntervalForegroundMsKey,
        d.smAckIntervalForeground,
      ),
      smAckIntervalBackground: _durationOrDefault(
        _smAckIntervalBackgroundMsKey,
        d.smAckIntervalBackground,
      ),
      pingIntervalForeground: _durationOrDefault(
        _pingIntervalForegroundMsKey,
        d.pingIntervalForeground,
      ),
      pingIntervalBackground: _durationOrDefault(
        _pingIntervalBackgroundMsKey,
        d.pingIntervalBackground,
      ),
      pendingAckRequestDelay: _durationOrDefault(
        _pendingAckRequestDelayMsKey,
        d.pendingAckRequestDelay,
      ),
      keepaliveMaxTimeout: _durationOrDefault(
        _keepaliveMaxTimeoutMsKey,
        d.keepaliveMaxTimeout,
      ),
      mucSelfPingIdle: _durationOrDefault(
        _mucSelfPingIdleMsKey,
        d.mucSelfPingIdle,
      ),
      mucSelfPingCheckInterval: _durationOrDefault(
        _mucSelfPingCheckIntervalMsKey,
        d.mucSelfPingCheckInterval,
      ),
      mucSelfPingTimeout: _durationOrDefault(
        _mucSelfPingTimeoutMsKey,
        d.mucSelfPingTimeout,
      ),
      csiIdleDelay: _durationOrDefault(_csiIdleDelayMsKey, d.csiIdleDelay),
      connectRetryDelay: _durationOrDefault(
        _connectRetryDelayMsKey,
        d.connectRetryDelay,
      ),
      reconnectBaseDelay: _durationOrDefault(
        _reconnectBaseDelayMsKey,
        d.reconnectBaseDelay,
      ),
      reconnectMaxDelay: _durationOrDefault(
        _reconnectMaxDelayMsKey,
        d.reconnectMaxDelay,
      ),
      reconnectJitterRatio:
          _prefs.getDouble(_reconnectJitterRatioKey) ?? d.reconnectJitterRatio,
      quicPingIntervalDefault: _durationOrDefault(
        _quicPingIntervalDefaultMsKey,
        d.quicPingIntervalDefault,
      ),
      quicPingIntervalMinFloor: _durationOrDefault(
        _quicPingIntervalMinFloorMsKey,
        d.quicPingIntervalMinFloor,
      ),
      outgoingCallTimeout: _durationOrDefault(
        _outgoingCallTimeoutMsKey,
        d.outgoingCallTimeout,
      ),
      incomingCallTimeout: _durationOrDefault(
        _incomingCallTimeoutMsKey,
        d.incomingCallTimeout,
      ),
      callStatsInterval: _durationOrDefault(
        _callStatsIntervalMsKey,
        d.callStatsInterval,
      ),
      livenessMinimumDeadline: _durationOrDefault(
        _livenessMinimumDeadlineMsKey,
        d.livenessMinimumDeadline,
      ),
      livenessHighLossDeadline: _durationOrDefault(
        _livenessHighLossDeadlineMsKey,
        d.livenessHighLossDeadline,
      ),
      livenessMaximumDeadlineForeground: _durationOrDefault(
        _livenessMaximumDeadlineForegroundMsKey,
        d.livenessMaximumDeadlineForeground,
      ),
      livenessMaximumDeadlineBackground: _durationOrDefault(
        _livenessMaximumDeadlineBackgroundMsKey,
        d.livenessMaximumDeadlineBackground,
      ),
      livenessFailuresBeforeDead:
          _prefs.getInt(_livenessFailuresBeforeDeadKey) ??
          d.livenessFailuresBeforeDead,
    );
  }

  /// Persists [tuning], replacing any previously stored values.
  Future<void> setKeepaliveTuning(KeepaliveTuning tuning) async {
    await Future.wait([
      _prefs.setInt(
        _smAckIntervalForegroundMsKey,
        tuning.smAckIntervalForeground.inMilliseconds,
      ),
      _prefs.setInt(
        _smAckIntervalBackgroundMsKey,
        tuning.smAckIntervalBackground.inMilliseconds,
      ),
      _prefs.setInt(
        _pingIntervalForegroundMsKey,
        tuning.pingIntervalForeground.inMilliseconds,
      ),
      _prefs.setInt(
        _pingIntervalBackgroundMsKey,
        tuning.pingIntervalBackground.inMilliseconds,
      ),
      _prefs.setInt(
        _pendingAckRequestDelayMsKey,
        tuning.pendingAckRequestDelay.inMilliseconds,
      ),
      _prefs.setInt(
        _keepaliveMaxTimeoutMsKey,
        tuning.keepaliveMaxTimeout.inMilliseconds,
      ),
      _prefs.setInt(
        _mucSelfPingIdleMsKey,
        tuning.mucSelfPingIdle.inMilliseconds,
      ),
      _prefs.setInt(
        _mucSelfPingCheckIntervalMsKey,
        tuning.mucSelfPingCheckInterval.inMilliseconds,
      ),
      _prefs.setInt(
        _mucSelfPingTimeoutMsKey,
        tuning.mucSelfPingTimeout.inMilliseconds,
      ),
      _prefs.setInt(_csiIdleDelayMsKey, tuning.csiIdleDelay.inMilliseconds),
      _prefs.setInt(
        _connectRetryDelayMsKey,
        tuning.connectRetryDelay.inMilliseconds,
      ),
      _prefs.setInt(
        _reconnectBaseDelayMsKey,
        tuning.reconnectBaseDelay.inMilliseconds,
      ),
      _prefs.setInt(
        _reconnectMaxDelayMsKey,
        tuning.reconnectMaxDelay.inMilliseconds,
      ),
      _prefs.setDouble(_reconnectJitterRatioKey, tuning.reconnectJitterRatio),
      _prefs.setInt(
        _quicPingIntervalDefaultMsKey,
        tuning.quicPingIntervalDefault.inMilliseconds,
      ),
      _prefs.setInt(
        _quicPingIntervalMinFloorMsKey,
        tuning.quicPingIntervalMinFloor.inMilliseconds,
      ),
      _prefs.setInt(
        _outgoingCallTimeoutMsKey,
        tuning.outgoingCallTimeout.inMilliseconds,
      ),
      _prefs.setInt(
        _incomingCallTimeoutMsKey,
        tuning.incomingCallTimeout.inMilliseconds,
      ),
      _prefs.setInt(
        _callStatsIntervalMsKey,
        tuning.callStatsInterval.inMilliseconds,
      ),
      _prefs.setInt(
        _livenessMinimumDeadlineMsKey,
        tuning.livenessMinimumDeadline.inMilliseconds,
      ),
      _prefs.setInt(
        _livenessHighLossDeadlineMsKey,
        tuning.livenessHighLossDeadline.inMilliseconds,
      ),
      _prefs.setInt(
        _livenessMaximumDeadlineForegroundMsKey,
        tuning.livenessMaximumDeadlineForeground.inMilliseconds,
      ),
      _prefs.setInt(
        _livenessMaximumDeadlineBackgroundMsKey,
        tuning.livenessMaximumDeadlineBackground.inMilliseconds,
      ),
      _prefs.setInt(
        _livenessFailuresBeforeDeadKey,
        tuning.livenessFailuresBeforeDead,
      ),
    ]);
  }
}
