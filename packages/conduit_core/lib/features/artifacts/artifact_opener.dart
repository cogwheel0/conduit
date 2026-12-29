import 'package:riverpod/riverpod.dart';

import '../../l10n/core_strings_locale.dart' show coreStringsProvider;
import '../../providers/app_providers.dart';
import '../../services/worker_manager.dart';
import 'artifact_page.dart';
import 'made_artifact.dart';

/// Opens [artifact] for the account in use: its current version, whichever
/// answer it was tapped in. Asked for anew at each tap, and kept only as long
/// as it is shown. Throws [ArtifactRefusedException] alone. The page can save
/// with a [bridge], which leads to an `ArtifactSaving`.
typedef OpenArtifact = Future<ArtifactPage> Function(
  MadeArtifact artifact, {
  required bool dark,
  required String language,
  ArtifactBridge? bridge,
});

/// Who hears of an artifact that turned out to be gone as it was opened: the
/// list, once it was asked for.
final artifactGoneProvider = Provider<Set<void Function(String id)>>(
  (ref) => {},
);

final openArtifactProvider = Provider<OpenArtifact>(
  (ref) => (artifact, {required dark, required language, bridge}) async {
    final strings = ref.read(coreStringsProvider);
    final api = ref.read(apiServiceProvider);
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    if (api == null) {
      throw const ArtifactRefusedException(ArtifactRefusal.signedOut);
    }
    final ArtifactPage page;
    try {
      if (!isArtifactId(artifact.id)) {
        throw const ArtifactRefusedException(ArtifactRefusal.gone);
      }
      final view = await api.viewArtifact(artifact.id);
      final served = await api.getArtifactPage(view);
      page = await ref.read(workerManagerProvider).schedule(_artifactPage, (
        served: served,
        artifact: artifact,
        server: api.serverConfig.url,
        view: view,
        dark: dark,
        language: language,
        refusal: bridge == null
            ? strings.artifactNoChanges
            : strings.artifactNoTools,
        bridge: bridge,
        missingFiles: strings.artifactMissingFiles,
        left: strings.artifactLeft,
        restless: strings.artifactNotOpened,
        notSaved: strings.artifactSaveFailed,
      ), debugLabel: 'artifact_page');
    } on ArtifactRefusedException catch (refused) {
      if (refused.reason == ArtifactRefusal.gone &&
          identical(api, ref.read(apiServiceProvider))) {
        for (final hear in [...ref.read(artifactGoneProvider)]) {
          hear(artifact.id);
        }
      }
      rethrow;
    } catch (_) {
      // Not what it was: it could name the page's address.
      throw const ArtifactRefusedException(ArtifactRefusal.failed);
    }
    // Opened under one account, it is never shown under the next.
    if (!identical(api, ref.read(apiServiceProvider)) ||
        !identical(session, ref.read(openWebUiAuthSessionEpochProvider))) {
      throw const ArtifactRefusedException(ArtifactRefusal.signedOut);
    }
    return page;
  },
);

ArtifactPage _artifactPage(
  ({
    ({String html, List<String> policies}) served,
    MadeArtifact artifact,
    String server,
    ArtifactView view,
    bool dark,
    String language,
    String refusal,
    ArtifactBridge? bridge,
    String missingFiles,
    String left,
    String restless,
    String notSaved,
  })
  of,
) => artifactPage(
  of.served.html,
  id: of.artifact.id,
  title: of.artifact.title,
  server: Uri.parse(of.server),
  path: of.view.path,
  closed: of.view.closed,
  policies: of.served.policies,
  state: of.view.state,
  dark: of.dark,
  language: of.language,
  refusal: of.refusal,
  bridge: of.bridge,
  missingFiles: of.missingFiles,
  left: of.left,
  restless: of.restless,
  notSaved: of.notSaved,
);
