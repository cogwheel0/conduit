import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show toolsListProvider;
import 'package:riverpod/riverpod.dart';

/// Calls [changed] when a sign-in to a tool began to count, or ended: what
/// `composer.options` offers has changed. Weak, so a tool list nobody asked
/// for yet is not read for this.
ProviderSubscription<String?> watchToolSignIns(
  ProviderContainer container,
  void Function() changed,
) => container.listen<String?>(
  toolsListProvider.select(
    (tools) => tools.value
        ?.where((tool) => tool.needsSignIn)
        .map((tool) => tool.id)
        .join(' '),
  ),
  (previous, next) {
    if (previous != null && next != null) changed();
  },
  weak: true,
);
