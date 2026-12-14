import 'package:flutter/services.dart';

import 'geoloc.dart';

/// Bridges to `ios/Runner/SignificantLocationChannel.swift`, which wraps
/// `CLLocationManager`'s significant-location-change service.
///
/// Significant-location-change monitoring only wakes on large (cell-tower
/// level) movements, so it draws far less power than standard location
/// updates -- the iOS equivalent of Android's balanced-power-accuracy FLP
/// request used by [DeviceLocation.acquireBalanced] in `device_location.dart`.
/// It's injectable so the native call can be stubbed out in tests.
abstract class SignificantLocationSource {
  Future<bool> isSupported();
  Future<GeoLocation?> requestFix(Duration timeout);
}

class MethodChannelSignificantLocationSource
    implements SignificantLocationSource {
  MethodChannelSignificantLocationSource({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('wimsy/significant_location');

  final MethodChannel _channel;

  @override
  Future<bool> isSupported() async {
    try {
      return (await _channel.invokeMethod<bool>('isSupported')) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<GeoLocation?> requestFix(Duration timeout) async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'requestFix',
        {'timeoutSeconds': timeout.inMilliseconds / 1000},
      );
      if (result == null) return null;
      final millis = result['timestampMillis'] as int?;
      return GeoLocation(
        lat: (result['latitude'] as num).toDouble(),
        lon: (result['longitude'] as num).toDouble(),
        accuracy: (result['accuracy'] as num?)?.toDouble(),
        timestamp: millis != null
            ? DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true)
            : null,
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
