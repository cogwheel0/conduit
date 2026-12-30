import 'dart:async';

import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../services/hermes_sign_in_again.dart';

/// Why a Hermes list could not be read, for its [error]: that the sign-in has
/// ended, else [other].
String hermesListErrorText(
  AppLocalizations l10n,
  Object? error, {
  required String? name,
  required String other,
}) => hermesSignedOut(error)
    ? l10n.answerErrorSignedOut(name?.trim().isNotEmpty ?? false ? name! : 'Hermes')
    : other;

/// Says inside a list that part of it could not be read, with what helps. While
/// it is [reading] again it says so in the same room: the failure is the last
/// read's, which can be long ago.
class HermesListLoadError extends ConsumerWidget {
  const HermesListLoadError({
    super.key,
    required this.error,
    required this.message,
    required this.onRetry,
    this.reading = false,
  });

  final Object? error;

  /// For any other [error] than an ended sign-in.
  final String message;
  final VoidCallback onRetry;
  final bool reading;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.xs,
      ),
      child: Stack(
        alignment: AlignmentDirectional.centerStart,
        children: [
          Visibility(
            visible: !reading,
            maintainState: true,
            maintainAnimation: true,
            maintainSize: true,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    hermesListErrorText(
                      l10n,
                      error,
                      name: ref.watch(hermesActiveConnectionNameProvider),
                      other: message,
                    ),
                    style: AppTypography.bodySmallStyle.copyWith(
                      color: theme.error,
                    ),
                  ),
                ),
                const SizedBox(width: Spacing.sm),
                HermesListRetry(error: error, onPressed: onRetry),
              ],
            ),
          ),
          if (reading)
            Text(
              l10n.connecting,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
        ],
      ),
    );
  }
}

/// Retry for a Hermes list that could not be read with [error], or Sign In Again
/// where only that helps.
class HermesListRetry extends ConsumerWidget {
  const HermesListRetry({super.key, this.error, required this.onPressed});

  final Object? error;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final gateway = hermesSignedOut(error)
        ? hermesToSignInTo(ref.watch(hermesApiServiceProvider))
        : null;
    return AdaptiveButton(
      onPressed: gateway == null
          ? onPressed
          : _signInFrom(context, gateway),
      label: gateway == null ? l10n.retry : l10n.hermesGatewaySignInAgain,
      style: AdaptiveButtonStyle.tinted,
      size: AdaptiveButtonSize.small,
    );
  }
}

/// Signs in to [gateway] again. What [context] shows may be gone by the time
/// that is tapped or fails, so nothing is taken from it later.
VoidCallback _signInFrom(
  BuildContext context,
  HermesDesktopApiService gateway,
) {
  final container = ProviderScope.containerOf(context, listen: false);
  final app = Navigator.of(context, rootNavigator: true).context;
  return () => unawaited(_signIn(container, app, gateway));
}

Future<void> _signIn(
  ProviderContainer container,
  BuildContext app,
  HermesDesktopApiService gateway,
) async {
  try {
    await signInToHermesAgain(container, gateway);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'sign-in-again-failed',
      scope: 'hermes/sessions',
      error: error,
      stackTrace: stackTrace,
    );
    if (!app.mounted) return;
    AdaptiveSnackBar.show(
      app,
      message: AppLocalizations.of(app)!.hermesErrorActionFailed,
      type: AdaptiveSnackBarType.error,
    );
  }
}

/// Says that a Hermes chat or a bot could not be opened: that the sign-in has
/// ended, with Sign In Again where that can be done here, else [other].
void sayHermesNotOpened(
  BuildContext context,
  Object error, {
  required String other,
}) {
  final l10n = AppLocalizations.of(context)!;
  final container = ProviderScope.containerOf(context, listen: false);
  final gateway = hermesSignedOut(error)
      ? hermesToSignInTo(container.read(hermesApiServiceProvider))
      : null;
  AdaptiveSnackBar.show(
    context,
    message: hermesListErrorText(
      l10n,
      error,
      name: container.read(hermesActiveConnectionNameProvider),
      other: other,
    ),
    type: AdaptiveSnackBarType.error,
    action: gateway == null ? null : l10n.hermesGatewaySignInAgain,
    onActionPressed: gateway == null ? null : _signInFrom(context, gateway),
  );
}
