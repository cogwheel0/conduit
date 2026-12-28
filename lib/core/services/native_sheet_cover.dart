import 'dart:async';

import 'package:flutter/foundation.dart';

/// Whether a native sheet lies over the app's window, and so over what
/// Flutter draws there.
class NativeSheetCover extends ValueNotifier<bool> {
  NativeSheetCover._() : super(false);

  static final instance = NativeSheetCover._();

  /// How long a sheet may still be sliding away once it has answered: some
  /// answer as they start to go, and iOS takes about half a second.
  @visibleForTesting
  static const leaving = Duration(milliseconds: 600);

  bool _settings = false;
  int _presenting = 0;

  /// Whether Settings is up, which answers as it opens and tells as it goes.
  set settings(bool open) {
    _settings = open;
    _update();
  }

  /// [present], over the window until it has answered and had time to leave.
  /// The answer itself is not held back.
  Future<T> over<T>(Future<T> Function() present) async {
    _presenting++;
    _update();
    try {
      return await present();
    } finally {
      void gone() {
        _presenting--;
        _update();
      }

      // Nobody to wait for it without a listener: the notices always have one.
      hasListeners ? Timer(leaving, gone) : gone();
    }
  }

  void _update() => value = _settings || _presenting > 0;
}
