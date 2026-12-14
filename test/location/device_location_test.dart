import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:wimsy/location/device_location.dart';
import 'package:wimsy/location/geoloc.dart';
import 'package:wimsy/location/significant_location_ios.dart';

class FakeProvider implements DeviceLocationProvider {
  bool enabled = true;
  LocationPermission permission = LocationPermission.whileInUse;
  LocationPermission requestedPermission = LocationPermission.whileInUse;
  LocationAccuracyStatus accuracy = LocationAccuracyStatus.precise;
  int requests = 0;
  int fixes = 0;
  Object? error;
  Duration? receivedTimeout;

  @override
  Future<bool> isServiceEnabled() async => enabled;
  @override
  Future<LocationPermission> checkPermission() async => permission;
  @override
  Future<LocationPermission> requestPermission() async {
    requests++;
    return requestedPermission;
  }

  @override
  Future<LocationAccuracyStatus> getLocationAccuracy() async => accuracy;
  @override
  Future<Position> getCurrentPosition(Duration timeout) async {
    fixes++;
    receivedTimeout = timeout;
    if (error != null) throw error!;
    return Position(
      latitude: 51.5,
      longitude: -0.1,
      timestamp: DateTime.utc(2024),
      accuracy: 3,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );
  }

  LocationSettings? receivedSettings;

  @override
  Stream<Position> getPositionStream(LocationSettings locationSettings) {
    fixes++;
    receivedSettings = locationSettings;
    if (error != null) return Stream.error(error!);
    return Stream.value(
      Position(
        latitude: 52.5,
        longitude: 13.4,
        timestamp: DateTime.utc(2024, 2),
        accuracy: 50,
        altitude: 0,
        altitudeAccuracy: 0,
        heading: 0,
        headingAccuracy: 0,
        speed: 0,
        speedAccuracy: 0,
      ),
    );
  }
}

class FakeSignificantLocationSource implements SignificantLocationSource {
  bool supported = true;
  GeoLocation? fix;
  int requests = 0;

  @override
  Future<bool> isSupported() async => supported;

  @override
  Future<GeoLocation?> requestFix(Duration timeout) async {
    requests++;
    return fix;
  }
}

