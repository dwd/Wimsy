import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/location/geoloc.dart';
import 'package:wimsy/models/chat_message.dart';
import 'package:wimsy/models/room_entry.dart';
import 'package:wimsy/xmpp/message_intent_builder.dart';
import 'package:wimsy/xmpp/xmpp_service.dart';
import 'package:xmpp_stone/xmpp_stone.dart';

void main() {
  test('direct send retains location through storage', () {
    final service = XmppService()
      ..seedConnectedChatForTesting('bob@example.com');
    addTearDown(service.dispose);
    service.sendMessage(
      toBareJid: 'bob@example.com',
      text: '',
      location: GeoLocation(lat: 12, lon: 34),
    );
    final message = service.messagesFor('bob@example.com').single;
    expect(message.location?.lat, 12);
    expect(message.body, 'Shared location: geo:12.0,34.0');
    expect(message.rawXml, contains('Shared location: geo:12.0,34.0'));
    expect(ChatMessage.fromMap(message.toMap())?.location?.lon, 34);
    expect(message.copyWith(retracted: true).location, isNull);
  });

  test('room send retains location', () {
    final service = XmppService();
    addTearDown(service.dispose);
    service.seedConnectedRoomForTesting(
      RoomEntry(roomJid: 'room@example.com', nick: 'alice', joined: true),
    );
    service.sendRoomMessage(
      'room@example.com',
      '',
      location: GeoLocation(lat: 12),
    );
    final message = service.roomMessagesFor('room@example.com').single;
    expect(message.location?.lat, 12);
    expect(message.body, 'Shared location');
    expect(message.rawXml, contains('Shared location'));
  });

  test('room location with coordinates uses geo URI and preserves text', () {
    final service = XmppService();
    addTearDown(service.dispose);
    service.seedConnectedRoomForTesting(
      RoomEntry(roomJid: 'room@example.com', nick: 'alice', joined: true),
    );
    service.sendRoomMessage(
      'room@example.com',
      '',
      location: GeoLocation(lat: -12.5, lon: 0),
    );
    service.sendRoomMessage(
      'room@example.com',
      'Meet here',
      location: GeoLocation(lat: -12.5, lon: 0),
    );
    final messages = service.roomMessagesFor('room@example.com');
    expect(messages.first.body, 'Shared location: geo:-12.5,0.0');
    expect(messages.first.rawXml, contains('Shared location: geo:-12.5,0.0'));
    expect(messages.last.body, 'Meet here');
  });

  test('incoming location-only stanza becomes a message intent', () {
    final service = XmppService();
    addTearDown(service.dispose);
    final stanza = MessageStanza('location', MessageStanzaType.CHAT)
      ..fromJid = Jid.fromFullJid('alice@example.com/phone')
      ..toJid = Jid.fromFullJid('bob@example.com/desktop');
    stanza.addChild(GeoLocation(lat: 12).toXmppElement());
    final intent = service.buildMessageIntentsForTesting(stanza).single;
    expect(intent, isA<AddMessageIntent>());
    expect((intent as AddMessageIntent).rawXml, contains('geoloc'));
  });
}
