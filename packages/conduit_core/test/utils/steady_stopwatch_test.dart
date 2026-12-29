import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/utils/steady_stopwatch.dart';
import 'package:test/test.dart';

void main() {
  test('only a clock that is held moves the stopwatch', () {
    // The app's: `Stopwatch` itself, which no setting of the clock reaches.
    check(steadyStopwatch().runtimeType).equals(Stopwatch().runtimeType);

    var now = DateTime(2026);
    final held = Clock(() => now);
    final watches = [
      withClock(held, steadyStopwatch),
      steadyStopwatch(held),
    ];
    for (final watch in watches) {
      watch.start();
    }
    now = now.add(const Duration(seconds: 3));
    for (final watch in watches) {
      check(watch.elapsed).equals(const Duration(seconds: 3));
    }
  });
}
