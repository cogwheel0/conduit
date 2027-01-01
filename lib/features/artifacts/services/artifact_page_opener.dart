import 'package:conduit_core/features/artifacts/artifact_opener.dart';
import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../chat/widgets/artifact_page_view.dart';
import '../../hermes/services/hermes_dashboard_webview_policy.dart';

/// One tap on an artifact, in [place]: a reply, or the list. Another tap is
/// another opening, also on the same artifact.
final class ArtifactOpening {
  const ArtifactOpening(this.place, this.artifact);

  final State place;
  final MadeArtifact artifact;
}

/// The one page being opened. A later tap, in any place, takes its place, and
/// the page it replaces doesn't open.
final artifactOpeningProvider =
    NotifierProvider.autoDispose<ArtifactOpenings, ArtifactOpening?>(
      ArtifactOpenings.new,
    );

class ArtifactOpenings extends Notifier<ArtifactOpening?> {
  @override
  ArtifactOpening? build() => null;

  bool holds(ArtifactOpening opening) =>
      ref.mounted && identical(state, opening);

  void begin(ArtifactOpening opening) => state = opening;

  void end(ArtifactOpening opening) {
    if (holds(opening)) state = null;
  }
}

String artifactName(String title, AppLocalizations l10n) =>
    title.isEmpty ? l10n.artifactUntitled : title;

/// Opens [artifact], which was tapped in [place], while that still [shows] it.
/// [place] watches [artifactOpeningProvider].
Future<void> openArtifactPage(
  State place,
  WidgetRef ref,
  MadeArtifact artifact, {
  required bool Function() shows,
}) async {
  final context = place.context;
  final opening = ArtifactOpening(place, artifact);
  final openings = ref.read(artifactOpeningProvider.notifier);
  final l10n = AppLocalizations.of(context)!;
  final api = ref.read(apiServiceProvider);
  final session = ref.read(openWebUiAuthSessionEpochProvider);
  openings.begin(opening);
  // Not over a page tapped later, another chat or another account.
  bool current() =>
      place.mounted &&
      openings.holds(opening) &&
      shows() &&
      (ModalRoute.of(context)?.isCurrent ?? true) &&
      identical(ref.read(apiServiceProvider), api) &&
      identical(ref.read(openWebUiAuthSessionEpochProvider), session);
  final elsewhere = api == null
      ? null
      : artifactWebAddress(Uri.parse(api.serverConfig.url), artifact.id);
  void say(String words, [Uri? elsewhere]) => AdaptiveSnackBar.show(
    context,
    message: words,
    type: AdaptiveSnackBarType.error,
    action: elsewhere == null ? null : l10n.terminalOpenInBrowserAction,
    onActionPressed: elsewhere == null
        ? null
        : () => openArtifactInBrowser(elsewhere),
  );
  try {
    if (!await HermesDashboardWebViewPolicy.documentStartScriptsSupported()) {
      if (current()) say(l10n.artifactWebViewTooOld, elsewhere);
      return;
    }
    if (!current() || !context.mounted) return;
    final saves = ArtifactSaves();
    final page = await ref.read(openArtifactProvider)(
      artifact,
      dark: context.conduitTheme.isDark,
      language: Localizations.localeOf(context).toLanguageTag(),
      bridge: saves.bridge,
    );
    if (!current() || !context.mounted) return;
    showArtifactPage(
      context,
      title: artifactName(artifact.title, l10n),
      page: page,
      saves: saves,
      account: api!.serverConfig.id,
      session: session,
    );
  } on ArtifactRefusedException catch (refused) {
    if (!current()) return;
    switch (refused.reason) {
      case ArtifactRefusal.offline:
        say(l10n.artifactOffline);
      case ArtifactRefusal.signedOut:
        say(l10n.artifactSignedOut);
      case ArtifactRefusal.notAllowed:
        say(l10n.artifactNotAllowed);
      case ArtifactRefusal.gone:
        say(l10n.artifactGone);
      case ArtifactRefusal.tooLarge:
        say(l10n.artifactTooLarge, elsewhere);
      case ArtifactRefusal.failed:
        say(l10n.artifactNotOpened);
    }
  } finally {
    openings.end(opening);
  }
}
