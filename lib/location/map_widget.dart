import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_vector_tiles/flutter_map_vector_tiles.dart' as vt;
import 'package:flutter_map_vector_tiles_mbtiles/flutter_map_vector_tiles_mbtiles.dart';
import 'package:file_picker/file_picker.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'geofabrik_extract.dart';
import 'geoloc.dart';
import 'map_tiles.dart';

/// Filesystem path to an MBTiles database, supplied at build time.
const defaultMapPath = String.fromEnvironment('MBTILES_PATH');

// Basic OpenMapTiles and Shortbread styling without network fonts or sprites.
final _vectorTheme = const vt.ThemeReader().read({
  'version': 8,
  'name': 'Wimsy offline',
  'layers': [
    {
      'id': 'background',
      'type': 'background',
      'paint': {'background-color': '#f4f1e8'},
    },
    {
      'id': 'landcover',
      'type': 'fill',
      'source': 'map',
      'source-layer': 'landcover',
      'paint': {'fill-color': '#dce8cf'},
    },
    {
      'id': 'landuse',
      'type': 'fill',
      'source': 'map',
      'source-layer': 'landuse',
      'paint': {'fill-color': '#e3ead7'},
    },
    {
      'id': 'water',
      'type': 'fill',
      'source': 'map',
      'source-layer': 'water',
      'paint': {'fill-color': '#a8d1e5'},
    },
    {
      'id': 'waterway',
      'type': 'line',
      'source': 'map',
      'source-layer': 'waterway',
      'paint': {'line-color': '#a8d1e5', 'line-width': 1.5},
    },
    {
      'id': 'buildings',
      'type': 'fill',
      'source': 'map',
      'source-layer': 'building',
      'paint': {'fill-color': '#d5cdc4'},
    },
    {
      'id': 'roads',
      'type': 'line',
      'source': 'map',
      'source-layer': 'transportation',
      'paint': {'line-color': '#ffffff', 'line-width': 2},
    },
    {
      'id': 'places',
      'type': 'symbol',
      'source': 'map',
      'source-layer': 'place',
      'layout': {'text-field': '{name}', 'text-size': 12},
      'paint': {'text-color': '#333333'},
    },
    {
      'id': 'road-names',
      'type': 'symbol',
      'source': 'map',
      'source-layer': 'transportation_name',
      'layout': {
        'text-field': '{name}',
        'text-size': 11,
        'symbol-placement': 'line',
      },
      'paint': {'text-color': '#555555'},
    },
    for (final layer in ['ocean', 'water_polygons'])
      {
        'id': 'shortbread-$layer',
        'type': 'fill',
        'source': 'map',
        'source-layer': layer,
        'paint': {'fill-color': '#a8d1e5'},
      },
    {
      'id': 'shortbread-land',
      'type': 'fill',
      'source': 'map',
      'source-layer': 'land',
      'paint': {'fill-color': '#e3ead7'},
    },
    {
      'id': 'shortbread-water-lines',
      'type': 'line',
      'source': 'map',
      'source-layer': 'water_lines',
      'paint': {'line-color': '#a8d1e5', 'line-width': 1.5},
    },
    {
      'id': 'shortbread-buildings',
      'type': 'fill',
      'source': 'map',
      'source-layer': 'buildings',
      'paint': {'fill-color': '#d5cdc4'},
    },
    {
      'id': 'shortbread-streets',
      'type': 'line',
      'source': 'map',
      'source-layer': 'streets',
      'paint': {'line-color': '#ffffff', 'line-width': 2},
    },
    for (final layer in ['place_labels', 'street_labels'])
      {
        'id': 'shortbread-$layer',
        'type': 'symbol',
        'source': 'map',
        'source-layer': layer,
        'layout': {'text-field': '{name}', 'text-size': 12},
        'paint': {'text-color': '#333333'},
      },
  ],
});

