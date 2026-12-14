import 'package:xmpp_stone/xmpp_stone.dart';

/// XEP-0357 (Push Notifications) client-side support.
///
/// This file implements the client half of the protocol only: discovering a
/// push-capable component via XEP-0030 service discovery, and building the
/// `<enable/>`/`<disable/>` IQs that register/unregister this client with
/// that component. The actual push backend (e.g. Firebase Cloud Messaging)
/// is intentionally kept out of this codebase and abstracted behind
/// [PushTokenProvider] so a real implementation can be wired in later
/// without touching this file.
const String pushNamespace = 'urn:xmpp:push:0';
const String _discoItemsNamespace = 'http://jabber.org/protocol/disco#items';
const String _discoInfoNamespace = 'http://jabber.org/protocol/disco#info';
const String _dataFormNamespace = 'jabber:x:data';
const String _adHocCommandsNamespace = 'http://jabber.org/protocol/commands';

/// The XEP-0050 Ad-Hoc Command node a push component is expected to expose
/// if it wants to hand out its *public* Firebase client config (Sender ID /
/// Web API key) instead of requiring the client to bundle its own project
/// credentials. This is an optional convention (see
/// `doc/openfire-fcm-push-plugin.md`) a push component may or may not
/// implement; if it doesn't, [PushNotificationManager.fetchFirebaseConfig]
/// simply returns `null` and the client falls back to its own bundled
/// Firebase project (if any).
const String firebaseConfigCommandNode = 'urn:xmpp:push:0#firebase-config';

/// Form field names used in the result form of [firebaseConfigCommandNode],
/// per the same convention.
const String firebaseSenderIdField = 'sender_id';
const String firebaseWebApiKeyField = 'web_api_key';
const String firebaseAppIdField = 'app_id';
const String firebaseProjectIdField = 'project_id';

/// The field name used inside the `<enable/>` data form to carry the push
/// token. There is no single standardised field name for this in XEP-0357
/// itself; the spec only requires the form so the push-service-specific
/// token/configuration can be passed along. This follows the convention
/// used by Conversations/Dino-style deployments (and the Openfire XEP-0357
/// plugin this client talks to), which name the field simply "token".
const String pushTokenFormField = 'token';

/// A backend-agnostic source of push tokens (FCM, UnifiedPush, etc).
///
/// Implementations are expected to obtain a token from whatever push
/// backend they wrap and return it from [getToken]. [tokenRefreshStream]
/// is optional and can be used to notify callers when the backend issues a
/// new token (e.g. FCM token rotation), so [PushNotificationManager] can
/// re-enable push with the updated value.
abstract class PushTokenProvider {
  /// Returns the current push token, or `null` if none is available yet
  /// (or push is disabled for this provider).
  ///
  /// [firebaseConfig], when non-null, is the push component's own public
  /// Firebase project config, fetched from the server via
  /// [PushNotificationManager.fetchFirebaseConfig] (see
  /// `doc/openfire-fcm-push-plugin.md`). A real FCM-backed provider should
  /// prefer registering against this project (so it matches whatever
  /// Firebase project the server-side relay forwards to) when provided,
  /// and fall back to its own bundled project config otherwise.
  Future<String?> getToken([FirebaseClientConfig? firebaseConfig]);

  /// Optionally emits a new token whenever the backend refreshes it.
  /// The default implementation never emits.
  Stream<String> get tokenRefreshStream => const Stream.empty();
}

/// Default [PushTokenProvider] used when no real backend is configured.
/// Always returns `null`, which keeps push notifications effectively
/// disabled without requiring any special-casing elsewhere.
class NoopPushTokenProvider implements PushTokenProvider {
  const NoopPushTokenProvider();

  @override
  Future<String?> getToken([FirebaseClientConfig? firebaseConfig]) async =>
      null;

  @override
  Stream<String> get tokenRefreshStream => const Stream.empty();
}

/// Describes a component discovered via XEP-0030 that advertises support
/// for the `urn:xmpp:push:0` feature, i.e. a candidate "push service" to
/// `<enable/>` against.
class PushServiceCandidate {
  const PushServiceCandidate({required this.jid});

  final String jid;
}

