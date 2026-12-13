import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/background/periodic_wakeup.dart';

void main() {
  tearDown(() {
    // Restore the safe default so other tests aren't affected by whichever
    // runner was installed last.
    housekeepingRunner = () async => true;
  });

  test('housekeepingRunner defaults to a safe no-op success', () async {
    expect(await housekeepingRunner(), isTrue);
  });

  test('housekeepingRunner can be overridden and invoked', () async {
    var invoked = false;
    housekeepingRunner = () async {
      invoked = true;
      return false;
    };

    final result = await housekeepingRunner();

    expect(invoked, isTrue);
    expect(result, isFalse);
  });
}
