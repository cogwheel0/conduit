import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

final class _Online extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool value) => state = value;
}

final _online = NotifierProvider<_Online, bool>(_Online.new);

/// Whether the server can be reached is the test's to say ([SetOnline]).
///
/// The app finds it out by more than the network's report: a late answer to an
/// earlier read brings it back online, and its own checks of a server that is
/// gone take it offline, both when they come. A test that reported the network
/// and waited for the change hung where one of them came first.
final Override onlineIsTheTests = isOnlineProvider.overrideWith(
  (ref) => ref.watch(_online),
);

extension SetOnline on ProviderContainer {
  /// Completes once what listens has heard.
  Future<void> setOnline(bool online) {
    read(_online.notifier).set(online);
    return pump();
  }
}
