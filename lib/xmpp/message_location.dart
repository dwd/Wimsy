import 'package:xml/xml.dart' as xml;

import '../location/geoloc.dart';

/// Extracts an inline XEP-0080 payload from a message or forwarded message.
/// Malformed payloads are ignored rather than disrupting message processing.
GeoLocation? locationFromMessageXml(String source) {
  try {
    final root = xml.XmlDocument.parse(source).rootElement;
    final candidates = <xml.XmlElement>[root];
    for (final child in root.childElements) {
      if (child.name.local == 'forwarded') {
        candidates.addAll(
          child.childElements.where((e) => e.name.local == 'message'),
        );
      } else if (const {
        'result',
        'sent',
        'received',
      }.contains(child.name.local)) {
        for (final forwarded in child.childElements.where(
          (e) => e.name.local == 'forwarded',
        )) {
          candidates.addAll(
            forwarded.childElements.where((e) => e.name.local == 'message'),
          );
        }
      }
    }
    for (final message in candidates) {
      for (final child in message.childElements) {
        if (child.name.local == 'geoloc' &&
            child.name.namespaceUri == geolocNamespace) {
          try {
            return GeoLocation.fromXml(child);
          } on FormatException {
            continue;
          }
        }
      }
    }
  } on xml.XmlException {
    return null;
  } on FormatException {
    return null;
  }
  return null;
}
