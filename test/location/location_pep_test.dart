import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/location/geoloc.dart';
import 'package:wimsy/location/location_pep.dart';
import 'package:wimsy/xmpp/pep_publish.dart';
import 'package:xmpp_stone/xmpp_stone.dart';

IqStanza result(
  IqStanza request, {
  String access = 'roster',
  List<String> groups = const ['Friends', 'Family'],
}) {
  final response = IqStanza(request.id!, IqStanzaType.RESULT);
  if (request.type != IqStanzaType.GET) return response;
  final pubsub = XmppElement()..name = 'pubsub';
  pubsub.addAttribute(XmppAttribute('xmlns', pubsubOwnerXmlns));
  final configure = XmppElement()..name = 'configure';
  configure.addAttribute(XmppAttribute('node', geolocNamespace));
  final form = XmppElement()..name = 'x';
  form.addAttribute(XmppAttribute('xmlns', 'jabber:x:data'));
  form.addAttribute(XmppAttribute('type', 'form'));
  form.addChild(
    buildFormField('FORM_TYPE', pubsubNodeConfigFormType, type: 'hidden'),
  );
  form.addChild(buildFormField('pubsub#access_model', access));
  final field = XmppElement()..name = 'field';
  field.addAttribute(XmppAttribute('var', 'pubsub#roster_groups_allowed'));
  for (final group in groups) {
    field.addChild(
      XmppElement()
        ..name = 'value'
        ..textValue = group,
    );
  }
  form.addChild(field);
  configure.addChild(form);
  pubsub.addChild(configure);
  response.addChild(pubsub);
  return response;
}

IqStanza missingNode(IqStanza request) {
  final response = IqStanza(request.id!, IqStanzaType.ERROR);
  final error = XmppElement()..name = 'error';
  final condition = XmppElement()..name = 'item-not-found';
  condition.addAttribute(
    XmppAttribute('xmlns', 'urn:ietf:params:xml:ns:xmpp-stanzas'),
  );
  error.addChild(condition);
  response.addChild(error);
  return response;
}