/// Inspects a XEP-0030 `disco#info` IQ result for the given [jid] and
/// returns a [PushServiceCandidate] if it advertises the `urn:xmpp:push:0`
/// feature, or `null` otherwise. Mirrors the parsing conventions used
/// elsewhere in this codebase (see `jid_discovery.dart`/`extdisco.dart`):
/// pure function over already-fetched `IqStanza`s, defensive about
/// unexpected/missing structure.
PushServiceCandidate? parsePushServiceDiscoInfo(String jid, IqStanza? discoInfo) {
  if (discoInfo == null || discoInfo.type != IqStanzaType.RESULT) {
    return null;
  }
  final query = discoInfo.getChild('query');
  if (query == null ||
      query.getAttribute('xmlns')?.value != _discoInfoNamespace) {
    return null;
  }
  for (final child in query.children) {
    if (child.name == 'feature' &&
        child.getAttribute('var')?.value == pushNamespace) {
      return PushServiceCandidate(jid: jid);
    }
  }
  return null;
}

/// Extracts the list of item JIDs from a XEP-0030 `disco#items` IQ result,
/// to be fed one-by-one into a `disco#info` query (see
/// [parsePushServiceDiscoInfo]) by the caller. Returns an empty list for
/// any malformed/missing response.
List<String> parseDiscoItemJids(IqStanza? discoItems) {
  if (discoItems == null || discoItems.type != IqStanzaType.RESULT) {
    return const [];
  }
  final query = discoItems.getChild('query');
  if (query == null ||
      query.getAttribute('xmlns')?.value != _discoItemsNamespace) {
    return const [];
  }
  final jids = <String>[];
  for (final child in query.children) {
    if (child.name != 'item') {
      continue;
    }
    final jid = child.getAttribute('jid')?.value?.trim();
    if (jid != null && jid.isNotEmpty) {
      jids.add(jid);
    }
  }
  return jids;
}

/// The *public* Firebase client config (never the private service-account
/// key) handed out by a push component via [firebaseConfigCommandNode], so
/// a client can initialize FCM against the *same* Firebase project the
/// server-side relay forwards to, instead of requiring the client build to
/// bundle its own Firebase project credentials.
class FirebaseClientConfig {
  const FirebaseClientConfig({
    required this.senderId,
    required this.webApiKey,
    this.appId,
    this.projectId,
  });

  final String senderId;
  final String webApiKey;
  final String? appId;
  final String? projectId;

  @override
  bool operator ==(Object other) =>
      other is FirebaseClientConfig &&
      other.senderId == senderId &&
      other.webApiKey == webApiKey &&
      other.appId == appId &&
      other.projectId == projectId;

  @override
  int get hashCode => Object.hash(senderId, webApiKey, appId, projectId);
}

/// Builds the XEP-0050 Ad-Hoc Command `execute` IQ used to request the
/// push component's public Firebase client config, per the optional
/// convention documented in `doc/openfire-fcm-push-plugin.md`.
IqStanza buildFirebaseConfigCommandIq(String pushJid, {String? id}) {
  final iqStanza = IqStanza(id ?? AbstractStanza.getRandomId(), IqStanzaType.SET);
  iqStanza.toJid = Jid.fromFullJid(pushJid);
  final command = XmppElement()..name = 'command';
  command.addAttribute(XmppAttribute('xmlns', _adHocCommandsNamespace));
  command.addAttribute(XmppAttribute('node', firebaseConfigCommandNode));
  command.addAttribute(XmppAttribute('action', 'execute'));
  iqStanza.addChild(command);
  return iqStanza;
}

/// Parses the result of [buildFirebaseConfigCommandIq] into a
/// [FirebaseClientConfig]. Returns `null` if the response is missing, an
/// error, or doesn't carry the expected `jabber:x:data` result form (e.g.
/// because the push component doesn't implement this optional command at
/// all, which is the common case for components that only relay tokens the
/// client already obtained from its own bundled Firebase project).
FirebaseClientConfig? parseFirebaseConfigCommandResult(IqStanza? result) {
  if (result == null || result.type != IqStanzaType.RESULT) {
    return null;
  }
  final command = result.getChild('command');
  if (command == null ||
      command.getAttribute('xmlns')?.value != _adHocCommandsNamespace) {
    return null;
  }
  final form = command.getChild('x');
  if (form == null || form.getAttribute('xmlns')?.value != _dataFormNamespace) {
    return null;
  }
  final fields = <String, String>{};
  for (final child in form.children) {
    if (child.name != 'field') continue;
    final variable = child.getAttribute('var')?.value;
    final value = child.getChild('value')?.textValue;
    if (variable != null && value != null) {
      fields[variable] = value;
    }
  }
  final senderId = fields[firebaseSenderIdField];
  final webApiKey = fields[firebaseWebApiKeyField];
  if (senderId == null || senderId.isEmpty || webApiKey == null || webApiKey.isEmpty) {
    return null;
  }
  return FirebaseClientConfig(
    senderId: senderId,
    webApiKey: webApiKey,
    appId: fields[firebaseAppIdField],
    projectId: fields[firebaseProjectIdField],
  );
}

