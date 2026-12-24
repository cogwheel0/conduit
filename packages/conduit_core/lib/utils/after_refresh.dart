import 'package:riverpod/riverpod.dart';

/// Runs [work] once the providers of [container] due for a new value have it.
///
/// For a listener. Riverpod calls it in the middle of a refresh, while the
/// provider it listens to is still telling its followers. What follows that
/// one through another provider is then old, or is built by the read before
/// that other one, and built again after it in the same refresh. A debug build
/// refuses the second time, and refreshes nothing any more. A notifier reading
/// its own `state` brings on all it listens to in the same way.
///
/// So a listener goes by what it is given. One that needs more at once
/// listens to one provider that follows all of it. What can wait comes here.
/// [work] checks for itself that it is still wanted.
Future<void> afterRefresh(ProviderContainer container, void Function() work) =>
    container.pump().then((_) => work());
