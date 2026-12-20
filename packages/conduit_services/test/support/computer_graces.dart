import 'dart:async';

import 'package:conduit_core/features/terminal/services/computer_socket_relay.dart';
import 'package:test/test.dart' as t;

/// [t.test], with every Computer view's late-viewer grace
/// ([ComputerSocketRelay.endedGrace]) held rather than started, and ended as
/// the test ends: no test leaves a real timer, or a listener, behind.
void test(String description, FutureOr<void> Function() body) =>
    t.test(description, () => _holdingGraces(body));

/// [t.addTearDown], run in the zone it was registered in, so a view a
/// teardown ends has its grace held too.
void addTearDown(dynamic Function() callback) =>
    t.addTearDown(Zone.current.bindCallback(callback));

Future<void> _holdingGraces(FutureOr<void> Function() body) async {
  final ends = <void Function()>[];
  // Registered first, so it runs last: after every teardown that ends a view.
  t.addTearDown(() {
    for (final end in ends) {
      end();
    }
  });
  await runZoned(
    () async => body(),
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, f) {
        // The relay's own grace only, made as its close runs: other timers
        // can last as long (a client's timeout, say).
        if (duration != ComputerSocketRelay.endedGrace ||
            !StackTrace.current.toString().contains(
              'ComputerSocketRelay.close',
            )) {
          return parent.createTimer(zone, duration, f);
        }
        ends.add(f);
        return _HeldTimer();
      },
    ),
  );
}

/// A timer that never fires on its own: its callback is run by hand.
final class _HeldTimer implements Timer {
  var _active = true;

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}
