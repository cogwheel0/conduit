import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show toolsListProvider;
import 'package:conduit_core/models/tool.dart';
import 'package:riverpod/riverpod.dart';

/// Calls [changed] when a sign-in to a tool began to count, or ended, or the
/// tools could be read again after a failure, which left a window that asked
/// meanwhile without any: what `composer.options` offers has changed. Not
/// for the first list. Weak, so a tool list nobody asked for yet is not read
/// for this.
ProviderSubscription<AsyncValue<List<Tool>>> watchToolSignIns(
  ProviderContainer container,
  void Function() changed,
) {
  String? needed(AsyncValue<List<Tool>>? tools) => tools?.value
      ?.where((tool) => tool.needsSignIn)
      .map((tool) => tool.id)
      .join(' ');
  return container.listen(toolsListProvider, (previous, next) {
    if (next.hasError || !next.hasValue) return;
    final before = needed(previous);
    if ((previous?.hasError ?? false) ||
        (before != null && before != needed(next))) {
      changed();
    }
  }, weak: true);
}
