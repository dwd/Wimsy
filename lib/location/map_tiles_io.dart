import 'dart:io';

import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_mbtiles/flutter_map_mbtiles.dart';

TileProvider? openMapTiles(String path) {
  if (path.isEmpty || !File(path).existsSync()) return null;
  try {
    return MbTilesTileProvider.fromPath(path: path, silenceTileNotFound: true);
  } catch (_) {
    return null;
  }
}