import 'package:xml/xml.dart' as xml;
import 'package:xmpp_stone/xmpp_stone.dart';

import 'geoloc.dart';

const _eventNamespace = 'http://jabber.org/protocol/pubsub#event';
const _delayNamespace = 'urn:xmpp:delay';

/// A location publication, empty-payload stop, or item retraction.
class LocationEvent {
  const LocationEvent({
    required this.bareJid,
    required this.itemId,
    required this.location,
    required this.isRetraction,
    required this.timestamp,
  });

  final String bareJid;
  final String? itemId;

  /// Null for an empty-payload stop or a retraction.
  final GeoLocation? location;
  final bool isRetraction;

  /// Delivery delay timestamp, falling back to the payload's timestamp.
  final DateTime? timestamp;
}

bool _isElement(xml.XmlElement element, String name, String namespace) =>
    element.name.local == name && element.name.namespaceUri == namespace;

String? _bareJid(String? jid) {
  if (jid == null || jid.isEmpty || jid.trim() != jid) return null;
  final bare = jid.split('/').first;
  final parts = bare.split('@');
  if (parts.length != 2 ||
      parts.any((part) => part.isEmpty) ||
      bare.contains(RegExp(r'\s'))) {
    return null;
  }
  return bare;
}

/// Parses an incoming message. Unrelated or malformed events are ignored.
/// The transport is responsible for authenticating the sender and delivery.
List<LocationEvent> parseLocationEvents(xml.XmlElement message) {
  if (message.name.local != 'message' ||
      (message.name.namespaceUri != null &&
          message.name.namespaceUri != 'jabber:client')) {
    return [];
  }
  final bareJid = _bareJid(message.getAttribute('from'));
  if (bareJid == null) return [];
  final delays = message.childElements
      .where((element) => _isElement(element, 'delay', _delayNamespace))
      .toList();
  if (delays.length > 1) return [];
  DateTime? delay;
  if (delays.isNotEmpty) {
    final stamp = delays.single.getAttribute('stamp');
    delay = stamp == null ? null : DateTime.tryParse(stamp);
    if (delay == null) return [];
  }
  final result = <LocationEvent>[];
  for (final event in message.childElements.where(
    (element) => _isElement(element, 'event', _eventNamespace),
  )) {
    for (final items in event.childElements.where(
      (element) =>
          _isElement(element, 'items', _eventNamespace) &&
          element.getAttribute('node') == geolocNamespace,
    )) {
      for (final item in items.childElements) {
        if (_isElement(item, 'retract', _eventNamespace)) {
          final id = item.getAttribute('id');
          if (id == null || id.isEmpty) continue;
          result.add(
            LocationEvent(
              bareJid: bareJid,
              itemId: id,
              location: null,
              isRetraction: true,
              timestamp: delay,
            ),
          );
        } else if (_isElement(item, 'item', _eventNamespace)) {
          final payloads = item.childElements
              .where(
                (element) => _isElement(element, 'geoloc', geolocNamespace),
              )
              .toList();
          if (payloads.length != 1) continue;
          final payload = payloads.single;
          if (payload.children.whereType<xml.XmlText>().any(
            (text) => text.value.trim().isNotEmpty,
          )) {
            continue;
          }
          try {
            final location = GeoLocation.fromXml(payload);
            result.add(
              LocationEvent(
                bareJid: bareJid,
                itemId: item.getAttribute('id'),
                location: payload.childElements.isEmpty ? null : location,
                isRetraction: false,
                timestamp: delay ?? location.timestamp,
              ),
            );
          } on FormatException {
            continue;
          }
        }
      }
    }
  }
  return result;
}

/// Parses an xmpp_stone message, preserving namespace declarations.
List<LocationEvent> parseLocationXmppEvents(XmppElement message) {
  try {
    return parseLocationEvents(
      xml.XmlDocument.parse(message.buildXmlString()).rootElement,
    );
  } on xml.XmlParserException {
    return [];
  }
}

/// In-memory state keyed by the publishing account's bare JID.
class LocationEventTracker {
  final Map<String, LocationEvent> _current = {};
  final Map<String, DateTime> _watermarks = {};

  Map<String, LocationEvent> get current => Map.unmodifiable(_current);

  /// Applies an event, returning whether it changed the visible state.
  /// Timestamped events older than the last timestamped event are ignored.
  /// Untimestamped events are applied in arrival order; their ordering cannot
  /// be established reliably. Retractions only remove their matching item.
  bool apply(LocationEvent event) {
    final previous = _current[event.bareJid];
    if (event.isRetraction &&
        (previous == null || previous.itemId != event.itemId)) {
      return false;
    }
    final time = event.timestamp;
    final watermark = _watermarks[event.bareJid];
    if (time != null && watermark != null && time.isBefore(watermark)) {
      return false;
    }
    if (time != null) _watermarks[event.bareJid] = time;
    if (event.location == null) {
      return _current.remove(event.bareJid) != null;
    }
    _current[event.bareJid] = event;
    return true;
  }

  /// Parses and applies all location events in a message.
  bool handleMessage(xml.XmlElement message) {
    var changed = false;
    for (final event in parseLocationEvents(message)) {
      if (apply(event)) changed = true;
    }
    return changed;
  }
}
