import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_core/models/answer_failure.dart';
import 'package:conduit_core/models/chat_message.dart' show ChatMessageError;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../auth/services/https_address_question.dart';
import '../../auth/services/server_address_wording.dart';

/// Whether [server], the one in use, is used at an http address, so that
/// [useHttps] can help where that refused something.
bool httpsCanHelp(ServerConfig? server) =>
    server != null && Uri.parse(server.url).isScheme('http');

/// Moves the address in use to its https one, and says why where that fails:
/// through [tell], where that does.
Future<void> useHttps(
  BuildContext context,
  ProviderContainer container, {
  bool Function(String message)? tell,
}) async {
  // The navigator's: what it was pressed on may be gone meanwhile, and its chat
  // is read again from the new address.
  final page = Navigator.of(context, rootNavigator: true).context;
  final l10n = AppLocalizations.of(context)!;
  final problem = await _problemOf(page, container, l10n);
  if (problem == null || !page.mounted) return;
  if (tell?.call(problem) ?? false) return;
  AdaptiveSnackBar.show(
    page,
    message: problem,
    type: AdaptiveSnackBarType.error,
  );
}

/// Why the address stayed as it was; null when it moved, or the user said no.
Future<String?> _problemOf(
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
    final to = await httpsAddressInItsPlace(container, move);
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

/// [text], what an answer's [error] says. Where the server's http address is why,
/// as long as that is in use, [UseHttpsButton] stands below in place of the way
/// through Settings, but not in a chat that is [readOnly]. Once the https one is,
/// nothing is left to change there. A temporary chat's message doesn't wait: it is
/// asked again by hand.
class UseHttpsOffer extends ConsumerWidget {
  const UseHttpsOffer({
    super.key,
    required this.error,
    required this.text,
    required this.style,
    required this.readOnly,
  });

  final ChatMessageError error;
  final String text;
  final bool readOnly;
  final TextStyle? style;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final said = Text(text, style: style);
    if (error.failure?.known != AnswerErrorCode.httpsOnly) return said;
    final server = ref.watch(activeServerProvider).asData?.value;
    if (server == null) return said;
    final offered = httpsCanHelp(server);
    if (offered && readOnly) return said;
    final reason = Text(
      AppLocalizations.of(context)!.queuedNeedsHttps,
      style: style,
    );
    if (!offered) return reason;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      spacing: Spacing.sm,
      children: [
        reason,
        const UseHttpsButton(),
      ],
    );
  }
}

/// Moves the address in use to its https one, for an answer that waits because
/// the server takes messages only there. The outbox sends it once it has moved.
class UseHttpsButton extends ConsumerStatefulWidget {
  const UseHttpsButton({super.key, this.tell});

  /// Says why the address stayed, where a notice of the page's would be hidden.
  final bool Function(String message)? tell;

  @override
  ConsumerState<UseHttpsButton> createState() => _UseHttpsButtonState();
}

class _UseHttpsButtonState extends ConsumerState<UseHttpsButton> {
  bool _moving = false;

  Future<void> _move() async {
    setState(() => _moving = true);
    await useHttps(
      context,
      ProviderScope.containerOf(context, listen: false),
      tell: widget.tell,
    );
    if (mounted) setState(() => _moving = false);
  }

  @override
  Widget build(BuildContext context) => ConduitButton(
    onPressed: _moving ? null : _move,
    isLoading: _moving,
    text: AppLocalizations.of(context)!.serverHttpsOfferAccept,
    isCompact: true,
  );
}
