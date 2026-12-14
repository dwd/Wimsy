import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/xmpp/firebase_push_token_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('FirebasePushTokenProvider', () {
    test('getToken returns null and never touches Firebase without a server-supplied config', () async {
      final provider = FirebasePushTokenProvider();
      addTearDown(provider.dispose);

      // No firebaseConfig passed: the Firebase SDK must never be invoked
      // (there would be no platform channel handler registered in this
      // test, so any attempt to call into it would throw/hang rather than
      // return null).
      final token = await provider.getToken();
      expect(token, isNull);
    });

    test('dispose is safe to call even when Firebase was never initialized', () async {
      final provider = FirebasePushTokenProvider();
      await provider.dispose();
      // A second call must also be safe (idempotent cleanup).
      await provider.dispose();
    });

    test('tokenRefreshStream never emits when no server-supplied config was ever provided', () async {
      final provider = FirebasePushTokenProvider();
      addTearDown(provider.dispose);

      final events = <String>[];
      final subscription = provider.tokenRefreshStream.listen(events.add);
      await provider.getToken();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await subscription.cancel();

      expect(events, isEmpty);
    });
  });
}