void main() {
  const groups = ['Friends', 'Family'];
  test('creates a missing node with atomic roster configuration', () async {
    final sent = <IqStanza>[];
    final pep = LocationPep(
      selfBareJid: 'alice@example.org',
      sendIq: (iq) async {
        sent.add(iq);
        return sent.length == 1 ? missingNode(iq) : result(iq);
      },
    );
    expect(await pep.publish(GeoLocation(lat: 1), groups: groups), isTrue);
    expect(sent, hasLength(4));
    final pubsub = sent[1].getChild('pubsub')!;
    expect(pubsub.getAttribute('xmlns')?.value, pubsubXmlns);
    expect(
      pubsub.getChild('create')?.getAttribute('node')?.value,
      geolocNamespace,
    );
    final form = pubsub.getChild('configure')?.getChild('x');
    expect(form?.buildXmlString(), contains(pubsubNodeConfigFormType));
    expect(form?.buildXmlString(), contains('pubsub#roster_groups_allowed'));
    expect(form?.buildXmlString(), contains('Friends'));
    expect(form?.buildXmlString(), contains('Family'));
    expect(sent[2].type, IqStanzaType.GET);
    expect(sent[3].getChild('pubsub')?.getChild('publish-options'), isNotNull);
  });

  test(
    'failed or unsupported creation and unverified config never publish',
    () async {
      for (final failure in ['error', 'timeout', 'wrong-id', 'unverified']) {
        final sent = <IqStanza>[];
        final pep = LocationPep(
          selfBareJid: 'alice@example.org',
          sendIq: (iq) async {
            sent.add(iq);
            if (sent.length == 1) return missingNode(iq);
            if (sent.length == 2) {
              if (failure == 'error') {
                return IqStanza(iq.id!, IqStanzaType.ERROR);
              }
              if (failure == 'timeout') return null;
              if (failure == 'wrong-id') {
                return IqStanza('other', IqStanzaType.RESULT);
              }
            }
            if (failure == 'unverified' && iq.type == IqStanzaType.GET) {
              return result(iq, access: 'open');
            }
            return result(iq);
          },
        );
        expect(await pep.publish(GeoLocation(lat: 1), groups: groups), isFalse);
        expect(
          sent.any((iq) => iq.getChild('pubsub')?.getChild('publish') != null),
          isFalse,
        );
      }
    },
  );
  test(
    'configures, verifies and publishes with matching preconditions',
    () async {
      final sent = <IqStanza>[];
      final pep = LocationPep(
        selfBareJid: 'alice@example.org',
        sendIq: (iq) async {
          sent.add(iq);
          return result(iq);
        },
      );
      expect(
        await pep.publish(GeoLocation(lat: 12, lon: 34), groups: groups),
        isTrue,
      );
      expect(sent.map((iq) => iq.type), [
        IqStanzaType.SET,
        IqStanzaType.GET,
        IqStanzaType.SET,
      ]);
      final configuration = sent.first.buildXmlString();
      final publication = sent.last.buildXmlString();
      for (final value in [
        'pubsub#access_model',
        'roster',
        'pubsub#roster_groups_allowed',
        'Friends',
        'Family',
      ]) {
        expect(configuration, contains(value));
        expect(publication, contains(value));
      }
      expect(publication, contains('<lat>12.0</lat>'));
      expect(publication, contains('publish-options'));
    },
  );

  test('stop publishes an empty geoloc after verification', () async {
    final sent = <IqStanza>[];
    final pep = LocationPep(
      selfBareJid: 'alice@example.org',
      sendIq: (iq) async {
        sent.add(iq);
        return result(iq);
      },
    );
    expect(await pep.stop(groups: groups), isTrue);
    final payload = sent.last
        .getChild('pubsub')!
        .getChild('publish')!
        .getChild('item')!
        .getChild('geoloc')!;
    expect(payload.getAttribute('xmlns')?.value, geolocNamespace);
    expect(payload.children, isEmpty);
  });

  test('configuration errors, timeouts and exceptions never publish', () async {
    for (final failure in ['error', 'timeout', 'exception', 'wrong-id']) {
      final sent = <IqStanza>[];
      final pep = LocationPep(
        selfBareJid: 'alice@example.org',
        sendIq: (iq) async {
          sent.add(iq);
          if (failure == 'exception') throw StateError('failed');
          if (failure == 'timeout') return null;
          if (failure == 'wrong-id') {
            return IqStanza('other', IqStanzaType.RESULT);
          }
          return IqStanza(iq.id!, IqStanzaType.ERROR);
        },
      );
      expect(await pep.publish(GeoLocation(lat: 1), groups: groups), isFalse);
      expect(sent, hasLength(1));
    }
  });

  test('unconfirmed or mismatched configuration never publishes', () async {
    for (final variant in ['open', 'extra', 'missing', 'malformed', 'error']) {
      final sent = <IqStanza>[];
      final pep = LocationPep(
        selfBareJid: 'alice@example.org',
        sendIq: (iq) async {
          sent.add(iq);
          if (iq.type != IqStanzaType.GET) return result(iq);
          if (variant == 'error') return IqStanza(iq.id!, IqStanzaType.ERROR);
          if (variant == 'malformed') {
            return IqStanza(iq.id!, IqStanzaType.RESULT);
          }
          return result(
            iq,
            access: variant == 'open' ? 'open' : 'roster',
            groups: variant == 'extra'
                ? [...groups, 'Other']
                : variant == 'missing'
                ? ['Friends']
                : groups,
          );
        },
      );
      expect(await pep.publish(GeoLocation(lat: 1), groups: groups), isFalse);
      expect(sent, hasLength(2));
    }
  });

  test('rejects empty groups and reports publish errors', () async {
    var count = 0;
    final pep = LocationPep(
      selfBareJid: 'alice@example.org',
      sendIq: (iq) async {
        count++;
        return count == 3 ? IqStanza(iq.id!, IqStanzaType.ERROR) : result(iq);
      },
    );
    await expectLater(pep.stop(groups: []), throwsArgumentError);
    await expectLater(pep.stop(groups: ['  ']), throwsArgumentError);
    expect(count, 0);
    expect(await pep.stop(groups: groups), isFalse);
    expect(count, 3);
  });
}
