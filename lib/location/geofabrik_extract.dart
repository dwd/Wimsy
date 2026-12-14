// Geofabrik Shortbread MBTiles extract discovery and download.
//
// Geofabrik (https://download.geofabrik.de/) publishes a machine-readable
// region index (`index-v1.json`) describing every region it offers, as a
// GeoJSON FeatureCollection with each feature's boundary polygon. Since
// March 2023 it also publishes "experimental, non-updated" Shortbread
// vector-tile MBTiles extracts for some (not all) regions, placed in the
// directory *above* that region's own download directory and named
// `<region-basename>-shortbread-<version>.mbtiles`. There's no stable field
// in the index for this file (unlike `pbf`), so it's located by probing the
// HTML directory listing instead.
//
// This module: (1) matches a lat/lon against the region index to find the
// most specific containing region and its ancestor chain, (2) walks that
// chain from most to least specific looking for an available Shortbread
// extract, and (3) downloads the matched extract to local storage.
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'device_location.dart';
import 'geoloc.dart';

const String geofabrikIndexUrl = 'https://download.geofabrik.de/index-v1.json';

/// A single region from Geofabrik's `index-v1.json`, with its boundary
/// polygon(s) (as GeoJSON-style `[lon, lat]` ring coordinates) and the `pbf`
/// download URL used to derive where a Shortbread extract might live.
class GeofabrikRegion {
  GeofabrikRegion({
    required this.id,
    required this.name,
    required this.parent,
    required this.pbfUrl,
    required this.polygons,
  });

  final String id;
  final String name;
  final String? parent;
  final String? pbfUrl;

  /// One entry per polygon (a region may be a MultiPolygon); each polygon is
  /// a list of rings (first is the outer ring, rest are holes); each ring is
  /// a list of `[lon, lat]` points.
  final List<List<List<List<double>>>> polygons;

  /// The final path segment of [id], used as the filename prefix Geofabrik
  /// gives Shortbread extracts (e.g. `us/us-virgin-islands` -> `us-virgin-islands`).
  String get basename => id.contains('/') ? id.substring(id.lastIndexOf('/') + 1) : id;
}

/// Fetches and parses Geofabrik's region index. This is a ~3-4MB JSON
/// document, so callers should cache the result rather than refetching it
/// repeatedly.
Future<List<GeofabrikRegion>> fetchGeofabrikIndex({http.Client? client}) async {
  final ownClient = client == null;
  final c = client ?? http.Client();
  try {
    final response = await c.get(Uri.parse(geofabrikIndexUrl));
    if (response.statusCode != 200) {
      throw http.ClientException(
        'Failed to fetch Geofabrik index: HTTP ${response.statusCode}',
      );
    }
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    final features = data['features'] as List<dynamic>;
    final regions = <GeofabrikRegion>[];
    for (final feature in features) {
      final map = feature as Map<String, dynamic>;
      final props = map['properties'] as Map<String, dynamic>;
      final geometry = map['geometry'] as Map<String, dynamic>?;
      final urls = props['urls'] as Map<String, dynamic>?;
      regions.add(
        GeofabrikRegion(
          id: props['id'] as String,
          name: (props['name'] as String?) ?? props['id'] as String,
          parent: props['parent'] as String?,
          pbfUrl: urls?['pbf'] as String?,
          polygons: geometry == null ? [] : _parsePolygons(geometry),
        ),
      );
    }
    return regions;
  } finally {
    if (ownClient) c.close();
  }
}

List<List<List<List<double>>>> _parsePolygons(Map<String, dynamic> geometry) {
  final type = geometry['type'] as String?;
  final coordinates = geometry['coordinates'];
  if (coordinates == null) return [];
  if (type == 'Polygon') {
    return [_toRings(coordinates as List<dynamic>)];
  } else if (type == 'MultiPolygon') {
    return (coordinates as List<dynamic>)
        .map((polygon) => _toRings(polygon as List<dynamic>))
        .toList();
  }
  return [];
}

List<List<double>> _toRing(List<dynamic> ring) => ring
    .map(
      (point) => [
        ((point as List<dynamic>)[0] as num).toDouble(),
        (point[1] as num).toDouble(),
      ],
    )
    .toList();

List<List<List<double>>> _toRings(List<dynamic> polygon) =>
    polygon.map((ring) => _toRing(ring as List<dynamic>)).toList();

