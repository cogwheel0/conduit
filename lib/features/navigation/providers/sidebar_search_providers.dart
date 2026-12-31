import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'sidebar_search_providers.g.dart';

/// Whether the sidebar header search field is expanded.
@Riverpod(keepAlive: true)
class SidebarHeaderSearchExpanded extends _$SidebarHeaderSearchExpanded {
  @override
  bool build() => false;

  void setExpanded(bool value) => state = value;
}

/// Shared search input for every searchable sidebar destination. Its words go
/// with the account they were typed in.
@Riverpod(keepAlive: true)
TextEditingController sidebarSearchFieldController(Ref ref) {
  final controller = TextEditingController();
  // The container's: this provider's own listener pauses while nothing on
  // screen watches it.
  final account = ref.container.listen(
    personInChargeProvider,
    (_, _) => controller.clear(),
  );
  ref.onDispose(account.close);
  ref.onDispose(controller.dispose);
  return controller;
}

@Riverpod(keepAlive: true)
FocusNode sidebarSearchFieldFocusNode(Ref ref) {
  final node = FocusNode(debugLabel: 'sidebar_header_search');
  ref.onDispose(node.dispose);
  return node;
}

void openSidebarSearch(WidgetRef ref) {
  ref.read(sidebarHeaderSearchExpandedProvider.notifier).setExpanded(true);
  final focusNode = ref.read(sidebarSearchFieldFocusNodeProvider);
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (focusNode.context != null) focusNode.requestFocus();
  });
}

void closeSidebarSearch(WidgetRef ref) {
  ref.read(sidebarSearchFieldControllerProvider).clear();
  ref.read(sidebarSearchFieldFocusNodeProvider).unfocus();
  ref.read(sidebarHeaderSearchExpandedProvider.notifier).setExpanded(false);
}
