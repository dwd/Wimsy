import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import 'geoloc.dart';
import 'significant_location_ios.dart';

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
  Stream<Position> getPositionStream(LocationSettings locationSettings);
}

/// Tuning for the continuous (streamed) location updates used by
/// [DeviceLocation.watch]. Deliberately coarser than the one-shot [acquire]
/// fix: [LocationAccuracy.medium] maps to Android's FusedLocationProviderClient
/// `PRIORITY_BALANCED_POWER_ACCURACY`, which -- combined with a sparse update
/// interval and a minimum-movement filter -- lets Android keep delivering
/// updates while Wimsy's foreground service is running, without requiring the
/// separate `ACCESS_BACKGROUND_LOCATION` permission needed for true
/// background tracking.
const LocationAccuracy continuousLocationAccuracy = LocationAccuracy.medium;
const Duration continuousLocationUpdateInterval = Duration(seconds: 60);
const double continuousLocationMinDistanceMeters = 100;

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
  @override
  Stream<Position> getPositionStream(LocationSettings locationSettings) =>
      Geolocator.getPositionStream(locationSettings: locationSettings);
}

/// Obtains a single precise foreground fix; never starts background tracking.
class DeviceLocation {
  DeviceLocation({
    DeviceLocationProvider? provider,
    bool? supported,
    SignificantLocationSource? significantLocationSource,
  }) : _provider = provider ?? _GeolocatorProvider(),
       _supported =
           supported ??
           (!kIsWeb &&
               (defaultTargetPlatform == TargetPlatform.android ||
                   defaultTargetPlatform == TargetPlatform.iOS)),
       _significantLocationSource =
           significantLocationSource ??
           MethodChannelSignificantLocationSource();

  final DeviceLocationProvider _provider;
  final bool _supported;
  final SignificantLocationSource _significantLocationSource;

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

  /// Obtains a single fix tuned for repeated/continuous sharing (see
  /// `startContinuousLocationSharing` in `xmpp_service.dart`): Android's
  /// FusedLocationProviderClient `PRIORITY_BALANCED_POWER_ACCURACY`,
  /// equivalent to the native
  /// ```
  /// LocationRequest.Builder(Priority.PRIORITY_BALANCED_POWER_ACCURACY, 60000L)
  ///   .setMinUpdateDistanceMeters(100f)
  ///   .build()
  /// ```
  /// Unlike [acquire], this does not demand
  /// [LocationAccuracyStatus.precise] -- [continuousLocationAccuracy] only
  /// needs coarse/approximate precision -- and it stays within what's
  /// available via the foreground/while-in-use permission, so it keeps
  /// working (while the app or its foreground service is alive) without
  /// requesting the separate `ACCESS_BACKGROUND_LOCATION` permission needed
  /// for true background tracking.
  ///
  /// On iOS, this first tries `CLLocationManager`'s significant-location-change
  /// service (see `SignificantLocationChannel.swift`/`significant_location_ios.dart`),
  /// the direct equivalent of Android's balanced-power-accuracy FLP request --
  /// it only wakes up on large (cell-tower-level) movements, so it is even
  /// cheaper on battery than the standard-location fallback below. If it's
  /// unsupported (e.g. simulator) or doesn't report a fix before [timeout],
  /// this falls back to a standard-location fix via [AppleSettings].
  Future<DeviceLocationResult> acquireBalanced({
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
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        final significantFix = await _acquireFromSignificantLocationChange(
          timeout,
        );
        if (significantFix != null) {
          return DeviceLocationResult.success(significantFix);
        }
      }
      final settings = defaultTargetPlatform == TargetPlatform.android
          ? AndroidSettings(
              accuracy: continuousLocationAccuracy,
              distanceFilter: continuousLocationMinDistanceMeters.round(),
              intervalDuration: continuousLocationUpdateInterval,
              timeLimit: timeout,
            )
          : LocationSettings(
              accuracy: continuousLocationAccuracy,
              distanceFilter: continuousLocationMinDistanceMeters.round(),
              timeLimit: timeout,
            );
      final position = await _provider
          .getPositionStream(settings)
          .first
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

  /// Attempts a fix via the native significant-location-change bridge;
  /// returns `null` (never throws) if unsupported, denied, or no fix arrives
  /// before [timeout], so callers can fall back to a standard-location fix.
  Future<GeoLocation?> _acquireFromSignificantLocationChange(
    Duration timeout,
  ) async {
    try {
      if (!await _significantLocationSource.isSupported()) return null;
      return await _significantLocationSource.requestFix(timeout);
    } catch (_) {
      return null;
    }
  }
}
