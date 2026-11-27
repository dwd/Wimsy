import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import 'geoloc.dart';

/// Reasons a foreground location fix could not be obtained.
enum DeviceLocationFailure {
  unsupportedPlatform,
  servicesDisabled,
  permissionDenied,
  permissionDeniedForever,
  precisePermissionRequired,
  timeout,
  unavailable,
}

/// A successful fix or a failure suitable for presentation to the user.
class DeviceLocationResult {
  const DeviceLocationResult.success(this.location) : failure = null;
  const DeviceLocationResult.failure(this.failure) : location = null;

  final GeoLocation? location;
  final DeviceLocationFailure? failure;
}

/// Plugin boundary, injectable so permission and acquisition flows can be tested.
abstract class DeviceLocationProvider {
  Future<bool> isServiceEnabled();
  Future<LocationPermission> checkPermission();
  Future<LocationPermission> requestPermission();
  Future<LocationAccuracyStatus> getLocationAccuracy();
  Future<Position> getCurrentPosition(Duration timeout);
}

class _GeolocatorProvider implements DeviceLocationProvider {
  @override
  Future<bool> isServiceEnabled() => Geolocator.isLocationServiceEnabled();
  @override
  Future<LocationPermission> checkPermission() => Geolocator.checkPermission();
  @override
  Future<LocationPermission> requestPermission() =>
      Geolocator.requestPermission();
  @override
  Future<LocationAccuracyStatus> getLocationAccuracy() =>
      Geolocator.getLocationAccuracy();
  @override
  Future<Position> getCurrentPosition(Duration timeout) =>
      Geolocator.getCurrentPosition(
        locationSettings: LocationSettings(
          accuracy: LocationAccuracy.best,
          timeLimit: timeout,
        ),
      );
}

/// Obtains a single precise foreground fix; never starts background tracking.
class DeviceLocation {
  DeviceLocation({DeviceLocationProvider? provider, bool? supported})
    : _provider = provider ?? _GeolocatorProvider(),
      _supported =
          supported ??
          (!kIsWeb &&
              (defaultTargetPlatform == TargetPlatform.android ||
                  defaultTargetPlatform == TargetPlatform.iOS));

  final DeviceLocationProvider _provider;
  final bool _supported;

  /// Requests permission only if needed. Reduced/approximate permission is not
  /// silently presented as a precise location. The timeout bounds acquisition.
  Future<DeviceLocationResult> acquire({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!_supported) {
      return const DeviceLocationResult.failure(
        DeviceLocationFailure.unsupportedPlatform,
      );
    }
    try {
      if (!await _provider.isServiceEnabled()) {
        return const DeviceLocationResult.failure(
          DeviceLocationFailure.servicesDisabled,
        );
      }
      var permission = await _provider.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await _provider.requestPermission();
      }
      if (permission == LocationPermission.deniedForever) {
        return const DeviceLocationResult.failure(
          DeviceLocationFailure.permissionDeniedForever,
        );
      }
      if (permission != LocationPermission.whileInUse &&
          permission != LocationPermission.always) {
        return const DeviceLocationResult.failure(
          DeviceLocationFailure.permissionDenied,
        );
      }
      if (await _provider.getLocationAccuracy() !=
          LocationAccuracyStatus.precise) {
        return const DeviceLocationResult.failure(
          DeviceLocationFailure.precisePermissionRequired,
        );
      }
      final position = await _provider
          .getCurrentPosition(timeout)
          .timeout(timeout);
      return DeviceLocationResult.success(
        GeoLocation(
          lat: position.latitude,
          lon: position.longitude,
          accuracy: position.accuracy,
          timestamp: position.timestamp.toUtc(),
        ),
      );
    } on TimeoutException {
      return const DeviceLocationResult.failure(DeviceLocationFailure.timeout);
    } catch (_) {
      // Platform errors, including permission changes while acquiring a fix.
      return const DeviceLocationResult.failure(
        DeviceLocationFailure.unavailable,
      );
    }
  }
}
