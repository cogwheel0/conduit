import 'dart:async';

import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isLoadingConversationProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart';

/// A Hermes chat whose page is shown while it is still being read.
@immutable
final class HermesChatOpening {
  const HermesChatOpening({required this.title, this.failure});

  final String title;

  /// Why it could not be read, or null while it is being read, or waits for
  /// inbuilt Tailscale to come up.
  final Object? failure;

  @override
  bool operator ==(Object other) =>
      other is HermesChatOpening &&
      other.title == title &&
      other.failure == failure;

  @override
  int get hashCode => Object.hash(title, failure);
}

/// How one try to open the chat went.
enum HermesOpenTry { opened, overtaken, failed }

/// The Hermes chat being opened, or null. Its page is there from the first
/// moment, and it is read again by itself once what it waits for is there.
final hermesChatOpeningProvider =
    NotifierProvider<HermesChatOpenings, HermesChatOpening?>(
      HermesChatOpenings.new,
    );

final class HermesChatOpenings extends Notifier<HermesChatOpening?> {
  /// Which opening the page is for: one that is over opens nothing.
  int _opening = 0;

  /// While a try claims the open for itself.
  bool _claims = false;
  Completer<void>? _again;

  /// How often Tailscale said something new.
  int _told = 0;

  @override
  HermesChatOpening? build() {
    // Another chat, a new one or another backend's, takes its place.
    ref.listen(hermesSessionNavigationEpochProvider, (_, _) {
      if (!_claims) _end();
    });
    ref.listen(isLoadingConversationProvider, (_, loading) {
      if (loading) _end();
    });

    ref.listen(tailscaleReleasesProvider, (_, _) => _wake());
    ref.listen(isOnlineProvider, (was, online) {
      if (was == false && online) _wake();
    });
    // Its secrets read, or signed in to again.
    ref.listen(hermesApiServiceProvider, (_, service) {
      if (service != null) _wake();
    });
    // Tailscale no longer starting: up, or stopped for a reason to be told.
    final routes = ref.watch(tailscaleRouterProvider).changes.listen((_) {
      _told++;
      if (state?.failure == null && _again != null && !_waitsForNode()) _wake();
    });
    final phases = ref.watch(appLifecycleProvider).changes.listen((phase) {
      if (phase == AppLifecyclePhase.resumed) _wake();
    });
    ref.onDispose(() {
      routes.cancel();
      phases.cancel();
      _wake();
    });
    return null;
  }

  void _wake() {
    final again = _again;
    if (again != null && !again.isCompleted) again.complete();
  }

  /// Shows the page of the chat called [title] and runs [attempt] until it
  /// opens the chat or something else takes its place. [attempt] claims its
  /// open before it first waits, and tells why it failed; it opens nothing once
  /// the page is no longer wanted.
  Future<HermesOpenTry> open(
    String title,
    Future<HermesOpenTry> Function({
      required bool Function() stillWanted,
      required void Function(Object error) onFailed,
    })
    attempt,
  ) async {
    _end();
    final opening = _opening;
    bool wanted() => ref.mounted && opening == _opening;
    state = HermesChatOpening(title: title);
    while (true) {
      Object? failure;
      final told = _told;
      _claims = true;
      final Future<HermesOpenTry> trying;
      try {
        trying = attempt(
          stillWanted: wanted,
          onFailed: (error) => failure = error,
        );
      } finally {
        _claims = false;
      }
      final outcome = await trying;
      if (outcome != HermesOpenTry.failed) {
        if (wanted()) _end();
        return outcome;
      }
      if (!wanted()) return HermesOpenTry.overtaken;
      if (!_waitsForNode()) {
        // Up since it was refused for starting. With nothing new told, trying
        // at once would only be refused again.
        if (_told != told &&
            tailscaleRefusalIn(failure)?.reason ==
                TailscaleRefusalReason.starting) {
          continue;
        }
        state = HermesChatOpening(
          title: title,
          failure: failure ?? StateError('Hermes is not ready.'),
        );
      }
      final again = _again = Completer<void>();
      await again.future;
      if (!wanted()) return HermesOpenTry.overtaken;
      _again = null;
      state = HermesChatOpening(title: title);
    }
  }

  /// Whether the gateway in use is only out of reach until inbuilt Tailscale
  /// has started.
  bool _waitsForNode() {
    final config = ref.read(hermesConfigProvider);
    final gateway = Uri.tryParse(config.baseUrl);
    if (gateway == null) return false;
    final route = ref
        .read(tailscaleRouterProvider)
        .decide(gateway, explicitOverride: config.tailscaleRouting);
    return route is TailscaleRefusedRoute &&
        route.reason == TailscaleRefusalReason.starting;
  }

  /// Try Again.
  void readAgain() {
    if (state?.failure != null) _wake();
  }

  /// Back: what still comes in opens nothing.
  void leave() {
    if (state == null) return;
    _end();
    ref.read(hermesSessionNavigationEpochProvider.notifier).bump();
  }

  void _end() {
    _opening++;
    _wake();
    _again = null;
    if (state != null) state = null;
  }
}