/// Standard ray-casting point-in-ring test; `point` and ring vertices are
/// `[lon, lat]` pairs.
bool _pointInRing(double lon, double lat, List<List<double>> ring) {
  var inside = false;
  for (var i = 0, j = ring.length - 1; i < ring.length; j = i++) {
    final xi = ring[i][0], yi = ring[i][1];
    final xj = ring[j][0], yj = ring[j][1];
    final crosses =
        ((yi > lat) != (yj > lat)) &&
        (lon < (xj - xi) * (lat - yi) / (yj - yi) + xi);
    if (crosses) inside = !inside;
  }
  return inside;
}

bool _pointInPolygon(double lon, double lat, List<List<List<double>>> polygon) {
  if (polygon.isEmpty || !_pointInRing(lon, lat, polygon.first)) return false;
  // Remaining rings are holes: being inside any of them excludes the point.
  for (var i = 1; i < polygon.length; i++) {
    if (_pointInRing(lon, lat, polygon[i])) return false;
  }
  return true;
}

/// Whether [region]'s boundary contains the given point.
bool geofabrikRegionContains(GeofabrikRegion region, double lat, double lon) =>
    region.polygons.any((polygon) => _pointInPolygon(lon, lat, polygon));

double _ringArea(List<List<double>> ring) {
  var area = 0.0;
  for (var i = 0; i < ring.length; i++) {
    final p1 = ring[i];
    final p2 = ring[(i + 1) % ring.length];
    area += p1[0] * p2[1] - p2[0] * p1[1];
  }
  return area.abs() / 2;
}

double _regionArea(GeofabrikRegion region) => region.polygons.fold(
  0.0,
  (total, polygon) => total + (polygon.isEmpty ? 0 : _ringArea(polygon.first)),
);

/// Finds the chain of regions containing ([lat], [lon]), starting with the
/// smallest (most specific, e.g. a US state) and following `parent` links up
/// to the broadest ancestor (e.g. a continent). Regions whose polygon
/// doesn't contain the point, or that aren't reachable as an ancestor of the
/// smallest match, are excluded.
List<GeofabrikRegion> findGeofabrikRegionChain(
  List<GeofabrikRegion> regions,
  double lat,
  double lon,
) {
  final byId = {for (final region in regions) region.id: region};
  GeofabrikRegion? smallest;
  var smallestArea = double.infinity;
  for (final region in regions) {
    if (region.polygons.isEmpty) continue;
    if (!geofabrikRegionContains(region, lat, lon)) continue;
    final area = _regionArea(region);
    if (area < smallestArea) {
      smallestArea = area;
      smallest = region;
    }
  }
  if (smallest == null) return [];
  final chain = <GeofabrikRegion>[smallest];
  var current = smallest;
  while (current.parent != null) {
    final next = byId[current.parent];
    if (next == null || chain.contains(next)) break;
    chain.add(next);
    current = next;
  }
  return chain;
}

String _dirname(String url) {
  final uri = Uri.parse(url);
  final segments = List<String>.from(uri.pathSegments);
  if (segments.isNotEmpty) segments.removeLast();
  return uri.replace(pathSegments: segments).toString();
}

/// Looks for `<region.basename>-shortbread-<version>.mbtiles` in the
/// Apache-style HTML directory listing at [dirUrl]. Returns the absolute
/// download URL if found.
Future<String?> _findShortbreadLinkInDirectory(
  http.Client client,
  String dirUrl,
  String basename,
) async {
  final listingUrl = dirUrl.endsWith('/') ? dirUrl : '$dirUrl/';
  http.Response response;
  try {
    response = await client.get(Uri.parse(listingUrl));
  } catch (_) {
    return null;
  }
  if (response.statusCode != 200) return null;
  final pattern = RegExp(
    '${RegExp.escape(basename)}-shortbread-[0-9.]+\\.mbtiles',
    caseSensitive: false,
  );
  final match = pattern.firstMatch(response.body);
  if (match == null) return null;
  return Uri.parse(listingUrl).resolve(match.group(0)!).toString();
}

