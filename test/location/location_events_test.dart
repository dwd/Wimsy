import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/location/location_events.dart';
import 'package:xml/xml.dart' as xml;
import 'package:xmpp_stone/xmpp_stone.dart';

const node = 'http://jabber.org/protocol/geoloc';
const eventNs = 'http://jabber.org/protocol/pubsub#event';

xml.XmlElement message(
  String items, {
  String from = 'alice@example.org/phone',
  String delay = '',
}) => xml.XmlDocument.parse('''
<message xmlns="jabber:client" from="$from">$delay
  <event xmlns="$eventNs"><items node="$node">$items</items></event>
</message>''').rootElement;

String item(String content, {String id = 'current'}) =>
    '<item id="$id"><geoloc xmlns="$node">$content</geoloc></item>';

String delay(String stamp) => '<delay xmlns="urn:xmpp:delay" stamp="$stamp"/>';

void main() {
  test('parses prefixed and inherited namespaces and account bare JID', () {
    final root = xml.XmlDocument.parse('''
<message xmlns="jabber:client" from="alice@example.org/phone"
 xmlns:e="$eventNs" xmlns:g="$node">
 <e:event><e:items node="$node"><e:item id="x">
 <g:geoloc><g:lat>12.5</g:lat><g:lon>-3</g:lon></g:geoloc>
 </e:item></e:items></e:event></message>''').rootElement;
    final event = parseLocationEvents(root).single;
    expect(event.bareJid, 'alice@example.org');
    expect(event.itemId, 'x');
    expect(event.location!.lat, 12.5);
    expect(event.location!.lon, -3);
  });

  test('ignores wrong namespaces, nodes, senders and malformed data', () {
    for (final value in [
      '<message from="alice@example.org"><event><items node="$node">${item('<lat>1</lat>')}</items></event></message>',
      '<message from="alice@example.org"><event xmlns="$eventNs"><items node="other">${item('<lat>1</lat>')}</items></event></message>',
      '<message from="alice@example.org"><event xmlns="$eventNs"><items node="$node"><item><geoloc xmlns="wrong"/></item></items></event></message>',
    ]) {
      expect(
        parseLocationEvents(xml.XmlDocument.parse(value).rootElement),
        isEmpty,
      );
    }
    for (final payload in [
      '<lat>NaN</lat>',
      '<lat>91</lat>',
      '<lat>1</lat><lat>2</lat>',
      'bad text',
    ]) {
      expect(parseLocationEvents(message(item(payload))), isEmpty);
    }
    expect(
      parseLocationEvents(message(item('<lat>1</lat>'), from: 'example.org')),
      isEmpty,
    );
    expect(
      parseLocationEvents(message(item('<lat>1</lat>'), delay: delay('bad'))),
      isEmpty,
    );
    expect(parseLocationEvents(message('<retract/>')), isEmpty);
  });

  test('tracks stop, matching retractions and independent accounts', () {
    final tracker = LocationEventTracker();
    expect(tracker.handleMessage(message(item('<lat>1</lat>'))), isTrue);
    expect(
      tracker.handleMessage(
        message(item('<lat>2</lat>'), from: 'bob@example.org/laptop'),
      ),
      isTrue,
    );
    expect(tracker.handleMessage(message('<retract id="other"/>')), isFalse);
    expect(tracker.current['alice@example.org']!.location!.lat, 1);
    expect(tracker.handleMessage(message('<retract id="current"/>')), isTrue);
    expect(tracker.current.keys, ['bob@example.org']);
    expect(tracker.handleMessage(message(item('<lat>3</lat>'))), isTrue);
    expect(tracker.handleMessage(message(item(''))), isTrue);
    expect(tracker.current.keys, ['bob@example.org']);
    expect(() => tracker.current.clear(), throwsUnsupportedError);
  });

  test('rejects older timestamped updates even after a stop', () {
    final tracker = LocationEventTracker();
    expect(
      tracker.handleMessage(
        message(
          item('<lat>1</lat><timestamp>2025-01-02T00:00:00Z</timestamp>'),
        ),
      ),
      isTrue,
    );
    expect(
      tracker.handleMessage(
        message(
          item('<lat>2</lat><timestamp>2025-01-01T00:00:00Z</timestamp>'),
        ),
      ),
      isFalse,
    );
    expect(
      tracker.handleMessage(
        message(item(''), delay: delay('2025-01-03T00:00:00Z')),
      ),
      isTrue,
    );
    expect(
      tracker.handleMessage(
        message(item('<lat>3</lat>'), delay: delay('2025-01-02T00:00:00Z')),
      ),
      isFalse,
    );
    expect(tracker.current, isEmpty);
    expect(tracker.handleMessage(message(item('<lat>4</lat>'))), isTrue);
  });

  test('supports xmpp_stone and does not mistake unknown fields for stop', () {
    final stanza = XmppElement()..name = 'message';
    stanza.addAttribute(XmppAttribute('from', 'alice@example.org/desktop'));
    final event = XmppElement()..name = 'event';
    event.addAttribute(XmppAttribute('xmlns', eventNs));
    final items = XmppElement()..name = 'items';
    items.addAttribute(XmppAttribute('node', node));
    final payload = XmppElement()..name = 'geoloc';
    payload.addAttribute(XmppAttribute('xmlns', node));
    payload.addChild(XmppElement()..name = 'extension');
    final entry = XmppElement()..name = 'item';
    entry.addChild(payload);
    items.addChild(entry);
    event.addChild(items);
    stanza.addChild(event);
    expect(parseLocationXmppEvents(stanza).single.location, isNotNull);
  });
}
