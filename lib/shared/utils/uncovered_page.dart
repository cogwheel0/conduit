import 'dart:async';

import 'package:flutter/widgets.dart';

/// Lets a page wait for the sheet, menu or dialog over it to close. A notice
/// said meanwhile is hidden behind it, and leaving the page closes it with
/// whatever was typed there.
mixin UncoveredPage<T extends StatefulWidget> on State<T> {
  Completer<void>? _changed;
  int _covers = 0;

  /// Counts the page as covered until [shown] is done. The system's own sheets
  /// are no routes, so nothing else tells of them.
  Future<R> covering<R>(Future<R> shown) async {
    _covers++;
    try {
      return await shown;
    } finally {
      _covers--;
      _signal();
    }
  }

  /// Completes once nothing lies over this page. A page over it, another tab
  /// and leaving end the wait too, so ask then whether it still shows.
  Future<void> untilUncovered() async {
    while (mounted &&
        TickerMode.valuesOf(context).enabled &&
        (_covers > 0 || !(ModalRoute.isCurrentOf(context) ?? true))) {
      await (_changed ??= Completer<void>()).future;
    }
  }

  void _signal() {
    _changed?.complete();
    _changed = null;
  }

  // Asking above subscribes this page to its route and its tickers.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _signal();
  }

  @override
  void dispose() {
    _signal();
    super.dispose();
  }
}
