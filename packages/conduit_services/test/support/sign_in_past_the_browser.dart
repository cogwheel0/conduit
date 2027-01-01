import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/testing/still_time.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Signs Ada in while a sign-out still waits for the browser's cookies. The
/// sign-in waits for that, ten seconds at most: they are over here as soon as it
/// waits for nothing else, which is once it has read the saved server anew.
Future<void> signInPastTheBrowser(
  ProviderContainer app,
  AuthService auth,
) async {
  final read = Completer<void>();
  var reads = false;
  final watch = app.listen(activeServerProvider, (_, now) {
    if (now.isLoading) {
      reads = true;
    } else if (reads && !read.isCompleted) {
      read.complete();
    }
  });
  final limit = StillTime(only: const Duration(seconds: 10));
  var over = false;
  final signingIn = limit
      .run(
        () => auth.loginWithPassword(
          const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
        ),
      )
      .whenComplete(() => over = true);
  await read.future;
  await pumpEventQueue();
  check(limit.holds, because: 'it waits for the browser').isTrue();
  check(over).isFalse();
  limit.tick();
  await signingIn;
  watch.close();
}
