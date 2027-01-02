import 'dart:async';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatPageAddress;
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider, activeServerProvider;
import 'package:conduit_core/providers/host_ports.dart'
    show openExternalUrlProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/assistant_detail_header.dart';
import '../../../shared/widgets/conduit_components.dart';

/// Where an answer has a drawing that only a plugin's page in the browser can
/// show: what it is, and the way there if the chat has a page.
class PluginDrawingLine extends ConsumerWidget {
  const PluginDrawingLine({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    // Read again below, once it is known.
    ref.watch(activeServerProvider);
    final address = chatPageAddress(ref, ref.watch(activeConversationProvider));
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            l10n.pluginDrawingNotShown,
            style: AssistantDetailHeader.titleStyle(context),
          ),
          if (address != null)
            // Its label stands under the line, not its padding.
            Transform.translate(
              offset: Offset(
                Directionality.of(context) == TextDirection.ltr
                    ? -Spacing.md
                    : Spacing.md,
                0,
              ),
              child: ConduitTextButton(
                text: l10n.videoOpenInBrowser,
                isPrimary: true,
                onPressed: () => unawaited(_open(context, ref, address)),
              ),
            ),
        ],
      ),
    );
  }

  /// In the browser itself: the person is signed in there, and a link to a
  /// chat of their own would open in the app.
  Future<void> _open(BuildContext context, WidgetRef ref, String url) async {
    final opened = await ref.read(openExternalUrlProvider).open(Uri.parse(url));
    if (opened || !context.mounted) return;
    UiUtils.showMessage(
      context,
      AppLocalizations.of(context)!.errorMessage,
      isError: true,
    );
  }
}
