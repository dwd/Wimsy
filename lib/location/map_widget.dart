import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:file_picker/file_picker.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'geoloc.dart';
import 'map_tiles.dart';

/// Filesystem path to a raster MBTiles database, supplied at build time.
const defaultMapPath = String.fromEnvironment('MBTILES_PATH');

/// An offline map. Locations without both coordinates are omitted.
class LocationMap extends StatefulWidget {
  const LocationMap({
    super.key,
    required this.locations,
    this.labels = const {},
    this.path = defaultMapPath,
  });

  final List<GeoLocation> locations;
  final Map<String, GeoLocation> labels;
  final String path;

  @override
  State<LocationMap> createState() => _LocationMapState();
}

class _LocationMapState extends State<LocationMap> {
  TileProvider? _tiles;

  @override
  void initState() {
    super.initState();
    _tiles = openMapTiles(widget.path);
  }

  @override
  void didUpdateWidget(LocationMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      _tiles = openMapTiles(widget.path);
    }
  }

  @override
  Widget build(BuildContext context) {
    final points = widget.locations
        .where((location) => location.lat != null && location.lon != null)
        .map((location) => LatLng(location.lat!, location.lon!))
        .toList();
    if (points.isEmpty) {
      return const Center(child: Text('No coordinates available'));
    }
    final tiles = _tiles;
    if (tiles == null) {
      return Center(
        child: Text(
          'Offline map unavailable\n${points.first.latitude}, ${points.first.longitude}',
          textAlign: TextAlign.center,
        ),
      );
    }
    return FlutterMap(
      key: ValueKey(widget.path),
      options: MapOptions(initialCenter: points.first, initialZoom: 13),
      children: [
        TileLayer(tileProvider: tiles),
        MarkerLayer(
          markers: [
            for (final point in points)
              Marker(
                point: point,
                child: const Icon(
                  Icons.location_on,
                  color: Colors.red,
                  size: 36,
                ),
              ),
            for (final entry in widget.labels.entries)
              if (entry.value.lat != null && entry.value.lon != null)
                Marker(
                  point: LatLng(entry.value.lat!, entry.value.lon!),
                  width: 110,
                  height: 55,
                  child: Column(
                    children: [
                      const Icon(Icons.location_on, color: Colors.blue),
                      Text(
                        entry.key,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
          ],
        ),
      ],
    );
  }
}

/// A compact, tappable location preview and its expanded conversation map.
class LocationMapPreview extends StatefulWidget {
  const LocationMapPreview({
    super.key,
    required this.location,
    this.locations = const {},
    this.path = defaultMapPath,
    this.interactive = true,
  });

  final GeoLocation location;
  final Map<String, GeoLocation> locations;
  final String path;
  final bool interactive;

  @override
  State<LocationMapPreview> createState() => _LocationMapPreviewState();
}

class _LocationMapPreviewState extends State<LocationMapPreview> {
  String? _path;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((prefs) {
      if (mounted) {
        setState(
          () => _path = prefs.getString('location_mbtiles_path') ?? widget.path,
        );
      }
    });
  }

  Future<void> _openMap() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => _ExpandedLocationMap(
          location: widget.location,
          locations: widget.locations,
          path: _path ?? widget.path,
        ),
      ),
    );
    final prefs = await SharedPreferences.getInstance();
    if (mounted) {
      setState(
        () => _path = prefs.getString('location_mbtiles_path') ?? widget.path,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 300,
      height: 160,
      child: InkWell(
        onTap: widget.interactive ? _openMap : null,
        child: IgnorePointer(
          child: LocationMap(
            locations: [widget.location],
            path: _path ?? widget.path,
          ),
        ),
      ),
    );
  }
}

class _ExpandedLocationMap extends StatefulWidget {
  const _ExpandedLocationMap({
    required this.location,
    required this.locations,
    required this.path,
  });
  final GeoLocation location;
  final Map<String, GeoLocation> locations;
  final String path;
  @override
  State<_ExpandedLocationMap> createState() => _ExpandedLocationMapState();
}

class _ExpandedLocationMapState extends State<_ExpandedLocationMap> {
  late String path = widget.path;

  Future<void> _selectMap() async {
    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['mbtiles'],
    );
    final selected = result.isEmpty ? null : result.single.path;
    if (selected == null || !mounted) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('location_mbtiles_path', selected);
    if (mounted) setState(() => path = selected);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Locations'),
      actions: [
        IconButton(
          onPressed: _selectMap,
          icon: const Icon(Icons.folder_open),
          tooltip: 'Select raster MBTiles',
        ),
      ],
    ),
    body: Column(
      children: [
        if (path.isEmpty)
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text(
              'Select a raster MBTiles file. A free Natural Earth sample is available at github.com/klokantech/vector-tiles-sample/releases.',
            ),
          ),
        Expanded(
          child: LocationMap(
            locations: [widget.location],
            labels: widget.locations,
            path: path,
          ),
        ),
      ],
    ),
  );
}
