/// The rule an Open WebUI server's admin sets for pages made of someone else's
/// HTML in its chats (`IFRAME_CSP`): a tool's page, a preview of code, a chart.
/// Open WebUI's web client puts it into each of them, and so does Conduit.
library;

import 'dart:async';

import 'package:riverpod/riverpod.dart';

import '../../providers/app_providers.dart';
import '../../providers/backend_mode_providers.dart';
import '../../services/connectivity_service.dart';

/// The rule of the active account's server, a content security policy; empty
/// for none, as where no Open WebUI account is in charge. Null while it isn't
/// known: no such page is shown then. The server is asked again once the device
/// is back online.
final webEmbedServerRuleProvider = Provider<String?>((ref) {
  if (ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
    return '';
  }
  final active = ref.watch(activeServerProvider);
  // Not the last one's while another is read.
  final settled = !active.isLoading && !active.hasError;
  final server = settled ? active.value?.id : null;
  if (settled && server == null) return '';
  final config = ref.watch(backendConfigProvider).value;
  final rule = server != null && config?.serverId == server
      ? config?.embedRule
      : null;
  if (rule == null) {
    ref.listen(isOnlineProvider, (_, online) {
      if (online) askForWebEmbedServerRule(ref.container);
    });
  }
  return rule;
});

/// Asks the server for its rule, for a page that waits for it.
void askForWebEmbedServerRule(ProviderContainer container) => unawaited(
  container
      .read(backendConfigProvider.notifier)
      .refresh(firstWillDo: true)
      // It stays unknown, and the page unshown.
      .catchError((Object _) {}),
);
