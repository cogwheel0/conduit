import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/chat/services/shared_link_opener.dart';
import 'package:conduit/features/navigation/providers/sidebar_providers.dart';
import 'package:conduit/platform/app_intents_service.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/utils/external_link_launcher.dart';
import 'package:conduit_core/features/chat/composer/launch_hold.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/services/conduit_link.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:riverpod/riverpod.dart';

/// The `conduit://` links the system opens the app with, as they were written
/// (`ConduitLinkBridge.swift`, `ConduitLinks.kt`).
const MethodChannel _channel = MethodChannel('conduit/links');

final conduitLinksProvider = Provider<ConduitLinks>((ref) {
  final links = ConduitLinks._(ref);
  ref.onDispose(links._dispose);
  return links;
});

/// Opens what a [ConduitLink] names. Any page or app can open one: it opens a
/// chat, or a new one with text in the message box, and sends nothing.
class ConduitLinks {
  ConduitLinks._(this._ref);

  final Ref _ref;

  /// How long a link waits for the account: somebody may be signing in.
  static const Duration keptFor = Duration(minutes: 10);

  /// The last link, until it can open, and what was shown as it came.
  ConduitLink? _waiting;
  String? _routeThen;
  String? _chatThen;
  final _watches = <void Function()>[];

  static bool get _onAPhone =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  /// Listens from here on, and takes the link the app was started with.
  Future<void> start() async {
    if (!_onAPhone) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'linkWaiting') await _take();
    });
    await _take();
  }

  void _dispose() {
    _forget();
    if (_onAPhone) {
      _channel.setMethodCallHandler(null);
    }
  }

  Future<void> _take() async {
    try {
      final link = await _channel.invokeMethod<String>('takeLink');
      if (link != null) open(link);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'conduit-link',
        scope: 'links/conduit',
        error: error.runtimeType,
        stackTrace: stackTrace,
      );
    }
  }

  /// Opens [link], once the account's chats can be used. One that is waiting
  /// gives way to it, and to a chat or page somebody opens meanwhile.
  void open(String link) {
    final asked = parseConduitLink(link);
    if (asked == null) {
      DebugLogger.log('Unknown link', scope: 'links/conduit');
      return;
    }
    _forget();
    _waiting = asked;
    _routeThen = NavigationService.currentRoute;
    _chatThen = _ref.read(activeConversationProvider)?.id;
    final container = _ref.container;
    final ready = container.listen(chatEntryReadyProvider, (_, _) => _look());
    final chat = container.listen(
      activeConversationProvider,
      (_, _) => _look(),
    );
    final tooLate = Timer(keptFor, _forget);
    // The router is there a moment after the app starts.
    final starting = Timer.periodic(const Duration(milliseconds: 100), (timer) {
      if (NavigationService.currentRoute == null) return;
      timer.cancel();
      _look();
    });
    NavigationService.pageChanges.addListener(_look);
    _watches.addAll([
      ready.close,
      chat.close,
      tooLate.cancel,
      starting.cancel,
      () => NavigationService.pageChanges.removeListener(_look),
    ]);
    _look();
  }

  void _forget() {
    _waiting = null;
    for (final close in _watches) {
      close();
    }
    _watches.clear();
  }

  void _look() {
    final link = _waiting;
    if (link == null || NavigationService.currentRoute == null) return;
    if (_ref.read(chatEntryReadyProvider)) {
      _forget();
      // Not while a page is being built, which can be what told.
      scheduleMicrotask(() => _open(link));
    } else if (_openedMeanwhile) {
      _forget();
    }
  }

  /// Whether somebody opened another chat or page since the link came. The
  /// screens somebody signs in on are none.
  bool get _openedMeanwhile {
    final chat = _ref.read(activeConversationProvider)?.id;
    return chat != null && chat != _chatThen ||
        NavigationService.showsPageBesideChat &&
            NavigationService.currentRoute != _routeThen;
  }

  Future<void> _open(ConduitLink link) async {
    if (!_ref.mounted) return;
    _ref.read(launchHoldProvider).end();
    await uncoverApp();
    if (!_ref.mounted) return;
    switch (link) {
      case ConduitNewChatLink(:final text):
        await _ref
            .read(appIntentCoordinatorProvider.notifier)
            .openChatFromExternal(
              prompt: text,
              focusComposer: true,
              resetChat: true,
            );
      case ConduitChatLink(:final chatId):
        _ref.read(sidebarOverlayDismissRequestProvider.notifier).request();
        final context = NavigationService.context;
        if (context == null || !context.mounted) return;
        await openChatById(context, chatId);
    }
  }
}

/// Closes what iOS presents over the app, which is no page of its own: the
/// in-app browser, where most links are tapped, and Settings.
Future<void> uncoverApp() async {
  await closeInAppBrowser();
  await NativeSheetBridge.instance.dismiss();
}
