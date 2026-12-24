import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/sync/message_deletes.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';

/// Says that the server does not delete messages deleted here earlier, which
/// are back. The open chat shows them by itself, as it follows the store.
final messageDeleteRefusedNoticeProvider = Provider<void>((ref) {
  void say() {
    final context = NavigationService.context;
    final l10n = context == null ? null : AppLocalizations.of(context);
    if (l10n == null) return;
    ref
        .read(uiRequestPortProvider)
        .notify(UiNoticeLevel.warning, l10n.messageDeleteRefused);
  }

  final back = ref
      .watch(messageDeletesTakenBackProvider)
      .stream
      .listen((_) => say());
  ref.onDispose(back.cancel);
});