/// Builds the `<iq type='get'><query xmlns='disco#items'/></iq>` stanza
/// used to discover items on [targetJid] (typically the user's own bare
/// server JID), following the same construction pattern used by the
/// existing PEP explorer/disco helpers in `xmpp_service.dart`.
IqStanza buildDiscoItemsIq(String targetJid, {String? id}) {
  final iqStanza = IqStanza(id ?? AbstractStanza.getRandomId(), IqStanzaType.GET);
  iqStanza.toJid = Jid.fromFullJid(targetJid);
  final query = XmppElement()..name = 'query';
  query.addAttribute(XmppAttribute('xmlns', _discoItemsNamespace));
  iqStanza.addChild(query);
  return iqStanza;
}

/// Builds the `<iq type='get'><query xmlns='disco#info'/></iq>` stanza used
/// to probe [targetJid] for supported features (notably `urn:xmpp:push:0`).
IqStanza buildDiscoInfoIq(String targetJid, {String? id}) {
  final iqStanza = IqStanza(id ?? AbstractStanza.getRandomId(), IqStanzaType.GET);
  iqStanza.toJid = Jid.fromFullJid(targetJid);
  final query = XmppElement()..name = 'query';
  query.addAttribute(XmppAttribute('xmlns', _discoInfoNamespace));
  iqStanza.addChild(query);
  return iqStanza;
}

/// Builds the XEP-0357 `<enable/>` IQ, roughly:
/// `&lt;iq type='set'&gt;&lt;enable xmlns='urn:xmpp:push:0' jid='{pushJid}'
/// node='{node}'&gt;` optionally containing a `jabber:x:data` submit form
/// carrying [token] under [pushTokenFormField], per XEP-0357 §4.2.
IqStanza buildEnablePushIq({
  required String pushJid,
  required String node,
  String? token,
  String? id,
}) {
  final iqStanza = IqStanza(id ?? AbstractStanza.getRandomId(), IqStanzaType.SET);
  final enable = XmppElement()..name = 'enable';
  enable.addAttribute(XmppAttribute('xmlns', pushNamespace));
  enable.addAttribute(XmppAttribute('jid', pushJid));
  enable.addAttribute(XmppAttribute('node', node));
  if (token != null && token.isNotEmpty) {
    enable.addChild(_buildTokenDataForm(token));
  }
  iqStanza.addChild(enable);
  return iqStanza;
}

/// Builds the XEP-0357 `<disable/>` IQ, roughly:
/// `&lt;iq type='set'&gt;&lt;disable xmlns='urn:xmpp:push:0' jid='{pushJid}'
/// node='{node}'/&gt;&lt;/iq&gt;`.
IqStanza buildDisablePushIq({
  required String pushJid,
  required String node,
  String? id,
}) {
  final iqStanza = IqStanza(id ?? AbstractStanza.getRandomId(), IqStanzaType.SET);
  final disable = XmppElement()..name = 'disable';
  disable.addAttribute(XmppAttribute('xmlns', pushNamespace));
  disable.addAttribute(XmppAttribute('jid', pushJid));
  disable.addAttribute(XmppAttribute('node', node));
  iqStanza.addChild(disable);
  return iqStanza;
}

XmppElement _buildTokenDataForm(String token) {
  final form = XmppElement()..name = 'x';
  form.addAttribute(XmppAttribute('xmlns', _dataFormNamespace));
  form.addAttribute(XmppAttribute('type', 'submit'));
  form.addChild(_buildFormField('FORM_TYPE', pushNamespace, type: 'hidden'));
  form.addChild(_buildFormField(pushTokenFormField, token));
  return form;
}

