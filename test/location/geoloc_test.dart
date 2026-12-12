import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/location/geoloc.dart';
import 'package:xml/xml.dart' as xml;

void main() {
  test('round trips standard fields and escapes XML', () {
    final location = GeoLocation(
      lat: -90,
      lon: 180,
      alt: -10,
      accuracy: 1e-8,
      area: 'A & B',
      regioncode: 'NY',
      description: '<home>',
      language: 'en',
      timestamp: DateTime.utc(2024, 1, 2),
      uri: 'https://example.org/',
    );
    final element = location.toXmppElement();
    final result = GeoLocation.fromXmppElement(element);
    expect(result.lat, -90);
    expect(result.lon, 180);
    expect(result.accuracy, 1e-8);
    expect(result.area, 'A & B');
    expect(result.description, '<home>');
    expect(result.regioncode, 'NY');
    expect(result.language, 'en');
    expect(result.timestamp, DateTime.utc(2024, 1, 2));
    expect(location.toXml().name.namespaceUri, geolocNamespace);
    expect(
      location.toXml().childElements.every(
        (e) => e.name.namespaceUri == geolocNamespace,
      ),
      isTrue,
    );
  });

  test('accepts prefixed namespace and ignores foreign children', () {
    final element = xml.XmlDocument.parse('''
      <g:geoloc xmlns:g="$geolocNamespace" xmlns:f="urn:foreign">
        <f:lat>99</f:lat><g:lat>12.5</g:lat><g:lon>-45</g:lon>
      </g:geoloc>''').rootElement;
    final result = GeoLocation.fromXml(element);
    expect(result.lat, 12.5);
    expect(result.lon, -45);
  });

  test('rejects invalid coordinates, decimals and namespaces', () {
    expect(() => GeoLocation(lat: 90.01), throwsArgumentError);
    expect(() => GeoLocation(lon: -180.01), throwsArgumentError);
    expect(() => GeoLocation(lat: double.nan), throwsArgumentError);
    expect(() => GeoLocation(alt: double.infinity), throwsArgumentError);
    for (final source in [
      '<geoloc><lat>1</lat></geoloc>',
      '<geoloc xmlns="$geolocNamespace"><lat>91</lat></geoloc>',
      '<geoloc xmlns="$geolocNamespace"><lon>NaN</lon></geoloc>',
      '<geoloc xmlns="$geolocNamespace"><lat>1e2</lat></geoloc>',
      '<geoloc xmlns="$geolocNamespace"><lat>1</lat><lat>2</lat></geoloc>',
      '<geoloc xmlns="$geolocNamespace"><timestamp>invalid</timestamp></geoloc>',
    ]) {
      expect(
        () => GeoLocation.fromXml(xml.XmlDocument.parse(source).rootElement),
        throwsFormatException,
      );
    }
  });

  test('empty payload and partial coordinates are valid', () {
    expect(GeoLocation.fromXml(GeoLocation().toXml()).lat, isNull);
    expect(GeoLocation.fromXml(GeoLocation(lon: -180).toXml()).lon, -180);
  });

  group('geoLocationFromUri', () {
    test('parses a bare coordinate pair', () {
      final location = geoLocationFromUri('geo:52.1,4.3');
      expect(location, isNotNull);
      expect(location!.lat, 52.1);
      expect(location.lon, 4.3);
      expect(location.accuracy, isNull);
    });

    test('parses the uncertainty parameter as accuracy', () {
      final location = geoLocationFromUri('geo:52.1,4.3;u=10');
      expect(location, isNotNull);
      expect(location!.accuracy, 10);
    });

    test('ignores unrelated parameters and trims whitespace', () {
      final location = geoLocationFromUri(' geo:-33.8,151.2;crs=wgs84;u=5 ');
      expect(location, isNotNull);
      expect(location!.lat, -33.8);
      expect(location.lon, 151.2);
      expect(location.accuracy, 5);
    });

    test('is case-insensitive about the scheme', () {
      final location = geoLocationFromUri('GEO:10,20');
      expect(location, isNotNull);
      expect(location!.lat, 10);
      expect(location.lon, 20);
    });

    test('rejects non-geo URIs and malformed coordinates', () {
      expect(geoLocationFromUri('https://example.org'), isNull);
      expect(geoLocationFromUri('geo:not-a-number,4.3'), isNull);
      expect(geoLocationFromUri('geo:52.1'), isNull);
      expect(geoLocationFromUri('geo:91,4.3'), isNull);
    });
  });
}