void main() {
  late FakeProvider provider;
  late DeviceLocation device;
  setUp(() {
    provider = FakeProvider();
    device = DeviceLocation(provider: provider, supported: true);
  });

  test(
    'returns a precise fix and does not request existing permission',
    () async {
      final result = await device.acquire(timeout: const Duration(seconds: 5));
      expect(result.failure, isNull);
      expect(result.location!.lat, 51.5);
      expect(result.location!.lon, -0.1);
      expect(result.location!.accuracy, 3);
      expect(result.location!.timestamp, DateTime.utc(2024));
      expect(provider.requests, 0);
      expect(provider.receivedTimeout, const Duration(seconds: 5));
    },
  );

  test('requests permission when initially denied', () async {
    provider.permission = LocationPermission.denied;
    expect((await device.acquire()).location, isNotNull);
    expect(provider.requests, 1);
  });

  test(
    'reports unsupported platforms without accessing the provider',
    () async {
      final result = await DeviceLocation(
        provider: provider,
        supported: false,
      ).acquire();
      expect(result.failure, DeviceLocationFailure.unsupportedPlatform);
      expect(provider.fixes, 0);
    },
  );

  test('reports disabled services', () async {
    provider.enabled = false;
    expect(
      (await device.acquire()).failure,
      DeviceLocationFailure.servicesDisabled,
    );
    expect(provider.requests, 0);
  });

  test('distinguishes denial and permanent denial', () async {
    provider.permission = LocationPermission.denied;
    provider.requestedPermission = LocationPermission.denied;
    expect(
      (await device.acquire()).failure,
      DeviceLocationFailure.permissionDenied,
    );
    provider.requestedPermission = LocationPermission.deniedForever;
    expect(
      (await device.acquire()).failure,
      DeviceLocationFailure.permissionDeniedForever,
    );
    provider.permission = LocationPermission.deniedForever;
    provider.requests = 0;
    expect(
      (await device.acquire()).failure,
      DeviceLocationFailure.permissionDeniedForever,
    );
    expect(provider.requests, 0);
    expect(provider.fixes, 0);
  });

  test('rejects reduced accuracy without obtaining a fix', () async {
    provider.accuracy = LocationAccuracyStatus.reduced;
    expect(
      (await device.acquire()).failure,
      DeviceLocationFailure.precisePermissionRequired,
    );
    expect(provider.fixes, 0);
  });

  test('reports timeouts and platform errors', () async {
    provider.error = TimeoutException('no fix');
    expect((await device.acquire()).failure, DeviceLocationFailure.timeout);
    provider.error = StateError('platform error');
    expect((await device.acquire()).failure, DeviceLocationFailure.unavailable);
  });

  group('acquireBalanced', () {
    test(
      'returns a fix from the position stream without requiring precise accuracy',
      () async {
        provider.accuracy = LocationAccuracyStatus.reduced;
        final result = await device.acquireBalanced();
        expect(result.failure, isNull);
        expect(result.location!.lat, 52.5);
        expect(result.location!.lon, 13.4);
        expect(result.location!.accuracy, 50);
        expect(provider.receivedSettings, isNotNull);
        expect(
          provider.receivedSettings!.accuracy,
          continuousLocationAccuracy,
        );
        expect(
          provider.receivedSettings!.distanceFilter,
          continuousLocationMinDistanceMeters.round(),
        );
      },
    );

    test('requests permission when initially denied', () async {
      provider.permission = LocationPermission.denied;
      expect((await device.acquireBalanced()).location, isNotNull);
      expect(provider.requests, 1);
    });

    test('reports disabled services without a fix', () async {
      provider.enabled = false;
      expect(
        (await device.acquireBalanced()).failure,
        DeviceLocationFailure.servicesDisabled,
      );
      expect(provider.fixes, 0);
    });

    test('reports permission denial', () async {
      provider.permission = LocationPermission.denied;
      provider.requestedPermission = LocationPermission.denied;
      expect(
        (await device.acquireBalanced()).failure,
        DeviceLocationFailure.permissionDenied,
      );
    });

    test('reports unsupported platforms without accessing the provider', () async {
      final result = await DeviceLocation(
        provider: provider,
        supported: false,
      ).acquireBalanced();
      expect(result.failure, DeviceLocationFailure.unsupportedPlatform);
      expect(provider.fixes, 0);
    });

    test('reports stream errors as unavailable', () async {
      provider.error = StateError('platform error');
      expect(
        (await device.acquireBalanced()).failure,
        DeviceLocationFailure.unavailable,
      );
    });

    group('on iOS', () {
      late FakeSignificantLocationSource significantLocationSource;
      late DeviceLocation iosDevice;

      setUp(() {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        significantLocationSource = FakeSignificantLocationSource();
        iosDevice = DeviceLocation(
          provider: provider,
          supported: true,
          significantLocationSource: significantLocationSource,
        );
      });

      tearDown(() {
        debugDefaultTargetPlatformOverride = null;
      });

      test(
        'prefers a significant-location-change fix over the position stream',
        () async {
          significantLocationSource.fix = GeoLocation(
            lat: 48.8,
            lon: 2.3,
            accuracy: 500,
            timestamp: DateTime.utc(2024, 3),
          );
          final result = await iosDevice.acquireBalanced();
          expect(result.failure, isNull);
          expect(result.location!.lat, 48.8);
          expect(result.location!.lon, 2.3);
          expect(significantLocationSource.requests, 1);
          expect(provider.fixes, 0);
        },
      );

      test(
        'falls back to the position stream when unsupported',
        () async {
          significantLocationSource.supported = false;
          final result = await iosDevice.acquireBalanced();
          expect(result.failure, isNull);
          expect(result.location!.lat, 52.5);
          expect(significantLocationSource.requests, 0);
          expect(provider.fixes, 1);
        },
      );

      test(
        'falls back to the position stream when no fix is reported',
        () async {
          significantLocationSource.fix = null;
          final result = await iosDevice.acquireBalanced();
          expect(result.failure, isNull);
          expect(result.location!.lat, 52.5);
          expect(significantLocationSource.requests, 1);
          expect(provider.fixes, 1);
        },
      );
    });
  });
}
