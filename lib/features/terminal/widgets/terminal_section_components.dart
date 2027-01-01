import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart'
    show ChatMachine;
import 'package:material_ui/material_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/adaptive_glass.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/utils/utf16_sanitizer.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/utility_components.dart';

/// Why no terminal can be chosen in a chat that is held to [machine].
String chatMachineNote(AppLocalizations l10n, ChatMachine machine) =>
    machine.ofAgent
    ? l10n.agentMachineOnly(machine.name)
    : l10n.folderMachineOnly(machine.name);

class TerminalIconActionButton extends StatelessWidget {
  const TerminalIconActionButton({
    required this.tooltip,
    required this.iosIcon,
    required this.materialIcon,
    required this.onPressed,
    this.compact = false,
    super.key,
  });

  final String tooltip;
  final IconData iosIcon;
  final IconData materialIcon;
  final VoidCallback? onPressed;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final iconSize = compact ? IconSize.sm : IconSize.medium;
    final minSide = compact ? TouchTarget.micro : TouchTarget.medium;
    final usesOpaqueFallback = conduitUsesOpaqueGlassFallback();
    return AdaptiveTooltip(
      message: tooltip,
      excludeFromSemantics: PlatformUiCapabilities.usesNativeIOS26,
      child: AdaptiveButton.icon(
        onPressed: onPressed,
        enabled: onPressed != null,
        semanticLabel: tooltip,
        style: usesOpaqueFallback
            ? AdaptiveButtonStyle.filled
            : AdaptiveButtonStyle.glass,
        color: usesOpaqueFallback ? theme.surfaceContainerHighest : null,
        size: compact ? AdaptiveButtonSize.small : AdaptiveButtonSize.medium,
        minSize: Size(minSide, minSide),
        padding: compact ? const EdgeInsets.all(Spacing.xxs) : EdgeInsets.zero,
        borderRadius: BorderRadius.circular(AppBorderRadius.circular),
        useSmoothRectangleBorder: false,
        icon: UiUtils.platformIcon(ios: iosIcon, android: materialIcon),
        iconSize: iconSize,
        iconColor: onPressed != null ? theme.iconSecondary : theme.iconDisabled,
      ),
    );
  }
}

class TerminalInfoCard extends StatelessWidget {
  const TerminalInfoCard(this.message, {this.onRetry, super.key});

  final String message;

  /// Set where the message tells of a failure.
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final text = Text(
      sanitizeUtf16(message),
      style: AppTypography.bodyMediumStyle.copyWith(
        color: context.conduitTheme.textSecondary,
      ),
    );
    return InsetGroupedSection(
      padding: const EdgeInsets.all(Spacing.md),
      color: context.conduitTheme.groupedSurfaceOnPage,
      child: onRetry == null
          ? text
          : Row(
              children: [
                Expanded(child: Semantics(liveRegion: true, child: text)),
                const SizedBox(width: Spacing.sm),
                ConduitTextButton(
                  text: AppLocalizations.of(context)!.retry,
                  isPrimary: true,
                  onPressed: onRetry,
                ),
              ],
            ),
    );
  }
}
