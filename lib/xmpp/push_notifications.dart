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
  Future<String?> getToken();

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
  Future<String?> getToken() async => null;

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
  Future<bool> enable(String selfBareJid) async {
    final token = await _tokenProvider.getToken();
    if (token == null || token.isEmpty) {
      return false;
    }
    final candidate = await discoverPushService(selfBareJid);
    if (candidate == null) {
      return false;
    }
    final response = await _sendIq(
      buildEnablePushIq(pushJid: candidate.jid, node: node, token: token),
    );
    return response != null && response.type == IqStanzaType.RESULT;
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
