import 'package:flutter/foundation.dart';

/// Whether a native sheet lies over the app's window, and so over what
/// Flutter draws there.
class NativeSheetCover extends ValueNotifier<bool> {
  NativeSheetCover() : super(false);

  bool _settings = false;
  int _presenting = 0;

  /// Whether Settings is up, which answers as it opens and tells as it goes.
  set settings(bool open) {
    _settings = open;
    _update();
  }

  /// [present], over the window until it has answered.
  Future<T> over<T>(Future<T> Function() present) async {
    _presenting++;
    _update();
    try {
      return await present();
    } finally {
      _presenting--;
      _update();
    }
  }

  void _update() => value = _settings || _presenting > 0;
}
