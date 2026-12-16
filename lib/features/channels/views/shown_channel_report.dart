import 'dart:async';

import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show ShownOnScreen, shownChannelsProvider;
import 'package:conduit_core/providers/host_ports.dart'
    show appLifecycleProvider;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/native_screens.dart' show nativeScreenPushedProvider;
import 'channel_page.dart';

/// Tells the core which channel a channel page shows on screen, as the chat
/// page does for its chat: its channel while the page is visible (no page
/// over it), the app in the foreground and no native screen over it; none
/// otherwise. Each time it comes to show, the channel's notifications go.
mixin ShownChannelReport on ConsumerState<ChannelPage> {
  late final String _view = 'channel-page/${identityHashCode(this)}';
  late final ShownOnScreen _shown;
  late final ValueListenable<bool> _nativeScreenPushed;
  StreamSubscription<AppLifecyclePhase>? _lifecycle;
  bool _visible = false;
  bool _resumed = true;

  /// Inactive counts as away, as on the chat page.
  static bool _isResumed(AppLifecyclePhase? phase) =>
      (phase ?? AppLifecyclePhase.resumed) == AppLifecyclePhase.resumed;

  void _report() {
    if (!mounted) return;
    final onScreen = _visible && _resumed && !_nativeScreenPushed.value;
    _shown.show(_view, onScreen ? widget.channelId : null);
  }

  @override
  void initState() {
    super.initState();
    _shown = ref.read(shownChannelsProvider.notifier);
    final lifecycle = ref.read(appLifecycleProvider);
    _resumed = _isResumed(lifecycle.current);
    _lifecycle = lifecycle.changes.listen((phase) {
      _resumed = _isResumed(phase);
      _report();
    });
    _nativeScreenPushed = ref.read(nativeScreenPushedProvider)
      ..addListener(_report);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A page pushed over this one mutes its tickers; a dialog doesn't.
    final visible = TickerMode.valuesOf(context).enabled;
    if (visible == _visible) return;
    _visible = visible;
    // Providers can't change while the tree builds.
    scheduleMicrotask(_report);
  }

  @override
  void didUpdateWidget(covariant ChannelPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.channelId != oldWidget.channelId) scheduleMicrotask(_report);
  }

  @override
  void dispose() {
    unawaited(_lifecycle?.cancel());
    _nativeScreenPushed.removeListener(_report);
    final shown = _shown;
    final view = _view;
    scheduleMicrotask(() => shown.show(view, null));
    super.dispose();
  }
}
