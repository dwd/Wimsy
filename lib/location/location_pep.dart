import 'package:xmpp_stone/xmpp_stone.dart';

import '../xmpp/pep_publish.dart';
import 'geoloc.dart';

const _accessModel = 'pubsub#access_model';
const _groupsAllowed = 'pubsub#roster_groups_allowed';

/// Sends an IQ and returns its authenticated, matching response, or null on timeout.
typedef LocationPepSendIq = Future<IqStanza?> Function(IqStanza iq);

/// Standalone XEP-0080 publisher. The server must support atomic node creation
/// with configuration, owner configuration, roster groups and publish-options.
///
/// Each operation configures and reads back the node before publishing, with
/// publish-options as an additional server-side precondition. The transport
/// must authenticate and correlate responses. External configuration changes,
/// server bugs, previously delivered locations and cached items cannot be
/// controlled by this helper. Callers must serialize operations for this node.
class LocationPep {
  LocationPep({required this.selfBareJid, required this.sendIq});

  final String selfBareJid;
  final LocationPepSendIq sendIq;

  /// Publishes [location] only after the server confirms exactly [groups].
  /// Returns false on an error, timeout, malformed response or failed publish.
  Future<bool> publish(
    GeoLocation location, {
    required Iterable<String> groups,
  }) async {
    final allowed = groups.toSet();
    if (allowed.isEmpty || allowed.any((group) => group.trim().isEmpty)) {
      throw ArgumentError.value(
        groups,
        'groups',
        'Must contain non-empty group names',
      );
    }
    try {
      final configure = _ownerIq(IqStanzaType.SET);
      configure
          .getChild('pubsub')!
          .getChild('configure')!
          .addChild(_form(pubsubNodeConfigFormType, allowed));
      final configured = await sendIq(configure);
      if (!_isResult(configure, configured)) {
        if (!_isMissingNode(configure, configured) ||
            !await _success(_createIq(allowed))) {
          return false;
        }
      }

      final query = _ownerIq(IqStanzaType.GET);
      final response = await sendIq(query);
      if (!_isResult(query, response) ||
          !_matchesConfiguration(response!, allowed)) {
        return false;
      }

      final iq = IqStanza(AbstractStanza.getRandomId(), IqStanzaType.SET)
        ..toJid = Jid.fromFullJid(selfBareJid);
      final pubsub = XmppElement()..name = 'pubsub';
      pubsub.addAttribute(XmppAttribute('xmlns', pubsubXmlns));
      final publish = XmppElement()..name = 'publish';
      publish.addAttribute(XmppAttribute('node', geolocNamespace));
      final item = XmppElement()..name = 'item';
      item.addAttribute(XmppAttribute('id', 'current'));
      item.addChild(location.toXmppElement());
      publish.addChild(item);
      pubsub.addChild(publish);
      final options = XmppElement()..name = 'publish-options';
      options.addChild(_form(pubsubPublishOptionsFormType, allowed));
      pubsub.addChild(options);
      iq.addChild(pubsub);
      return await _success(iq);
    } catch (_) {
      return false;
    }
  }

  /// Publishes an empty geoloc item; this does not retract prior deliveries.
  Future<bool> stop({required Iterable<String> groups}) =>
      publish(GeoLocation(), groups: groups);

  Future<bool> _success(IqStanza iq) async => _isResult(iq, await sendIq(iq));

  bool _isResult(IqStanza request, IqStanza? response) =>
      response != null &&
      response.id == request.id &&
      response.type == IqStanzaType.RESULT;

  bool _isMissingNode(IqStanza request, IqStanza? response) =>
      response != null &&
      response.id == request.id &&
      response.type == IqStanzaType.ERROR &&
      (response
              .getChild('error')
              ?.children
              .any(
                (child) =>
                    child.name == 'item-not-found' &&
                    child.getAttribute('xmlns')?.value ==
                        'urn:ietf:params:xml:ns:xmpp-stanzas',
              ) ??
          false);

  IqStanza _createIq(Set<String> groups) {
    final iq = IqStanza(AbstractStanza.getRandomId(), IqStanzaType.SET)
      ..toJid = Jid.fromFullJid(selfBareJid);
    final pubsub = XmppElement()..name = 'pubsub';
    pubsub.addAttribute(XmppAttribute('xmlns', pubsubXmlns));
    final create = XmppElement()..name = 'create';
    create.addAttribute(XmppAttribute('node', geolocNamespace));
    pubsub.addChild(create);
    final configure = XmppElement()..name = 'configure';
    configure.addChild(_form(pubsubNodeConfigFormType, groups));
    pubsub.addChild(configure);
    iq.addChild(pubsub);
    return iq;
  }

  IqStanza _ownerIq(IqStanzaType type) {
    final iq = IqStanza(AbstractStanza.getRandomId(), type)
      ..toJid = Jid.fromFullJid(selfBareJid);
    final pubsub = XmppElement()..name = 'pubsub';
    pubsub.addAttribute(XmppAttribute('xmlns', pubsubOwnerXmlns));
    final configure = XmppElement()..name = 'configure';
    configure.addAttribute(XmppAttribute('node', geolocNamespace));
    pubsub.addChild(configure);
    iq.addChild(pubsub);
    return iq;
  }
}

XmppElement _form(String formType, Set<String> groups) {
  final form = XmppElement()..name = 'x';
  form.addAttribute(XmppAttribute('xmlns', 'jabber:x:data'));
  form.addAttribute(XmppAttribute('type', 'submit'));
  form.addChild(buildFormField('FORM_TYPE', formType, type: 'hidden'));
  form.addChild(buildFormField(_accessModel, 'roster'));
  final field = XmppElement()..name = 'field';
  field.addAttribute(XmppAttribute('var', _groupsAllowed));
  for (final group in groups) {
    field.addChild(
      XmppElement()
        ..name = 'value'
        ..textValue = group,
    );
  }
  form.addChild(field);
  return form;
}

bool _matchesConfiguration(IqStanza response, Set<String> groups) {
  final pubsub = response.getChild('pubsub');
  if (pubsub?.getAttribute('xmlns')?.value != pubsubOwnerXmlns) return false;
  final configure = pubsub?.getChild('configure');
  if (configure?.getAttribute('node')?.value != geolocNamespace) return false;
  final form = configure?.getChild('x');
  if (form?.getAttribute('xmlns')?.value != 'jabber:x:data' ||
      form?.getAttribute('type')?.value != 'form') {
    return false;
  }
  List<String>? values(String name) {
    final fields = form!.children
        .where(
          (field) =>
              field.name == 'field' && field.getAttribute('var')?.value == name,
        )
        .toList();
    if (fields.length != 1) return null;
    return fields.single.children
        .where((child) => child.name == 'value')
        .map((child) => child.textValue ?? '')
        .toList();
  }

  final type = values('FORM_TYPE');
  final access = values(_accessModel);
  final actualGroups = values(_groupsAllowed);
  return type?.length == 1 &&
      type!.single == pubsubNodeConfigFormType &&
      access?.length == 1 &&
      access!.single == 'roster' &&
      actualGroups != null &&
      actualGroups.length == groups.length &&
      actualGroups.toSet().containsAll(groups);
}
