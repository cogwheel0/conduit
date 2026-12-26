import 'package:conduit/l10n/app_localizations.dart';
import 'package:flutter/widgets.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import 'auth_grouped_form.dart';

/// In place of the fields for a password, for a server that sends the app on
/// from http to [address], its https one: a password is refused before that
/// (`httpsSignInAddressProvider`), and [HttpsSignInButton] leads there.
class HttpsSignInNotice extends StatelessWidget {
  const HttpsSignInNotice({required this.address, this.error, super.key});

  final String address;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final words = AppLocalizations.of(context)!.signInHttpsNeeded(address);
    if (context.usesCupertinoChrome) {
      return AuthGroupedSection(
        error: error,
        children: [
          Padding(
            padding: const EdgeInsets.all(authGroupedInset),
            child: Text(
              words,
              style: context.conduitTheme.bodyMedium?.copyWith(
                color: context.conduitTheme.textPrimary,
              ),
            ),
          ),
        ],
      );
    }
    return Text(
      words,
      style: context.conduitTheme.bodyMedium?.copyWith(
        color: context.conduitTheme.textSecondary,
      ),
    );
  }
}

/// Goes on at the https address of [HttpsSignInNotice].
class HttpsSignInButton extends StatelessWidget {
  const HttpsSignInButton({
    required this.busy,
    required this.onPressed,
    super.key,
  });

  final bool busy;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final label = AppLocalizations.of(context)!.serverHttpsOfferAccept;
    return context.usesCupertinoChrome
        ? AuthPrimaryButton(label: label, busy: busy, onPressed: onPressed)
        : ConduitButton(
            text: label,
            isFullWidth: true,
            isLoading: busy,
            onPressed: busy ? null : onPressed,
          );
  }
}
