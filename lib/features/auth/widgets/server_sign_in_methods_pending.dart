import 'package:conduit/l10n/app_localizations.dart';
import 'package:flutter/widgets.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';

/// The sign-in page's methods while it asks the server what it offers, or
/// when it could not learn that: never a guess, which on Open WebUI 0.14.2
/// and later would offer sign-ins that cannot work there.
class ServerSignInMethodsPending extends StatelessWidget {
  const ServerSignInMethodsPending({
    super.key,
    required this.failed,
    required this.onRetry,
  });

  final bool failed;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final style = context.conduitTheme.bodyMedium?.copyWith(
      color: context.conduitTheme.textSecondary,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.xl),
      child: Column(
        children: [
          if (failed) ...[
            Text(
              l10n.couldNotConnectGeneric,
              style: style,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: Spacing.lg),
            ConduitButton(text: l10n.retry, onPressed: onRetry),
          ] else ...[
            const AdaptiveProgressIndicator(),
            const SizedBox(height: Spacing.lg),
            Text(l10n.ssoLoadingLogin, style: style),
          ],
        ],
      ),
    );
  }
}