/// Searches [chain] (most to least specific, as returned by
/// [findGeofabrikRegionChain]) for the first region with an available
/// Shortbread MBTiles extract, checking both the region's own download
/// directory and its parent directory (where sub-region extracts are
/// actually published). Returns the matching region and extract URL, or
/// null if none of the regions in the chain has one.
Future<(GeofabrikRegion, String)?> findGeofabrikShortbreadExtract(
  List<GeofabrikRegion> chain, {
  http.Client? client,
}) async {
  final ownClient = client == null;
  final c = client ?? http.Client();
  try {
    for (final region in chain) {
      final pbfUrl = region.pbfUrl;
      if (pbfUrl == null) continue;
      final ownDir = _dirname(pbfUrl);
      final parentDir = _dirname(ownDir);
      for (final dir in {ownDir, parentDir}) {
        final url = await _findShortbreadLinkInDirectory(
          c,
          dir,
          region.basename,
        );
        if (url != null) return (region, url);
      }
    }
    return null;
  } finally {
    if (ownClient) c.close();
  }
}

/// Downloads the Shortbread MBTiles extract at [url] to the app's documents
/// directory, reporting progress via [onProgress] (`total` is -1 if the
/// server didn't send a `Content-Length`). Returns the saved file's path.
Future<String> downloadGeofabrikExtract(
  String url,
  String fileName, {
  void Function(int received, int total)? onProgress,
  http.Client? client,
}) async {
  final ownClient = client == null;
  final c = client ?? http.Client();
  try {
    final response = await c.send(http.Request('GET', Uri.parse(url)));
    if (response.statusCode != 200) {
      throw http.ClientException(
        'Failed to download extract: HTTP ${response.statusCode}',
      );
    }
    final dir = await getApplicationDocumentsDirectory();
    final path = '${dir.path}/$fileName';
    final file = File(path);
    final sink = file.openWrite();
    var received = 0;
    final total = response.contentLength ?? -1;
    try {
      await for (final chunk in response.stream) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    return path;
  } finally {
    if (ownClient) c.close();
  }
}

/// The stage a [GeofabrikDownloadManager] download is currently in.
enum GeofabrikDownloadStage { locating, fetchingIndex, matching, downloading }

/// A snapshot of an in-progress Geofabrik extract download, exposed by
/// [GeofabrikDownloadManager.state] so any screen can render a progress
/// indicator for it.
class GeofabrikDownloadState {
  const GeofabrikDownloadState({
    required this.stage,
    this.regionName,
    this.received = 0,
    this.total = -1,
  });

  final GeofabrikDownloadStage stage;
  final String? regionName;
  final int received;
  final int total;

  /// Fraction downloaded so far, or null if indeterminate (no stage
  /// progress yet, or the server didn't report a `Content-Length`).
  double? get fraction =>
      stage == GeofabrikDownloadStage.downloading && total > 0
      ? received / total
      : null;

  String get label {
    switch (stage) {
      case GeofabrikDownloadStage.locating:
        return 'Finding your location\u2026';
      case GeofabrikDownloadStage.fetchingIndex:
        return 'Looking up available map regions\u2026';
      case GeofabrikDownloadStage.matching:
        return 'Looking for a map extract for ${regionName ?? 'your area'}\u2026';
      case GeofabrikDownloadStage.downloading:
        final mb = (received / (1024 * 1024)).toStringAsFixed(1);
        final totalMb = total > 0
            ? (total / (1024 * 1024)).toStringAsFixed(1)
            : null;
        final size = totalMb == null ? '$mb MB' : '$mb / $totalMb MB';
        return 'Downloading map for ${regionName ?? 'your area'} ($size)';
    }
  }
}

/// Picks the location to use for a Geofabrik lookup: the device's own fix if
/// it has one, otherwise -- only when the device has no positioning support
/// at all (e.g. Linux desktop) -- the location most recently published to
/// our own account's XEP-0080/PEP node, since a device that publishes to it
/// is assumed to travel with the user. Other failures (denied permission,
/// disabled services, timeout, ...) are not papered over this way, since
/// they don't necessarily mean the device can't ever get its own fix.
@visibleForTesting
GeoLocation? resolveGeofabrikLocation(
  DeviceLocationResult result, {
  GeoLocation? Function()? ownPepLocation,
}) {
  final deviceLocation = result.location;
  if (deviceLocation?.lat != null && deviceLocation?.lon != null) {
    return deviceLocation;
  }
  if (result.failure == DeviceLocationFailure.unsupportedPlatform) {
    return ownPepLocation?.call();
  }
  return null;
}

/// App-wide singleton tracking an in-progress Geofabrik extract download.
///
/// The download is a plain `Future` running on the Dart event loop, kicked
/// off from [start] independently of any particular screen's [BuildContext]
/// — so it keeps running (and [state] keeps updating) even if the screen
/// that started it is closed. Any screen can watch [state] via a
/// [ValueListenableBuilder] to show its own progress UI, and the result
/// (success or failure) is additionally reported via [messenger] when the
/// download finishes. Note this only survives navigation within the running
/// app process; like any other in-app download, it does not survive the OS
/// killing the app in the background.
class GeofabrikDownloadManager {
  GeofabrikDownloadManager._();
  static final GeofabrikDownloadManager instance =
      GeofabrikDownloadManager._();

  /// Current state while a download is in progress, or null when idle.
  final ValueNotifier<GeofabrikDownloadState?> state = ValueNotifier(null);

  bool get isActive => state.value != null;

  /// Acquires the device's current location, matches it against Geofabrik's
  /// region index, downloads the smallest matching Shortbread MBTiles
  /// extract, and saves its path as the `location_mbtiles_path` preference
  /// used throughout the app's map screens. Does nothing if a download is
  /// already in progress. Returns the downloaded file's local path on
  /// success, or null if one was already running, the location couldn't be
  /// acquired, no Shortbread coverage was found, or the download failed.
  ///
  /// If the device itself has no positioning support (e.g. Linux desktop),
  /// [ownPepLocation] is consulted as a fallback: the location most recently
  /// published to our own account's XEP-0080/PEP node, if any, since a
  /// device that publishes to it is assumed to travel with the user.
  Future<String?> start(
    ScaffoldMessengerState messenger, {
    GeoLocation? Function()? ownPepLocation,
    @visibleForTesting Future<DeviceLocationResult> Function()? acquireForTesting,
  }) async {
    if (isActive) return null;
    try {
      state.value = const GeofabrikDownloadState(
        stage: GeofabrikDownloadStage.locating,
      );
      final acquire = acquireForTesting ?? DeviceLocation().acquire;
      final locationResult = await acquire();
      final deviceLocation = resolveGeofabrikLocation(
        locationResult,
        ownPepLocation: ownPepLocation,
      );
      if (deviceLocation?.lat == null || deviceLocation?.lon == null) {
        messenger.showSnackBar(
          const SnackBar(
            content: Text('Could not determine your current location'),
          ),
        );
        return null;
      }
      final lat = deviceLocation!.lat!;
      final lon = deviceLocation.lon!;

      state.value = const GeofabrikDownloadState(
        stage: GeofabrikDownloadStage.fetchingIndex,
      );
      List<GeofabrikRegion> regions;
      try {
        regions = await fetchGeofabrikIndex();
      } catch (e) {
        messenger.showSnackBar(
          SnackBar(
            content: Text('Failed to fetch Geofabrik region index: $e'),
          ),
        );
        return null;
      }

      final chain = findGeofabrikRegionChain(regions, lat, lon);
      if (chain.isEmpty) {
        messenger.showSnackBar(
          const SnackBar(
            content: Text(
              'Could not match your location to a Geofabrik region',
            ),
          ),
        );
        return null;
      }

      state.value = GeofabrikDownloadState(
        stage: GeofabrikDownloadStage.matching,
        regionName: chain.first.name,
      );
      (GeofabrikRegion, String)? match;
      try {
        match = await findGeofabrikShortbreadExtract(chain);
      } catch (e) {
        messenger.showSnackBar(
          SnackBar(content: Text('Failed to look up a map extract: $e')),
        );
        return null;
      }
      if (match == null) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              'No Shortbread map extract is published yet for ${chain.first.name}',
            ),
          ),
        );
        return null;
      }
      final (region, url) = match;

      state.value = GeofabrikDownloadState(
        stage: GeofabrikDownloadStage.downloading,
        regionName: region.name,
      );
      String path;
      try {
        path = await downloadGeofabrikExtract(
          url,
          'geofabrik-${region.id.replaceAll('/', '-')}.mbtiles',
          onProgress: (received, total) {
            state.value = GeofabrikDownloadState(
              stage: GeofabrikDownloadStage.downloading,
              regionName: region.name,
              received: received,
              total: total,
            );
          },
        );
      } catch (e) {
        messenger.showSnackBar(
          SnackBar(content: Text('Failed to download map extract: $e')),
        );
        return null;
      }

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('location_mbtiles_path', path);
      messenger.showSnackBar(
        SnackBar(content: Text('Downloaded map for ${region.name}')),
      );
      return path;
    } finally {
      state.value = null;
    }
  }
}