XmppElement _buildFormField(String variable, String value, {String? type}) {
  final field = XmppElement()..name = 'field';
  field.addAttribute(XmppAttribute('var', variable));
  if (type != null) {
    field.addAttribute(XmppAttribute('type', type));
  }
  final valueElement = XmppElement()..name = 'value';
  valueElement.textValue = value;
  field.addChild(valueElement);
  return field;
}

/// Sends the IQs needed to discover/enable/disable XEP-0357 push
/// notifications, decoupled from any concrete connection so it can be unit
/// tested without a real XMPP session. [sendIq] should match the existing
/// `_sendIqAndAwait` helper in `XmppService`: write the stanza and resolve
/// with its response (or `null` on timeout/no connection).
class PushNotificationManager {
  PushNotificationManager({
    required Future<IqStanza?> Function(IqStanza iq) sendIq,
    required PushTokenProvider tokenProvider,
    this.node = 'wimsy',
  })  : _sendIq = sendIq,
        _tokenProvider = tokenProvider;

  final Future<IqStanza?> Function(IqStanza iq) _sendIq;
  final PushTokenProvider _tokenProvider;

  /// The XEP-0357 `node` identifying this particular client
  /// registration, so a server-side push component can tell apart
  /// multiple registered devices/clients for the same account.
  final String node;

  /// Walks the account's own server via XEP-0030 looking for a component
  /// that advertises `urn:xmpp:push:0`, returning the first match or
  /// `null` if none is found (or discovery fails).
  Future<PushServiceCandidate?> discoverPushService(String selfBareJid) async {
    final domain = Jid.fromFullJid(selfBareJid).domain;
    if (domain.isEmpty) {
      return null;
    }
    final itemsResult = await _sendIq(buildDiscoItemsIq(domain));
    final itemJids = parseDiscoItemJids(itemsResult);
    for (final itemJid in itemJids) {
      final infoResult = await _sendIq(buildDiscoInfoIq(itemJid));
      final candidate = parsePushServiceDiscoInfo(itemJid, infoResult);
      if (candidate != null) {
        return candidate;
      }
    }
    return null;
  }

  /// Performs discovery and, if both a push-capable component and a
  /// non-null token are available, sends `<enable/>`. Returns `true` only
  /// when an `<enable/>` IQ was sent and acknowledged with a RESULT.
  /// Does nothing (and returns `false`) if either discovery or the token
  /// provider comes up empty, so this is safe to call speculatively.
  ///
  /// Before asking the token provider for a token, this also attempts
  /// [fetchFirebaseConfig] against the discovered component and passes the
  /// result along, so a real backend can register against the server's own
  /// Firebase project if it offers one (see `fetchFirebaseConfig`).
  Future<bool> enable(String selfBareJid) async {
    final candidate = await discoverPushService(selfBareJid);
    if (candidate == null) {
      return false;
    }
    final firebaseConfig = await fetchFirebaseConfig(candidate.jid);
    final token = await _tokenProvider.getToken(firebaseConfig);
    if (token == null || token.isEmpty) {
      return false;
    }
    final response = await _sendIq(
      buildEnablePushIq(pushJid: candidate.jid, node: node, token: token),
    );
    return response != null && response.type == IqStanzaType.RESULT;
  }

  /// Asks the discovered push component [pushJid] for its public Firebase
  /// client config via the optional [firebaseConfigCommandNode] Ad-Hoc
  /// Command (see `doc/openfire-fcm-push-plugin.md`). This lets a push
  /// component that owns its own Firebase project (e.g. a self-hosted
  /// Openfire relay) hand that project's public config to the client, so
  /// the client can register for a token against the *same* project the
  /// relay forwards to, rather than requiring the app build to bundle its
  /// own Firebase project credentials. Returns `null` if the component
  /// doesn't implement this (optional) command, which simply means the
  /// client should fall back to whichever Firebase project it already has
  /// bundled, if any.
  Future<FirebaseClientConfig?> fetchFirebaseConfig(String pushJid) async {
    final response = await _sendIq(buildFirebaseConfigCommandIq(pushJid));
    return parseFirebaseConfigCommandResult(response);
  }

  /// Sends `<disable/>` to the given push component [pushJid]. Returns
  /// `true` only when the IQ was acknowledged with a RESULT.
  Future<bool> disable(String pushJid) async {
    final response = await _sendIq(
      buildDisablePushIq(pushJid: pushJid, node: node),
    );
    return response != null && response.type == IqStanzaType.RESULT;
  }
}
