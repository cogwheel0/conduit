import 'dart:async';

import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart' show LaunchMode;

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/external_link_launcher.dart';
import '../../../shared/utils/platform_page_route.dart';
import '../../../shared/widgets/adaptive_route_shell.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/web_content_embed.dart';
import '../../terminal/widgets/terminal_section_components.dart';

/// Shows [page] over the whole screen, until the user closes it or [api] and
/// [session] are no longer those in use.
void showArtifactPage(
  BuildContext context, {
  required String title,
  required ArtifactPage page,
  required Object? api,
  required Object session,
}) => unawaited(
  Navigator.of(context, rootNavigator: true).push(
    buildPlatformPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => ArtifactPageView(
        title: title,
        page: page,
        api: api,
        session: session,
      ),
    ),
  ),
);

/// Opens [address] in the user's own browser, where they may be signed in.
Future<bool> openArtifactInBrowser(Uri address) => launchExternalLink(
  '$address',
  scope: 'chat/artifact',
  mode: LaunchMode.externalApplication,
);

/// A page a model made, sealed off from the app. The web view, what it stored
/// and what runs in it go with this.
class ArtifactPageView extends ConsumerStatefulWidget {
  const ArtifactPageView({
    super.key,
    required this.title,
    required this.page,
    required this.api,
    required this.session,
    this.debugTreatAsSupported,
  });

  final String title;
  final ArtifactPage page;

  /// The account the page was opened for.
  final Object? api;
  final Object session;
  final bool? debugTreatAsSupported;

  @override
  ConsumerState<ArtifactPageView> createState() => _ArtifactPageViewState();
}

class _ArtifactPageViewState extends ConsumerState<ArtifactPageView> {
  bool _closing = false;
  bool _asking = false;

  /// Takes this page away, and a question over it.
  void _close() {
    if (_closing) return;
    _closing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final route = mounted ? ModalRoute.of(context) : null;
      if (route == null || !route.isActive) return;
      route.navigator!
        ..popUntil((other) => identical(other, route))
        ..removeRoute(route);
    });
  }

  /// A script of the page can ask right after any tap, so the user sees where
  /// it leads first. One question at a time.
  Future<void> _openLink(Uri link) async {
    if (_asking || _closing || !mounted) return;
    _asking = true;
    try {
      final l10n = AppLocalizations.of(context)!;
      final target = widget.page.linkToOpen(link);
      final open = await ThemedDialogs.confirm(
        context,
        title: l10n.mcpAppOpenLinkTitle,
        message: '$target',
        confirmText: l10n.mcpAppOpenLinkConfirm,
        goesWithPage: true,
      );
      if (open && mounted && !_closing) await openArtifactInBrowser(target);
    } finally {
      _asking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    if (!identical(ref.watch(apiServiceProvider), widget.api) ||
        !identical(
          ref.watch(openWebUiAuthSessionEpochProvider),
          widget.session,
        )) {
      _close();
    }
    if (_closing) return ColoredBox(color: theme.surfaceBackground);

    final l10n = AppLocalizations.of(context)!;
    final page = widget.page;
    return AdaptiveRouteShell(
      backgroundColor: theme.surfaceBackground,
      bodySafeArea: true,
      appBar: AdaptiveAppBar(
        title: widget.title,
        // The system's own button for such a page says Cancel.
        leading: context.usesCupertinoChrome
            ? AdaptiveButton(
                label: l10n.close,
                style: AdaptiveButtonStyle.plain,
                onPressed: () => Navigator.of(context).maybePop(),
              )
            : null,
      ),
      body: Column(
        children: [
          Expanded(
            child: WebContentFrame.held(
              document: page.document,
              address: page.baseUrl,
              hosts: page.hosts,
              anySite: page.anySite,
              onLink: _openLink,
              debugTreatAsSupported: widget.debugTreatAsSupported,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.md,
              vertical: Spacing.xs,
            ),
            child: Row(
              children: [
                Expanded(
                  child: page.loadsOtherSites
                      ? Text(
                          l10n.htmlFileMissingParts,
                          style: AppTypography.bodySmallStyle.copyWith(
                            color: theme.textSecondary,
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
                const SizedBox(width: Spacing.sm),
                TerminalIconActionButton(
                  tooltip: l10n.terminalOpenInBrowserAction,
                  iosIcon: CupertinoIcons.arrow_up_right,
                  materialIcon: Icons.open_in_new_rounded,
                  onPressed: () =>
                      unawaited(openArtifactInBrowser(page.webAddress)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
