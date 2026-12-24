import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show toolsListProvider;
import 'package:conduit_core/models/tool.dart';
import 'package:riverpod/riverpod.dart';

/// Calls [changed] when a tool came, went or was renamed, a sign-in to one
/// began to count, or ended, or the tools could be read again after a failure, which left a
/// window that asked meanwhile without any: what `composer.options` offers
/// has changed, and a window lets go of a picked tool that is gone. Not for
/// the first list. Weak, so a tool list nobody asked for yet is not read
/// for this.
ProviderSubscription<AsyncValue<List<Tool>>> watchToolSignIns(
  ProviderContainer container,
  void Function() changed,
) {
  String? offered(AsyncValue<List<Tool>>? tools) => tools?.value
      ?.map(
        (tool) =>
            '${tool.id} ${tool.needsSignIn} ${tool.signedIn} ${tool.name}',
      )
      .join('\n');
  return container.listen(toolsListProvider, (previous, next) {
    if (next.hasError || !next.hasValue) return;
    final before = offered(previous);
    if ((previous?.hasError ?? false) ||
        (before != null && before != offered(next))) {
      changed();
    }
  }, weak: true);
}
