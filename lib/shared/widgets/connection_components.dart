import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/models/connection_attempt.dart';

import '../theme/theme_extensions.dart';
import 'adaptive_route_shell.dart';
import 'adaptive_toolbar_components.dart';
import 'platform_ui/platform_ui.dart';
import 'reveal_on_show.dart';
import 'utility_components.dart';

export 'package:conduit_core/models/connection_attempt.dart';

class ConnectionMark extends StatelessWidget {
  const ConnectionMark({
    super.key,
    required this.child,
    this.color,
    this.padding = const EdgeInsets.all(Spacing.sm),
  });

  final Widget child;
  final Color? color;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color ?? theme.buttonPrimary.withValues(alpha: Alpha.highlight),
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
      ),
      child: Padding(padding: padding, child: child),
    );
  }
}

class OpenWebUiConnectionMark extends StatelessWidget {
  const OpenWebUiConnectionMark({
    super.key,
    this.size = TouchTarget.comfortable,
  });

  final double size;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppBorderRadius.md),
      child: Image.asset(
        'assets/icons/open_webui.png',
        width: size,
        height: size,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
      ),
    );
  }
}

class ConnectionWebAuthScaffold extends StatelessWidget {
  const ConnectionWebAuthScaffold({
    super.key,
    required this.title,
    required this.body,
    this.onBack,
    this.backLabel,
    this.onRefresh,
    this.bottomChrome,
  });

  final String title;
  final Widget body;
  final VoidCallback? onBack;
  final String? backLabel;
  final VoidCallback? onRefresh;
  final Widget? bottomChrome;

  @override
  Widget build(BuildContext context) {
    final materialL10n = MaterialLocalizations.of(context);
    final backName = backLabel ?? materialL10n.backButtonTooltip;
    final backButton = onBack == null
        ? null
        : AdaptiveTooltip(
            message: backName,
            excludeFromSemantics: true,
            child: ConduitAdaptiveAppBarIconButton(
              icon: context.usesCupertinoChrome
                  ? CupertinoIcons.chevron_back
                  : Icons.arrow_back,
              semanticLabel: backName,
              onPressed: onBack,
            ),
          );

    return AdaptiveRouteShell(
      backgroundColor: context.conduitTheme.surfaceBackground,
      bodySafeArea: true,
      appBar: AdaptiveAppBar(
        title: title,
        leading: backButton,
        tintColor: context.conduitTheme.textPrimary,
        actions: [
          if (onRefresh != null)
            AdaptiveAppBarAction(
              iosSymbol: 'arrow.clockwise',
              icon: context.usesCupertinoChrome
                  ? CupertinoIcons.refresh
                  : Icons.refresh,
              semanticLabel: materialL10n.refreshIndicatorSemanticLabel,
              onPressed: onRefresh!,
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(child: body),
          if (bottomChrome != null) SafeArea(top: false, child: bottomChrome!),
        ],
      ),
    );
  }
}

class ConnectionAttemptBanner extends StatelessWidget {
  const ConnectionAttemptBanner({super.key, required this.state});

  final ConnectionAttemptState state;

  @override
  Widget build(BuildContext context) {
    final banner = UtilityStatusBanner(
      message: state.message ?? '',
      tone: switch (state.phase) {
        ConnectionAttemptPhase.connecting => UtilityStatusTone.info,
        ConnectionAttemptPhase.connected => UtilityStatusTone.success,
        ConnectionAttemptPhase.failed => UtilityStatusTone.error,
        ConnectionAttemptPhase.idle => UtilityStatusTone.neutral,
      },
      progress: state.isBusy,
    );
    return AnimatedSwitcher(
      duration: context.motionDuration(AnimationDuration.microInteraction),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeOutCubic,
      child: !state.isVisible
          ? const SizedBox.shrink(key: ValueKey<String>('connection-idle'))
          : KeyedSubtree(
              key: ValueKey<ConnectionAttemptPhase>(state.phase),
              child: state.phase == ConnectionAttemptPhase.failed
                  ? RevealOnShow(message: state.message ?? '', child: banner)
                  : banner,
            ),
    );
  }
}
