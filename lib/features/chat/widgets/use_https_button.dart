import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../auth/services/https_address_question.dart';
import '../../auth/services/server_address_wording.dart';

/// Moves the address in use to its https one, for an answer that waits because
/// the server takes messages only there. The outbox sends it once it has moved.
class UseHttpsButton extends ConsumerStatefulWidget {
  const UseHttpsButton({super.key});

  @override
  ConsumerState<UseHttpsButton> createState() => _UseHttpsButtonState();
}

class _UseHttpsButtonState extends ConsumerState<UseHttpsButton> {
  bool _moving = false;

  Future<void> _move() async {
    // The navigator's: the card may be scrolled away meanwhile, and its chat
    // is read again from the new address.
    final page = Navigator.of(context, rootNavigator: true).context;
    final container = ProviderScope.containerOf(context, listen: false);
    final l10n = AppLocalizations.of(context)!;
    setState(() => _moving = true);
    final problem = await _problemOf(page, container, l10n);
    if (mounted) setState(() => _moving = false);
    if (problem == null || !page.mounted) return;
    AdaptiveSnackBar.show(
      page,
      message: problem,
      type: AdaptiveSnackBarType.error,
    );
  }

  /// Why the address stayed as it was; null when it moved, or the user said no.
  static Future<String?> _problemOf(
    BuildContext page,
    ProviderContainer container,
    AppLocalizations l10n,
  ) async {
    try {
      final server = await container.read(activeServerProvider.future);
      if (!page.mounted) return null;
      if (server == null) return l10n.errorMessage;
      final move = await beginHttpsMove(
        container,
        server: server,
        joining: false,
      );
      // Its https address may be at another port.
      final to =
          await savedHttpsAddress(container, move) ??
          await httpsAddressSentOnTo(container, move) ??
          httpsOfHttpAddress(server.url);
      if (to == null) return l10n.errorMessage;
      if (!page.mounted) return null;
      final failure = await moveToHttps(
        page,
        container,
        server: server,
        to: to,
        joining: false,
        begun: Future.value(move),
      );
      return failure == null ? null : serverAddressFailureText(failure, l10n);
    } on HttpsMoveDeclined {
      return null;
    } catch (error) {
      DebugLogger.error(
        'use-https-failed',
        scope: 'chat/queued',
        data: {'errorType': error.runtimeType.toString()},
      );
      return l10n.errorMessage;
    }
  }

  @override
  Widget build(BuildContext context) => ConduitButton(
    onPressed: _moving ? null : _move,
    isLoading: _moving,
    text: AppLocalizations.of(context)!.serverHttpsOfferAccept,
    isCompact: true,
  );
}
