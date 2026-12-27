import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('an older delayed retry reset cannot clear a newer window', () async {
    final releaseOlderReset = Completer<void>();
    var generation = 1;
    var resetCount = 0;

    final olderReset = resetAuthRetryStateWhenCurrent(
      delay: releaseOlderReset.future,
      scheduledGeneration: generation,
      currentGeneration: () => generation,
      reset: () => resetCount++,
    );
    generation = 2;
    releaseOlderReset.complete();
    await olderReset;

    check(resetCount).equals(0);
  });
}
