import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:wimsy/location/device_location.dart';
import 'package:wimsy/location/geofabrik_extract.dart';
import 'package:wimsy/location/geoloc.dart';

GeofabrikRegion _square({
  required String id,
  required String? parent,
  required String pbfUrl,
  required double minLat,
  required double maxLat,
  required double minLon,
  required double maxLon,
}) {
  return GeofabrikRegion(
    id: id,
    name: id,
    parent: parent,
    pbfUrl: pbfUrl,
    polygons: [
      [
        [
          [minLon, minLat],
          [maxLon, minLat],
          [maxLon, maxLat],
          [minLon, maxLat],
          [minLon, minLat],
        ],
      ],
    ],
  );
}

void main() {
  group('GeofabrikDownloadState', () {
    test('reports an indeterminate fraction before downloading starts', () {
      const state = GeofabrikDownloadState(
        stage: GeofabrikDownloadStage.fetchingIndex,
      );
      expect(state.fraction, isNull);
      expect(state.label, contains('map regions'));
    });

    test('reports a determinate fraction and byte counts while downloading', () {
      const state = GeofabrikDownloadState(
        stage: GeofabrikDownloadStage.downloading,
        regionName: 'Liechtenstein',
        received: 1024 * 1024,
        total: 4 * 1024 * 1024,
      );
      expect(state.fraction, closeTo(0.25, 1e-9));
      expect(state.label, contains('Liechtenstein'));
      expect(state.label, contains('1.0 / 4.0 MB'));
    });

    test('reports an indeterminate fraction when total size is unknown', () {
      const state = GeofabrikDownloadState(
        stage: GeofabrikDownloadStage.downloading,
        regionName: 'Liechtenstein',
        received: 1024 * 1024,
      );
      expect(state.fraction, isNull);
      expect(state.label, isNot(contains('/')));
    });
  });

  group('GeofabrikDownloadManager', () {
    testWidgets(
      'start() is a no-op while a download is already in progress',
      (tester) async {
        final manager = GeofabrikDownloadManager.instance;
        manager.state.value = const GeofabrikDownloadState(
          stage: GeofabrikDownloadStage.downloading,
        );
        addTearDown(() => manager.state.value = null);

        late ScaffoldMessengerState messenger;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) {
                messenger = ScaffoldMessenger.of(context);
                return const SizedBox();
              },
            ),
          ),
        );

        final result = await manager.start(messenger);
        expect(result, isNull);
      },
    );

  });

  group('resolveGeofabrikLocation', () {
    test('uses the device fix when one is available', () {
      final location = resolveGeofabrikLocation(
        DeviceLocationResult.success(GeoLocation(lat: 1, lon: 2)),
        ownPepLocation: () => GeoLocation(lat: 47.14, lon: 9.52),
      );
      expect(location?.lat, 1);
      expect(location?.lon, 2);
    });

    test(
      'falls back to the own-account PEP location when the device has no '
      'positioning support',
      () {
        final location = resolveGeofabrikLocation(
          const DeviceLocationResult.failure(
            DeviceLocationFailure.unsupportedPlatform,
          ),
          ownPepLocation: () => GeoLocation(lat: 47.14, lon: 9.52),
        );
        expect(location?.lat, 47.14);
        expect(location?.lon, 9.52);
      },
    );

    test(
      'returns null when the device has no positioning support and no own '
      'PEP location is known',
      () {
        final location = resolveGeofabrikLocation(
          const DeviceLocationResult.failure(
            DeviceLocationFailure.unsupportedPlatform,
          ),
          ownPepLocation: () => null,
        );
        expect(location, isNull);
      },
    );

    test(
      'does not fall back for failures other than unsupportedPlatform',
      () {
        final location = resolveGeofabrikLocation(
          const DeviceLocationResult.failure(
            DeviceLocationFailure.permissionDenied,
          ),
          ownPepLocation: () => GeoLocation(lat: 47.14, lon: 9.52),
        );
        expect(location, isNull);
      },
    );
  });

  group('geofabrikRegionContains', () {
    test('is true for a point inside the polygon', () {
      final region = _square(
        id: 'europe/liechtenstein',
        parent: 'europe',
        pbfUrl:
            'https://download.geofabrik.de/europe/liechtenstein/liechtenstein-latest.osm.pbf',
        minLat: 47,
        maxLat: 47.3,
        minLon: 9.4,
        maxLon: 9.6,
      );
      expect(geofabrikRegionContains(region, 47.14, 9.52), isTrue);
    });

    test('is false for a point outside the polygon', () {
      final region = _square(
        id: 'europe/liechtenstein',
        parent: 'europe',
        pbfUrl:
            'https://download.geofabrik.de/europe/liechtenstein/liechtenstein-latest.osm.pbf',
        minLat: 47,
        maxLat: 47.3,
        minLon: 9.4,
        maxLon: 9.6,
      );
      expect(geofabrikRegionContains(region, 51.5, -0.1), isFalse);
    });
  });

  group('findGeofabrikRegionChain', () {
    test(
      'prefers the smallest (most specific) containing region, then follows parents',
      () {
        final world = _square(
          id: 'world',
          parent: null,
          pbfUrl: 'https://download.geofabrik.de/world-latest.osm.pbf',
          minLat: -90,
          maxLat: 90,
          minLon: -180,
          maxLon: 180,
        );
        final usa = _square(
          id: 'us',
          parent: 'north-america',
          pbfUrl: 'https://download.geofabrik.de/north-america/us/us-latest.osm.pbf',
          minLat: 20,
          maxLat: 50,
          minLon: -130,
          maxLon: -60,
        );
        final northAmerica = _square(
          id: 'north-america',
          parent: 'world',
          pbfUrl: 'https://download.geofabrik.de/north-america-latest.osm.pbf',
          minLat: 5,
          maxLat: 85,
          minLon: -170,
          maxLon: -50,
        );
        final virginIslands = _square(
          id: 'us/us-virgin-islands',
          parent: 'us',
          pbfUrl:
              'https://download.geofabrik.de/north-america/us/us-virgin-islands/us-virgin-islands-latest.osm.pbf',
          minLat: 17.6,
          maxLat: 18.5,
          minLon: -65.1,
          maxLon: -64.5,
        );
        final regions = [world, usa, northAmerica, virginIslands];

        final chain = findGeofabrikRegionChain(regions, 18.0, -64.8);
        expect(
          chain.map((r) => r.id),
          ['us/us-virgin-islands', 'us', 'north-america', 'world'],
        );
      },
    );

    test('returns an empty chain when no region contains the point', () {
      final usa = _square(
        id: 'us',
        parent: 'north-america',
        pbfUrl: 'https://download.geofabrik.de/north-america/us/us-latest.osm.pbf',
        minLat: 20,
        maxLat: 50,
        minLon: -130,
        maxLon: -60,
      );
      expect(findGeofabrikRegionChain([usa], 51.5, -0.1), isEmpty);
    });
  });

  group('findGeofabrikShortbreadExtract', () {
    test(
      'finds a Shortbread extract published in the parent directory listing',
      () async {
        final virginIslands = _square(
          id: 'us/us-virgin-islands',
          parent: 'us',
          pbfUrl:
              'https://download.geofabrik.de/north-america/us/us-virgin-islands/us-virgin-islands-latest.osm.pbf',
          minLat: 17.6,
          maxLat: 18.5,
          minLon: -65.1,
          maxLon: -64.5,
        );
        final client = MockClient((request) async {
          if (request.url.toString() ==
              'https://download.geofabrik.de/north-america/us/') {
            return http.Response(
              '<a href="us-virgin-islands-shortbread-1.0.mbtiles">link</a>',
              200,
            );
          }
          return http.Response('not found', 404);
        });

        final match = await findGeofabrikShortbreadExtract(
          [virginIslands],
          client: client,
        );
        expect(match, isNotNull);
        expect(match!.$1.id, 'us/us-virgin-islands');
        expect(
          match.$2,
          'https://download.geofabrik.de/north-america/us/us-virgin-islands-shortbread-1.0.mbtiles',
        );
      },
    );

    test(
      'falls back to a less specific ancestor when no extract is found',
      () async {
        final liechtenstein = _square(
          id: 'europe/liechtenstein',
          parent: 'europe',
          pbfUrl:
              'https://download.geofabrik.de/europe/liechtenstein/liechtenstein-latest.osm.pbf',
          minLat: 47,
          maxLat: 47.3,
          minLon: 9.4,
          maxLon: 9.6,
        );
        final europe = _square(
          id: 'europe',
          parent: null,
          pbfUrl: 'https://download.geofabrik.de/europe-latest.osm.pbf',
          minLat: 35,
          maxLat: 71,
          minLon: -25,
          maxLon: 45,
        );
        final client = MockClient((request) async {
          if (request.url.toString() == 'https://download.geofabrik.de/') {
            return http.Response(
              '<a href="europe-shortbread-1.0.mbtiles">link</a>',
              200,
            );
          }
          return http.Response('not found', 404);
        });

        final match = await findGeofabrikShortbreadExtract(
          [liechtenstein, europe],
          client: client,
        );
        expect(match, isNotNull);
        expect(match!.$1.id, 'europe');
      },
    );

    test('returns null when no region in the chain has an extract', () async {
      final liechtenstein = _square(
        id: 'europe/liechtenstein',
        parent: 'europe',
        pbfUrl:
            'https://download.geofabrik.de/europe/liechtenstein/liechtenstein-latest.osm.pbf',
        minLat: 47,
        maxLat: 47.3,
        minLon: 9.4,
        maxLon: 9.6,
      );
      final client = MockClient((request) async => http.Response('', 404));
      final match = await findGeofabrikShortbreadExtract(
        [liechtenstein],
        client: client,
      );
      expect(match, isNull);
    });
  });

  group('fetchGeofabrikIndex', () {
    test('parses regions with Polygon and MultiPolygon geometries', () async {
      final client = MockClient((request) async {
        return http.Response(
          '''
          {
            "type": "FeatureCollection",
            "features": [
              {
                "type": "Feature",
                "properties": {
                  "id": "europe/liechtenstein",
                  "name": "Liechtenstein",
                  "parent": "europe",
                  "urls": {
                    "pbf": "https://download.geofabrik.de/europe/liechtenstein/liechtenstein-latest.osm.pbf"
                  }
                },
                "geometry": {
                  "type": "Polygon",
                  "coordinates": [[[9.4, 47.0], [9.6, 47.0], [9.6, 47.3], [9.4, 47.3], [9.4, 47.0]]]
                }
              },
              {
                "type": "Feature",
                "properties": {
                  "id": "us/us-virgin-islands",
                  "name": "US Virgin Islands",
                  "parent": "us",
                  "urls": {
                    "pbf": "https://download.geofabrik.de/north-america/us/us-virgin-islands/us-virgin-islands-latest.osm.pbf"
                  }
                },
                "geometry": {
                  "type": "MultiPolygon",
                  "coordinates": [[[[-65.1, 17.6], [-64.5, 17.6], [-64.5, 18.5], [-65.1, 18.5], [-65.1, 17.6]]]]
                }
              }
            ]
          }
          ''',
          200,
        );
      });

      final regions = await fetchGeofabrikIndex(client: client);
      expect(regions, hasLength(2));
      expect(regions[0].id, 'europe/liechtenstein');
      expect(regions[0].basename, 'liechtenstein');
      expect(regions[1].id, 'us/us-virgin-islands');
      expect(regions[1].basename, 'us-virgin-islands');
      expect(geofabrikRegionContains(regions[0], 47.14, 9.52), isTrue);
      expect(geofabrikRegionContains(regions[1], 18.0, -64.8), isTrue);
    });

    test('throws when the server responds with a non-200 status', () async {
      final client = MockClient((request) async => http.Response('', 500));
      expect(
        () => fetchGeofabrikIndex(client: client),
        throwsA(isA<http.ClientException>()),
      );
    });
  });
}
