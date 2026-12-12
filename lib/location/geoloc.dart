import 'package:xml/xml.dart' as xml;
import 'package:xmpp_stone/xmpp_stone.dart';

const String geolocNamespace = 'http://jabber.org/protocol/geoloc';

/// A standalone XEP-0080 payload. Coordinates are decimal degrees; altitude
/// and accuracy are in metres. All fields are optional, including coordinates.
class GeoLocation {
  GeoLocation({
    this.accuracy,
    this.alt,
    this.altaccuracy,
    this.area,
    this.bearing,
    this.building,
    this.country,
    this.countrycode,
    this.datum,
    this.description,
    this.error,
    this.floor,
    this.lat,
    this.locality,
    this.lon,
    this.postalcode,
    this.region,
    this.regioncode,
    this.room,
    this.speed,
    this.street,
    this.text,
    this.timestamp,
    this.tzo,
    this.uri,
    this.language,
  }) {
    for (final entry in _numbers.entries) {
      final value = entry.value;
      if (value != null && !value.isFinite) {
        throw ArgumentError.value(value, entry.key, 'Must be finite');
      }
    }
    if (lat != null && (lat! < -90 || lat! > 90)) {
      throw ArgumentError.value(lat, 'lat', 'Must be between -90 and 90');
    }
    if (lon != null && (lon! < -180 || lon! > 180)) {
      throw ArgumentError.value(lon, 'lon', 'Must be between -180 and 180');
    }
  }

  final double? accuracy, alt, altaccuracy, bearing, error, lat, lon, speed;
  final String? area,
      building,
      country,
      countrycode,
      datum,
      description,
      floor,
      locality,
      postalcode,
      region,
      regioncode,
      room,
      street,
      text,
      tzo,
      uri,
      language;
  final DateTime? timestamp;

  Map<String, double?> get _numbers => {
    'accuracy': accuracy,
    'alt': alt,
    'altaccuracy': altaccuracy,
    'bearing': bearing,
    'error': error,
    'lat': lat,
    'lon': lon,
    'speed': speed,
  };

  /// Parses a namespace-aware XML element. Invalid known values are rejected.
  factory GeoLocation.fromXml(xml.XmlElement element) {
    if (element.name.local != 'geoloc' ||
        element.name.namespaceUri != geolocNamespace) {
      throw const FormatException('Expected a XEP-0080 geoloc element');
    }
    final fields = <String, String>{};
    const names = {
      'accuracy',
      'alt',
      'altaccuracy',
      'area',
      'bearing',
      'building',
      'country',
      'countrycode',
      'datum',
      'description',
      'error',
      'floor',
      'lat',
      'locality',
      'lon',
      'postalcode',
      'region',
      'regioncode',
      'room',
      'speed',
      'street',
      'text',
      'timestamp',
      'tzo',
      'uri',
    };
    for (final child in element.childElements) {
      final name = child.name.local;
      if (child.name.namespaceUri != geolocNamespace || !names.contains(name)) {
        continue;
      }
      if (fields.containsKey(name) || child.childElements.isNotEmpty) {
        throw FormatException('Invalid geoloc field: $name');
      }
      fields[name] = child.innerText;
    }
    double? number(String name) {
      final value = fields[name]?.trim();
      if (value == null) return null;
      if (!RegExp(r'^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$').hasMatch(value)) {
        throw FormatException('Invalid decimal for $name');
      }
      final parsed = double.tryParse(value);
      if (parsed == null || !parsed.isFinite) {
        throw FormatException('Invalid decimal for $name');
      }
      return parsed;
    }

    final timestampText = fields['timestamp'];
    final timestamp = timestampText == null
        ? null
        : DateTime.tryParse(timestampText);
    if (timestampText != null && timestamp == null) {
      throw const FormatException('Invalid geoloc timestamp');
    }
    try {
      return GeoLocation(
        accuracy: number('accuracy'),
        alt: number('alt'),
        altaccuracy: number('altaccuracy'),
        area: fields['area'],
        bearing: number('bearing'),
        building: fields['building'],
        country: fields['country'],
        countrycode: fields['countrycode'],
        datum: fields['datum'],
        description: fields['description'],
        error: number('error'),
        floor: fields['floor'],
        lat: number('lat'),
        locality: fields['locality'],
        lon: number('lon'),
        postalcode: fields['postalcode'],
        region: fields['region'],
        regioncode: fields['regioncode'],
        room: fields['room'],
        speed: number('speed'),
        street: fields['street'],
        text: fields['text'],
        timestamp: timestamp,
        tzo: fields['tzo'],
        uri: fields['uri'],
        language: element.getAttribute(
          'lang',
          namespaceUri: 'http://www.w3.org/XML/1998/namespace',
        ),
      );
    } on ArgumentError catch (error) {
      throw FormatException('Invalid geoloc: $error');
    }
  }

