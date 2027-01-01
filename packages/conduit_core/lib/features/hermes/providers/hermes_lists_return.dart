import 'package:riverpod/misc.dart' show ProviderBase;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show hermesSignedOut;

typedef HermesListProvider = ProviderBase<AsyncValue<Object?>>;

/// What the Hermes tab lists.
final List<HermesListProvider> hermesTabLists = [
  hermesSessionsProvider,
  hermesArchivedSessionsProvider,
  hermesBotsProvider,
  hermesRoomCapabilitiesProvider,
  hermesRoomsProvider,
];

/// The lists of [hermesTabLists] that failed while the gateway was away and
/// are being read again now that it is back: their failure is not told. That
/// it is back shows in any of them being read after it had failed, and has the
/// others read at once. One that fails twice more has a fault that lasts.
///
/// One that fails while the conversations can be read isn't told either, until
/// they have been read again: where the gateway has gone, their failure tells
/// of it, for all of them.
///
/// Watched where the lists are drawn. Kept after that: what came back while none
/// was is known as they are drawn again.
final hermesListsReturningProvider =
    NotifierProvider<HermesListsReturning, Set<HermesListProvider>>(
      HermesListsReturning.new,
    );

class HermesListsReturning extends Notifier<Set<HermesListProvider>> {
  /// Those that have a second read left.
  final _another = <HermesListProvider>{};

  /// Those that wait for the conversations.
  final _waiting = <HermesListProvider>{};

  @override
  Set<HermesListProvider> build() {
    _another.clear();
    _waiting.clear();
    for (final list in hermesTabLists) {
      // Weak: the rooms of a gateway that has none are never asked for.
      ref.listen(list, weak: true, (was, now) {
        if (now.isLoading) return;
        final failed = was?.hasError ?? false;
        if (!now.hasError) {
          _end(list);
          if (failed) _isBack(list);
        } else if (failed || hermesSignedOut(now.error)) {
          _failedAgain(list, now.error);
        } else {
          _asksConversations(list);
        }
        if (list == hermesSessionsProvider) _waiting.toSet().forEach(_end);
      });
    }
    return const {};
  }

  void _isBack(HermesListProvider read) {
    final container = ref.container;
    final failed = {
      for (final list in hermesTabLists)
        if (list != read &&
            !state.contains(list) &&
            container.read(list.exists) &&
            container.read(list).hasError)
          list,
    };
    if (failed.isEmpty) return;
    // An ended sign-in stays told while it is read again.
    final quiet = {
      for (final list in failed)
        if (!hermesSignedOut(container.read(list).error)) list,
    };
    _another.addAll(quiet);
    state = {...state, ...quiet};
    for (final list in failed) {
      if (!container.read(list).isLoading) container.invalidate(list);
    }
  }

  void _asksConversations(HermesListProvider list) {
    final container = ref.container;
    if (list == hermesSessionsProvider ||
        !container.read(hermesSessionsProvider.exists)) {
      return;
    }
    final conversations = container.read(hermesSessionsProvider);
    if (conversations.hasError) return;
    _waiting.add(list);
    state = {...state, list};
    if (!conversations.isLoading) container.invalidate(hermesSessionsProvider);
  }

  void _failedAgain(HermesListProvider list, Object? error) {
    if (_waiting.contains(list) && !hermesSignedOut(error)) return;
    if (_another.remove(list) && !hermesSignedOut(error)) {
      ref.container.invalidate(list);
    } else {
      _end(list);
    }
  }

  void _end(HermesListProvider list) {
    _another.remove(list);
    _waiting.remove(list);
    if (state.contains(list)) state = {...state}..remove(list);
  }
}
