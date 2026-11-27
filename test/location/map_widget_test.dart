import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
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
    expect(find.textContaining('Select a raster MBTiles file'), findsOneWidget);
    expect(find.byTooltip('Select raster MBTiles'), findsOneWidget);
  });
}