/// Opens the expanded, full-screen map for a single [location], loading
/// the user's saved MBTiles path preference. Used for `geo:` links shared
/// as plain message text (e.g. by other XMPP clients that don't use
/// XEP-0080), so tapping one shows Wimsy's own offline map rather than
/// handing off to an external map application.
Future<void> openLocationMap(
  BuildContext context,
  GeoLocation location, {
  Map<String, GeoLocation> locations = const {},
  String title = 'Shared location',
  GeoLocation? Function()? ownPepLocation,
}) async {
  final prefs = await SharedPreferences.getInstance();
  final path = prefs.getString('location_mbtiles_path') ?? defaultMapPath;
  if (!context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (context) => _ExpandedLocationMap(
        location: location,
        locations: locations,
        path: path,
        title: title,
        ownPepLocation: ownPepLocation,
      ),
    ),
  );
}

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
  MbTilesVectorTileProvider? _vectorTiles;
  int _loadGeneration = 0;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _loadMap();
  }

  Future<void> _loadMap() async {
    final generation = ++_loadGeneration;
    _vectorTiles?.dispose();
    _vectorTiles = null;
    _tiles = null;
    _loading = widget.path.isNotEmpty;
    if (!_loading) return;
    MbTilesVectorTileProvider? archive;
    try {
      archive = await MbTilesVectorTileProvider.open(widget.path);
      if (!mounted || generation != _loadGeneration) {
        archive.dispose();
        return;
      }
      if (archive.metadata.isVector) {
        _vectorTiles = archive;
      } else {
        archive.dispose();
        _tiles = openMapTiles(widget.path);
      }
    } catch (_) {
      archive?.dispose();
    }
    if (mounted && generation == _loadGeneration) {
      setState(() => _loading = false);
    }
  }

  @override
  void dispose() {
    _loadGeneration++;
    _vectorTiles?.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(LocationMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      _loadMap();
    }
  }

  @override
  Widget build(BuildContext context) {
    final points = widget.locations
        .where((location) => location.lat != null && location.lon != null)
        .map((location) => LatLng(location.lat!, location.lon!))
        .toList();
    final labelPoints = widget.labels.values
        .where((location) => location.lat != null && location.lon != null)
        .map((location) => LatLng(location.lat!, location.lon!))
        .toList();
    final allPoints = [...points, ...labelPoints];
    if (allPoints.isEmpty) {
      return const Center(child: Text('No coordinates available'));
    }
    final tiles = _tiles;
    final vectorTiles = _vectorTiles;
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (tiles == null && vectorTiles == null) {
      return Center(
        child: Text(
          'Offline map unavailable\n${allPoints.first.latitude}, ${allPoints.first.longitude}',
          textAlign: TextAlign.center,
        ),
      );
    }
    final cameraFit = allPoints.length > 1
        ? CameraFit.coordinates(
            coordinates: allPoints,
            padding: const EdgeInsets.all(48),
          )
        : null;
    return FlutterMap(
      key: ValueKey(widget.path),
      options: MapOptions(
        initialCenter: allPoints.first,
        initialZoom: 13,
        initialCameraFit: cameraFit,
      ),
      children: [
        if (tiles != null) TileLayer(tileProvider: tiles),
        if (vectorTiles != null)
          vt.VectorTileLayer(
            theme: _vectorTheme,
            tileProviders: vt.TileProviders({'map': vectorTiles}),
          ),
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
        if (vectorTiles != null)
          const Positioned(
            bottom: 0,
            right: 0,
            left: 0,
            child: Align(
              alignment: Alignment.bottomRight,
              child: ColoredBox(
                color: Colors.white70,
                child: Text(
                  '© OpenStreetMap contributors · OpenMapTiles',
                  style: TextStyle(fontSize: 10, color: Colors.black),
                  textAlign: TextAlign.right,
                ),
              ),
            ),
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
    this.title = 'Locations',
    this.ownPepLocation,
  });

  final GeoLocation location;
  final Map<String, GeoLocation> locations;
  final String path;
  final bool interactive;
  final String title;

  /// Supplies our own account's most recently published XEP-0080/PEP
  /// location, used by the expanded map's "download map for my location"
  /// action when the device itself has no positioning support.
  final GeoLocation? Function()? ownPepLocation;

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
          title: widget.title,
          ownPepLocation: widget.ownPepLocation,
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
    this.title = 'Locations',
    this.ownPepLocation,
  });
  final GeoLocation location;
  final Map<String, GeoLocation> locations;
  final String path;
  final String title;
  final GeoLocation? Function()? ownPepLocation;
  @override
  State<_ExpandedLocationMap> createState() => _ExpandedLocationMapState();
}

class _ExpandedLocationMapState extends State<_ExpandedLocationMap> {
  late String path = widget.path;
  final _downloadManager = GeofabrikDownloadManager.instance;

  @override
  void initState() {
    super.initState();
    _downloadManager.state.addListener(_onDownloadStateChanged);
  }

  @override
  void dispose() {
    _downloadManager.state.removeListener(_onDownloadStateChanged);
    super.dispose();
  }

  void _onDownloadStateChanged() {
    // The download continues even after this screen is closed, but while
    // it's open, reflect the latest file once it lands.
    if (_downloadManager.state.value == null) {
      SharedPreferences.getInstance().then((prefs) {
        final updated = prefs.getString('location_mbtiles_path');
        if (mounted && updated != null) setState(() => path = updated);
      });
    }
  }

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

