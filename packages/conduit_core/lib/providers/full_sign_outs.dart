import 'dart:async';

import 'package:riverpod/riverpod.dart';

/// The sign-outs of everything: see [FullSignOuts].
final fullSignOutsProvider = Provider<FullSignOuts>((_) => FullSignOuts());

/// A sign-out of everything takes what waits in the accounts' chats with it.
///
/// It counts from its first moment: from there on nothing comes back. It is
/// final only once it [wentThrough]; given up, all is as it was before.
final class FullSignOuts {
  Completer<void>? _underWay;
  int _through = 0;

  bool get isUnderWay => _underWay != null;

  /// How many went through.
  int get through => _through;

  void begin() => _underWay ??= Completer<void>();

  void wentThrough() {
    _through++;
    over();
  }

  /// The one under way, if it did not go through, was given up.
  void over() {
    _underWay?.complete();
    _underWay = null;
  }

  /// Does [act], once it is known of a sign-out under way that it was given
  /// up, unless one went through since [before] was read of [through].
  void unlessThrough(int before, void Function() act) {
    if (_through != before) return;
    if (_underWay case final underWay?) {
      unawaited(underWay.future.then((_) => unlessThrough(before, act)));
    } else {
      act();
    }
  }
}
