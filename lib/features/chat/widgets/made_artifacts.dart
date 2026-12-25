import 'package:conduit_core/features/artifacts/artifact_opener.dart';
import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/structured_output.dart'
    show madeArtifacts;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';
import '../../hermes/services/hermes_dashboard_webview_policy.dart';
import 'answer_chip.dart';
import 'artifact_page_view.dart';

/// The pages a reply made with Open WebUI's `manage_artifact`, each its title
/// alone. A tap asks the server for the page, anew each time.
class MadeArtifacts extends ConsumerStatefulWidget {
  const MadeArtifacts({
    super.key,
    required this.message,
    required this.versionIndex,
  });

  final ChatMessage message;

  /// The version on screen, or a negative index for the message itself.
  final int versionIndex;

  @override
  ConsumerState<MadeArtifacts> createState() => _MadeArtifactsState();
}

class _MadeArtifactsState extends ConsumerState<MadeArtifacts> {
  List<dynamic>? _output;
  List<MadeArtifact> _artifacts = const [];

  /// The artifact being opened: a later tap takes its place.
  MadeArtifact? _opening;

  List<dynamic>? get _shownOutput {
    final index = widget.versionIndex;
    final message = widget.message;
    return index < 0 || index >= message.versions.length
        ? message.output
        : message.versions[index].output;
  }

  @override
  void initState() {
    super.initState();
    _read();
  }

  @override
  void didUpdateWidget(MadeArtifacts oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(_shownOutput, _output)) _read();
  }

  void _read() {
    _output = _shownOutput;
    _artifacts = madeArtifacts(_output);
    if (!_artifacts.contains(_opening)) _opening = null;
  }

  Future<void> _open(MadeArtifact artifact) async {
    if (_opening == artifact) return;
    final l10n = AppLocalizations.of(context)!;
    final api = ref.read(apiServiceProvider);
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    setState(() => _opening = artifact);
    // Not over a page tapped later, another chat or another account.
    bool current() =>
        mounted &&
        identical(_opening, artifact) &&
        (ModalRoute.of(context)?.isCurrent ?? true) &&
        identical(ref.read(apiServiceProvider), api) &&
        identical(ref.read(openWebUiAuthSessionEpochProvider), session);
    final elsewhere = api == null
        ? null
        : artifactWebAddress(Uri.parse(api.serverConfig.url), artifact.id);
    try {
      if (!await HermesDashboardWebViewPolicy.documentStartScriptsSupported()) {
        if (current()) _say(l10n.artifactWebViewTooOld, elsewhere);
        return;
      }
      if (!current() || !mounted) return;
      final page = await ref.read(openArtifactProvider)(
        artifact,
        dark: context.conduitTheme.isDark,
        language: Localizations.localeOf(context).toLanguageTag(),
      );
      if (!current() || !mounted) return;
      showArtifactPage(
        context,
        title: _nameOf(artifact, l10n),
        page: page,
        api: api,
        session: session,
      );
    } on ArtifactRefusedException catch (refused) {
      if (!current()) return;
      switch (refused.reason) {
        case ArtifactRefusal.offline:
          _say(l10n.artifactOffline);
        case ArtifactRefusal.signedOut:
          _say(l10n.artifactSignedOut);
        case ArtifactRefusal.notAllowed:
          _say(l10n.artifactNotAllowed);
        case ArtifactRefusal.gone:
          _say(l10n.artifactGone);
        case ArtifactRefusal.tooLarge:
          _say(l10n.artifactTooLarge, elsewhere);
        case ArtifactRefusal.failed:
          _say(l10n.artifactNotOpened);
      }
    } finally {
      if (mounted && identical(_opening, artifact)) {
        setState(() => _opening = null);
      }
    }
  }

  void _say(String words, [Uri? elsewhere]) => AdaptiveSnackBar.show(
    context,
    message: words,
    type: AdaptiveSnackBarType.error,
    action: elsewhere == null
        ? null
        : AppLocalizations.of(context)!.terminalOpenInBrowserAction,
    onActionPressed: elsewhere == null
        ? null
        : () => openArtifactInBrowser(elsewhere),
  );

  @override
  Widget build(BuildContext context) {
    if (_artifacts.isEmpty) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.md),
      child: Wrap(
        spacing: Spacing.sm,
        runSpacing: Spacing.sm,
        children: [
          for (final artifact in _artifacts)
            AnswerChip(
              key: ValueKey(artifact.id),
              name: _nameOf(artifact, l10n),
              icon: UiUtils.platformIcon(
                ios: CupertinoIcons.macwindow,
                android: Icons.web_asset_rounded,
              ),
              opening: artifact == _opening,
              onTap: () => _open(artifact),
            ),
        ],
      ),
    );
  }
}

String _nameOf(MadeArtifact artifact, AppLocalizations l10n) =>
    artifact.title.isEmpty ? l10n.artifactUntitled : artifact.title;
