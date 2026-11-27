import 'package:flutter_map/flutter_map.dart';

import 'map_tiles_stub.dart'
    if (dart.library.io) 'map_tiles_io.dart' as platform;

/// Opens a local raster MBTiles database, or returns null if unavailable.
TileProvider? openMapTiles(String path) => platform.openMapTiles(path);