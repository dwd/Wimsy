import CoreLocation
import Flutter

/// Wraps `CLLocationManager`'s significant-location-change service so Dart
/// can request a single low-power fix (see `acquireBalanced` in
/// `lib/location/device_location.dart`) without needing the standard
/// location service's continuous GPS/Wi-Fi/cell polling.
///
/// Significant-location-change monitoring only wakes the app on large
/// (cell-tower-level) movements, which is why it draws far less power than
/// `startUpdatingLocation`, and -- per Apple's docs -- it doesn't require the
/// `location` entry in `UIBackgroundModes`: iOS will even relaunch a
/// terminated app to deliver an update.
final class SignificantLocationChannel: NSObject, CLLocationManagerDelegate {
  private let channelName = "wimsy/significant_location"
  private let locationManager = CLLocationManager()
  private var pendingResult: FlutterResult?
  private var timeoutTimer: Timer?

  func register(with messenger: FlutterBinaryMessenger) {
    locationManager.delegate = self
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch call.method {
      case "isSupported":
        result(CLLocationManager.significantLocationChangeMonitoringAvailable())
      case "requestFix":
        let timeoutSeconds = (call.arguments as? [String: Any])?["timeoutSeconds"] as? Double ?? 30
        self.requestFix(timeoutSeconds: timeoutSeconds, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func requestFix(timeoutSeconds: Double, result: @escaping FlutterResult) {
    guard CLLocationManager.significantLocationChangeMonitoringAvailable() else {
      result(nil)
      return
    }
    // Only one fix request is served at a time; the Dart side serializes
    // calls to acquireBalanced(), so this mirrors that expectation.
    if pendingResult != nil {
      result(nil)
      return
    }
    pendingResult = result
    locationManager.startMonitoringSignificantLocationChanges()
    timeoutTimer = Timer.scheduledTimer(withTimeInterval: timeoutSeconds, repeats: false) { [weak self] _ in
      self?.finish(with: nil)
    }
  }

  private func finish(with location: [String: Any]?) {
    timeoutTimer?.invalidate()
    timeoutTimer = nil
    locationManager.stopMonitoringSignificantLocationChanges()
    let result = pendingResult
    pendingResult = nil
    result?(location)
  }

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    guard let location = locations.last else { return }
    finish(with: [
      "latitude": location.coordinate.latitude,
      "longitude": location.coordinate.longitude,
      "accuracy": location.horizontalAccuracy,
      "timestampMillis": Int64(location.timestamp.timeIntervalSince1970 * 1000)
    ])
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    finish(with: nil)
  }
}
