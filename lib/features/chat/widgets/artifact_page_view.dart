import 'dart:async';

import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/artifacts/artifact_saving.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart' show LaunchMode;

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/external_link_launcher.dart';
import '../../../shared/utils/platform_page_route.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/adaptive_route_shell.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/web_content_embed.dart';
import '../../terminal/widgets/terminal_section_components.dart';

/// Shows [page] over the whole screen, until the user closes it or [account] and
/// [session] are no longer those in use.
void showArtifactPage(
  BuildContext context, {
  required String title,
  required ArtifactPage page,
  required ArtifactSaves saves,
  required String account,
  required Object session,
}) => unawaited(
  Navigator.of(context, rootNavigator: true).push(
    buildPlatformPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => ArtifactPageView(
        title: title,
        page: page,
        saves: saves,
        account: account,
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

/// How an opened page's saves reach the app. It is there before the page, which
/// is made with its [bridge].
class ArtifactSaves {
  ArtifactSaving? _saving;

  late final WebContentChannel channel = WebContentChannel(
    (message) async => await _saving?.receive(message) ?? const [],
  );

  ArtifactBridge get bridge =>
      ArtifactBridge(toHost: channel.bridge, deliverName: channel.deliverName);
}

/// A page a model made, sealed off from the app. The web view, what it stored
/// and what runs in it go with this.
class ArtifactPageView extends ConsumerStatefulWidget {
  const ArtifactPageView({
    super.key,
    required this.title,
    required this.page,
    required this.saves,
    required this.account,
    required this.session,
    this.debugTreatAsSupported,
  });

  final String title;
  final ArtifactPage page;
  final ArtifactSaves saves;

  /// The account the page was opened for, by its server's id. Its client is
  /// another once the server is reached at another address.
  final String account;
  final Object session;
  final bool? debugTreatAsSupported;

  @override
  ConsumerState<ArtifactPageView> createState() => _ArtifactPageViewState();
}

class _ArtifactPageViewState extends ConsumerState<ArtifactPageView> {
  bool _closing = false;

  /// The question over the page, if one is open.
  Future<void>? _question;

  @override
  void initState() {
    super.initState();
    widget.saves._saving = ref.read(artifactSavingProvider)(
      widget.page,
      _confirmSaving,
    );
  }

  @override
  void dispose() {
    widget.saves._saving?.close();
    super.dispose();
  }

  Future<bool> _ask(
    String title,
    String message,
    String confirm, [
    String? cancel,
  ]) async {
    final answer = ThemedDialogs.confirm(
      context,
      title: title,
      message: message,
      confirmText: confirm,
      cancelText: cancel,
      goesWithPage: true,
    );
    _question = answer;
    try {
      return await answer && mounted && !_closing;
    } finally {
      _question = null;
    }
  }

  /// Everybody who can open the page gets what it saves, and a model wrote it.
  Future<bool> _confirmSaving(String title) async {
    while (_question != null) {
      await _question;
    }
    if (!mounted || _closing) return false;
    final l10n = AppLocalizations.of(context)!;
    return _ask(
      l10n.artifactSaveTitle(title.isEmpty ? widget.title : title),
      l10n.artifactSaveMessage,
      l10n.mcpAppToolCallAllow,
      l10n.directMcpApprovalDeny,
    );
  }

  /// Takes this page away, and a question over it, and says what became of
  /// changes that were not saved yet.
  void _close() {
    if (_closing) return;
    _closing = true;
    final words = widget.saves._saving?.close();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final route = mounted ? ModalRoute.of(context) : null;
      if (route == null || !route.isActive) return;
      final navigator = route.navigator!
        ..popUntil((other) => identical(other, route))
        ..removeRoute(route);
      if (words != null) {
        UiUtils.showMessage(
          navigator.overlay!.context,
          words,
          isError: true,
          duration: const Duration(seconds: 6),
        );
      }
    });
  }

  /// The page in the web client, at the address the server is reached at now.
  Uri get _webAddress {
    final server = ref.read(apiServiceProvider)?.serverConfig;
    return server?.id == widget.account
        ? artifactWebAddress(Uri.parse(server!.url), widget.page.id)
        : widget.page.webAddress;
  }

  /// A script of the page can ask right after any tap, so the user sees where
  /// it leads first. One question at a time.
  Future<void> _openLink(Uri link) async {
    if (_question != null || _closing || !mounted) return;
    final l10n = AppLocalizations.of(context)!;
    final page = widget.page;
    final own = page.linkToOpen(link);
    final target = own == page.webAddress ? _webAddress : own;
    if (await _ask(
      l10n.mcpAppOpenLinkTitle,
      '$target',
      l10n.mcpAppOpenLinkConfirm,
    )) {
      await openArtifactInBrowser(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final account = ref.watch(
      apiServiceProvider.select((api) => api?.serverConfig.id),
    );
    if (account != null && account != widget.account ||
        !identical(
          ref.watch(openWebUiAuthSessionEpochProvider),
          widget.session,
        )) {
      _close();
    }
    if (_closing) return ColoredBox(color: theme.surfaceBackground);

    final l10n = AppLocalizations.of(context)!;
    final page = widget.page;
    return PopScope(
      // Not only once the page has moved out: nothing more is sent from now on.
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) widget.saves._saving?.close();
      },
      child: AdaptiveRouteShell(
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
                channel: widget.saves.channel,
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
                        unawaited(openArtifactInBrowser(_webAddress)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
