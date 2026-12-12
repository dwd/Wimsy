import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_vector_tiles/flutter_map_vector_tiles.dart' as vt;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:wimsy/location/geoloc.dart';
import 'package:wimsy/location/map_widget.dart';

void main() {
  testWidgets('preview opens expanded map with offline guidance', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LocationMapPreview(location: GeoLocation(lat: 51, lon: -1)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Offline map unavailable'), findsOneWidget);
    await tester.tap(find.byType(LocationMapPreview));
    await tester.pumpAndSettle();
    expect(find.text('Locations'), findsOneWidget);
    expect(
      find.textContaining('Download a free Shortbread map extract'),
      findsOneWidget,
    );
    expect(find.byTooltip('Select MBTiles'), findsOneWidget);
    expect(find.byTooltip('Download map for my location'), findsOneWidget);
  });

  testWidgets('opens vector archives and handles a missing replacement', (
    tester,
  ) async {
    final directory = Directory('.dart_tool').createTempSync('map_test_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final path = '${directory.absolute.path}/map.mbtiles';
    final db = sqlite3.open(path);
    db.execute('CREATE TABLE metadata (name TEXT, value TEXT)');
    db.execute("INSERT INTO metadata VALUES ('format', 'pbf')");
    db.execute("INSERT INTO metadata VALUES ('minzoom', '0')");
    db.execute("INSERT INTO metadata VALUES ('maxzoom', '14')");
    db.execute(
      'CREATE TABLE tiles (zoom_level INTEGER, tile_column INTEGER, tile_row INTEGER, tile_data BLOB)',
    );
    db.close();

    Widget map(String path) => MaterialApp(
      home: Scaffold(
        body: LocationMap(
          path: path,
          locations: [GeoLocation(lat: 51, lon: -1)],
        ),
      ),
    );
    await tester.pumpWidget(map(path));
    for (
      var i = 0;
      i < 30 && find.byType(vt.VectorTileLayer).evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
    }
    expect(find.byType(vt.VectorTileLayer), findsOneWidget);
    expect(find.byType(MarkerLayer), findsOneWidget);
    await tester.pumpWidget(map('$path.missing'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    expect(find.textContaining('Offline map unavailable'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
