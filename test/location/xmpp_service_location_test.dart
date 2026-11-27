import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/location/geoloc.dart';
import 'package:wimsy/xmpp/xmpp_service.dart';
import 'package:xmpp_stone/xmpp_stone.dart';

import 'location_pep_test.dart' as fixtures;

MessageStanza locationMessage(String payload) {
  final message = MessageStanza('event', MessageStanzaType.NORMAL)
    ..fromJid = Jid.fromFullJid('alice@example.org/phone');
  final event = XmppElement()..name = 'event';
  event.addAttribute(
    XmppAttribute('xmlns', 'http://jabber.org/protocol/pubsub#event'),
  );
  final items = XmppElement()..name = 'items';
  items.addAttribute(XmppAttribute('node', geolocNamespace));
  final item = XmppElement()..name = 'item';
  item.addAttribute(XmppAttribute('id', 'current'));
  final location = XmppElement()..name = 'geoloc';
  location.addAttribute(XmppAttribute('xmlns', geolocNamespace));
  if (payload.isNotEmpty) {
    location.addChild(
      XmppElement()
        ..name = 'lat'
        ..textValue = payload,
    );
  }
  item.addChild(location);
  items.addChild(item);
  event.addChild(items);
  message.addChild(event);
  return message;
}

void main() {
  test('incoming locations notify, stop and clear without persistence', () {
    final service = XmppService();
    var notifications = 0;
    service.addListener(() => notifications++);
    service.handleLocationStanzaForTesting(locationMessage('12'));
    expect(service.currentLocations['alice@example.org']!.location!.lat, 12);
    expect(() => service.currentLocations.clear(), throwsUnsupportedError);
    expect(notifications, 1);
    service.handleLocationStanzaForTesting(locationMessage(''));
    expect(service.currentLocations, isEmpty);
    expect(notifications, 2);
    service.handleLocationStanzaForTesting(locationMessage('3'));
    service.clearCache(persist: false);
    expect(service.currentLocations, isEmpty);
    service.dispose();
  });

  test('rejects spoofed responses before publication', () async {
    final service = XmppService();
    var sent = 0;
    service.setLocationTransportForTesting('tester@example.com', (iq) async {
      sent++;
      return fixtures.result(iq)
        ..fromJid = Jid.fromFullJid('attacker@example.com');
    });
    expect(
      await service.publishLocation(GeoLocation(lat: 1), groups: ['Friends']),
      isFalse,
    );
    expect(sent, 1);
    expect(() => service.stopLocation(groups: []), throwsArgumentError);
    service.dispose();
  });

  test(
    'serializes publish and stop through configuration and verification',
    () async {
      final service = XmppService();
      final gate = Completer<void>();
      final sent = <IqStanza>[];
      service.setLocationTransportForTesting('tester@example.com', (iq) async {
        sent.add(iq);
        if (sent.length == 1) await gate.future;
        return fixtures.result(iq, groups: ['Friends']);
      });
      final publish = service.publishLocation(
        GeoLocation(lat: 1),
        groups: ['Friends'],
      );
      final stop = service.stopLocation(groups: ['Friends']);
      await Future<void>.delayed(Duration.zero);
      expect(sent, hasLength(1));
      gate.complete();
      expect(await publish, isTrue);
      expect(await stop, isTrue);
      expect(sent, hasLength(6));
      expect(sent[2].buildXmlString(), contains('<lat>1.0</lat>'));
      expect(sent[5].buildXmlString(), isNot(contains('<lat>')));
      service.dispose();
    },
  );

  test('disconnect cancels in-flight and queued location operations', () async {
    final service = XmppService();
    final response = Completer<IqStanza?>();
    var sent = 0;
    service.setLocationTransportForTesting('tester@example.com', (iq) {
      sent++;
      return response.future;
    });
    service.handleLocationStanzaForTesting(locationMessage('4'));
    final publish = service.publishLocation(
      GeoLocation(lat: 1),
      groups: ['Friends'],
    );
    final stop = service.stopLocation(groups: ['Friends']);
    await Future<void>.delayed(Duration.zero);
    await service.disconnect();
    response.complete(null);
    expect(await publish, isFalse);
    expect(await stop, isFalse);
    expect(sent, 1);
    expect(service.currentLocations, isEmpty);
    service.dispose();
  });
}