  Future<void> _downloadMap() async {
    await _downloadManager.start(
      ScaffoldMessenger.of(context),
      ownPepLocation: widget.ownPepLocation,
    );
  }

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<GeofabrikDownloadState?>(
        valueListenable: _downloadManager.state,
        builder: (context, downloadState, child) => Scaffold(
          appBar: AppBar(
            title: Text(widget.title),
            actions: [
              IconButton(
                onPressed: downloadState == null ? _downloadMap : null,
                icon: const Icon(Icons.download),
                tooltip: 'Download map for my location',
              ),
              IconButton(
                onPressed: _selectMap,
                icon: const Icon(Icons.folder_open),
                tooltip: 'Select MBTiles',
              ),
            ],
          ),
          body: Column(
            children: [
              if (downloadState != null) ...[
                LinearProgressIndicator(value: downloadState.fraction),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  child: Text(downloadState.label),
                ),
              ],
              if (path.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(8),
                  child: Text(
                    'Download a free Shortbread map extract for your current location from Geofabrik using the download button above, or select a raster, Shortbread or OpenMapTiles vector MBTiles file manually (also available at extract.bbbike.org).',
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
        ),
      );
}

/// A full-screen map showing every contact currently sharing their
/// location via XEP-0080 PEP, updating live as [locationsListenable]
/// changes. Unlike [LocationMapPreview], there is no single primary
/// location: every entry in [locationsListenable] is rendered as an equally
/// weighted, labeled marker, and the camera fits them all on open.
class AllContactsLocationsMap extends StatefulWidget {
  const AllContactsLocationsMap({
    super.key,
    required this.locationsListenable,
    required this.labelsBuilder,
    this.path = defaultMapPath,
    this.ownPepLocation,
  });

  /// Notifies this screen whenever the available locations may have
  /// changed, so it re-reads [labelsBuilder].
  final Listenable locationsListenable;

  /// Supplies the current set of labeled locations; called again whenever
  /// [locationsListenable] notifies.
  final Map<String, GeoLocation> Function() labelsBuilder;
  final String path;

  /// Supplies our own account's most recently published XEP-0080/PEP
  /// location, used by the "download map for my location" action when the
  /// device itself has no positioning support.
  final GeoLocation? Function()? ownPepLocation;

  @override
  State<AllContactsLocationsMap> createState() =>
      _AllContactsLocationsMapState();
}

class _AllContactsLocationsMapState extends State<AllContactsLocationsMap> {
  String? _path;
  final _downloadManager = GeofabrikDownloadManager.instance;

  @override
  void initState() {
    super.initState();
    _downloadManager.state.addListener(_onDownloadStateChanged);
    SharedPreferences.getInstance().then((prefs) {
      if (mounted) {
        setState(
          () => _path = prefs.getString('location_mbtiles_path') ?? widget.path,
        );
      }
    });
  }

  @override
  void dispose() {
    _downloadManager.state.removeListener(_onDownloadStateChanged);
    super.dispose();
  }

  void _onDownloadStateChanged() {
    // The download continues even after this screen is closed, but while
    // it's open, reflect the latest file once it lands.
    if (_downloadManager.state.value == null) {
      SharedPreferences.getInstance().then((prefs) {
        final updated = prefs.getString('location_mbtiles_path');
        if (mounted && updated != null) setState(() => _path = updated);
      });
    }
  }

  Future<void> _selectMap() async {
    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['mbtiles'],
    );
    final selected = result.isEmpty ? null : result.single.path;
    if (selected == null || !mounted) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('location_mbtiles_path', selected);
    if (mounted) setState(() => _path = selected);
  }

  Future<void> _downloadMap() async {
    await _downloadManager.start(
      ScaffoldMessenger.of(context),
      ownPepLocation: widget.ownPepLocation,
    );
  }

  @override
  Widget build(BuildContext context) {
    final path = _path ?? widget.path;
    return ValueListenableBuilder<GeofabrikDownloadState?>(
      valueListenable: _downloadManager.state,
      builder: (context, downloadState, child) => Scaffold(
        appBar: AppBar(
          title: const Text('Contact locations'),
          actions: [
            IconButton(
              onPressed: downloadState == null ? _downloadMap : null,
              icon: const Icon(Icons.download),
              tooltip: 'Download map for my location',
            ),
            IconButton(
              onPressed: _selectMap,
              icon: const Icon(Icons.folder_open),
              tooltip: 'Select MBTiles',
            ),
          ],
        ),
        body: Column(
          children: [
            if (downloadState != null) ...[
              LinearProgressIndicator(value: downloadState.fraction),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 4,
                ),
                child: Text(downloadState.label),
              ),
            ],
            if (path.isEmpty)
              const Padding(
                padding: EdgeInsets.all(8),
                child: Text(
                  'Download a free Shortbread map extract for your current location from Geofabrik using the download button above, or select a raster, Shortbread or OpenMapTiles vector MBTiles file manually (also available at extract.bbbike.org).',
                ),
              ),
            Expanded(
              child: AnimatedBuilder(
                animation: widget.locationsListenable,
                builder: (context, child) {
                  return LocationMap(
                    locations: const [],
                    labels: widget.labelsBuilder(),
                    path: path,
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
