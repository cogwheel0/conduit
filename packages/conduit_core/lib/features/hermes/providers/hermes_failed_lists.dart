import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/providers/hermes_lists_return.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_session_news.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleReleasesProvider;
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;

/// Reads what the Hermes tab lists (conversations, bots and rooms) again when
/// it could not be read, and the conversations also when they were read a while
/// ago ([kHermesSessionsFresh]), and something makes that worth trying: the list comes
/// on screen, the app comes to the front, the network or inbuilt Tailscale is back, or the
/// schedules, which ask on a timer of their own, can be read again. Watched
/// only while the list is on screen.
///
/// Nothing tells that Hermes itself is back: the conversations are read over
/// plain requests, and an idle gateway socket stays closed. Until one of
/// these happens, the person's Retry or pull reads them.
final hermesFailedListReadsProvider = Provider.autoDispose<void>((ref) {
  void readAgain() {
    if (!ref.mounted) return;
    readFailedHermesListsAgain(ref.container);
    readOldHermesSessionsAgain(ref.container);
  }

  // Providers can't change while one is built.
  scheduleMicrotask(readAgain);

  final lifecycle = ref.watch(appLifecycleProvider);
  var away = lifecycle.current?.isBackground ?? false;
  final phases = lifecycle.changes.listen((phase) {
    if (phase.isBackground) {
      away = true;
    } else if (away && phase == AppLifecyclePhase.resumed) {
      away = false;
      readAgain();
    }
  });
  ref.onDispose(phases.cancel);

  // Weak: neither is started for this.
  ref.listen(isOnlineProvider, weak: true, (was, online) {
    if (was == false && online) readAgain();
  });
  ref.listen(tailscaleReleasesProvider, weak: true, (was, _) {
    if (was != null) readAgain();
  });
  ref.listen(hermesJobsProvider, weak: true, (was, jobs) {
    if ((was?.hasError ?? false) && !jobs.hasError) readAgain();
  });
});

/// How often the rooms are read again while they are listed on screen: Hermes
/// pushes nothing, so news in a room nobody has open shows this late.
const Duration kHermesRoomListInterval = Duration(seconds: 15);

/// Reads the rooms again as long as this is watched, which is while they are on
/// screen: as they come there, as the app comes to the front, and every
/// [kHermesRoomListInterval] while it is there.
final hermesRoomsOnScreenProvider = Provider.autoDispose<void>((ref) {
  void readAgain() {
    if (!ref.mounted || !ref.read(hermesRoomsProvider.exists)) return;
    if (ref.read(hermesRoomsProvider).isLoading) return;
    ref.container.invalidate(hermesRoomsProvider);
  }

  // Providers can't change while one is built.
  scheduleMicrotask(readAgain);

  final lifecycle = ref.watch(appLifecycleProvider);
  bool away() => lifecycle.current?.isBackground ?? false;
  final timer = Timer.periodic(kHermesRoomListInterval, (_) {
    if (!away()) readAgain();
  });
  var wasAway = away();
  final phases = lifecycle.changes.listen((phase) {
    if (phase.isBackground) {
      wasAway = true;
    } else if (wasAway && phase == AppLifecyclePhase.resumed) {
      wasAway = false;
      readAgain();
    }
  });
  ref
    ..onDispose(timer.cancel)
    ..onDispose(phases.cancel);
});

/// Reads those of [lists] (all the Hermes tab has, without it) again whose
/// last read failed. One already being read again is left to finish.
void readFailedHermesListsAgain(
  ProviderContainer container, [
  List<HermesListProvider>? lists,
]) {
  for (final list in lists ?? hermesTabLists) {
    // The rooms of a gateway that has none are never asked for.
    if (!container.read(list.exists)) continue;
    final state = container.read(list);
    if (state.hasError && !state.isLoading) container.invalidate(list);
  }
}

/// [readFailedHermesListsAgain] as somebody asks for it: [hermesListsAskedProvider]
/// has them until they are read.
void askForFailedHermesLists(
  ProviderContainer container, [
  List<HermesListProvider>? lists,
]) {
  container.read(hermesListsAskedProvider.notifier)._ask([
    for (final list in lists ?? hermesTabLists)
      if (container.read(list.exists) && container.read(list).hasError) list,
  ]);
  readFailedHermesListsAgain(container, lists);
}

/// The lists that are being read because somebody asked. One whose sign-in has ended
/// goes on saying so through any other read: it is only tried, and the words and their
/// button are needed.
final hermesListsAskedProvider =
    NotifierProvider<HermesListsAsked, Set<HermesListProvider>>(
      HermesListsAsked.new,
    );

class HermesListsAsked extends Notifier<Set<HermesListProvider>> {
  @override
  Set<HermesListProvider> build() {
    for (final list in hermesTabLists) {
      ref.listen(list, weak: true, (_, now) {
        if (now.isLoading || !state.contains(list)) return;
        state = {...state}..remove(list);
      });
    }
    return const {};
  }

  void _ask(List<HermesListProvider> lists) => state = {...state, ...lists};
}

/// Has the roster read anew where the last read of it failed, for opening a
/// bot by its name: a list that shows it may be older than the failure.
/// One already read again is waited for.
void readFailedHermesRosterAgain(ProviderContainer container) =>
    readFailedHermesListsAgain(container, [hermesBotsProvider]);