  /// Parses an xmpp_stone payload, including its namespace declarations.
  factory GeoLocation.fromXmppElement(XmppElement element) =>
      GeoLocation.fromXml(
        xml.XmlDocument.parse(element.buildXmlString()).rootElement,
      );

  /// Builds a payload suitable for embedding in an xmpp_stone stanza.
  XmppElement toXmppElement() {
    final root = XmppElement()..name = 'geoloc';
    root.addAttribute(XmppAttribute('xmlns', geolocNamespace));
    if (language != null) {
      root.addAttribute(XmppAttribute('xml:lang', language));
    }
    final values = <String, String?>{
      'accuracy': _decimal(accuracy),
      'alt': _decimal(alt),
      'altaccuracy': _decimal(altaccuracy),
      'area': area,
      'bearing': _decimal(bearing),
      'building': building,
      'country': country,
      'countrycode': countrycode,
      'datum': datum,
      'description': description,
      'error': _decimal(error),
      'floor': floor,
      'lat': _decimal(lat),
      'locality': locality,
      'lon': _decimal(lon),
      'postalcode': postalcode,
      'region': region,
      'regioncode': regioncode,
      'room': room,
      'speed': _decimal(speed),
      'street': street,
      'text': text,
      'timestamp': timestamp?.toUtc().toIso8601String(),
      'tzo': tzo,
      'uri': uri,
    };
    for (final entry in values.entries) {
      if (entry.value != null) {
        root.addChild(
          XmppElement()
            ..name = entry.key
            ..textValue = entry.value,
        );
      }
    }
    return root;
  }

  /// Builds a namespace-aware XML element.
  xml.XmlElement toXml() =>
      xml.XmlDocument.parse(toXmppElement().buildXmlString()).rootElement;
}

/// Parses an RFC 5870 `geo:` URI (e.g. `geo:52.1,4.3;u=10`) into a
/// [GeoLocation]. Returns null if [uri] isn't a valid `geo:` URI with a
/// parseable coordinate pair. Only latitude, longitude and the `u=`
/// (uncertainty/accuracy) parameter are extracted; other parameters and
/// altitude are ignored, since Conversations and similar clients only ever
/// emit those two for plain-text location sharing.
GeoLocation? geoLocationFromUri(String uri) {
  final trimmed = uri.trim();
  if (!trimmed.toLowerCase().startsWith('geo:')) return null;
  final rest = trimmed.substring(4);
  final parts = rest.split(';');
  final coordinates = parts.first.split(',');
  if (coordinates.length < 2) return null;
  final lat = double.tryParse(coordinates[0].trim());
  final lon = double.tryParse(coordinates[1].trim());
  if (lat == null || lon == null) return null;
  double? accuracy;
  for (final param in parts.skip(1)) {
    final equals = param.indexOf('=');
    if (equals < 0) continue;
    final name = param.substring(0, equals).trim().toLowerCase();
    if (name == 'u') {
      accuracy = double.tryParse(param.substring(equals + 1).trim());
    }
  }
  try {
    return GeoLocation(lat: lat, lon: lon, accuracy: accuracy);
  } on ArgumentError {
    return null;
  }
}

// xs:decimal does not allow the exponent notation used by double.toString().
String? _decimal(double? value) {
  if (value == null) return null;
  final parts = value.toString().split('e');
  if (parts.length == 1) return parts[0];
  final negative = parts[0].startsWith('-');
  final mantissa = negative ? parts[0].substring(1) : parts[0];
  final digits = mantissa.replaceAll('.', '');
  final point = !mantissa.contains('.')
      ? mantissa.length
      : mantissa.indexOf('.');
  final position = point + int.parse(parts[1]);
  final expanded = position <= 0
      ? '0.${'0' * -position}$digits'
      : position >= digits.length
      ? '$digits${'0' * (position - digits.length)}'
      : '${digits.substring(0, position)}.${digits.substring(position)}';
  return negative ? '-$expanded' : expanded;
}
