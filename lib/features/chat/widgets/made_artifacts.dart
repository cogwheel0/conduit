import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/structured_output.dart'
    show madeArtifacts;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';
import '../../artifacts/services/artifact_page_opener.dart';
import 'answer_chip.dart';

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
  }

  /// The artifact [opening] is for, when it is one shown here.
  MadeArtifact? _openingHere(ArtifactOpening? opening) =>
      identical(opening?.place, this) && _artifacts.contains(opening?.artifact)
      ? opening?.artifact
      : null;

  Future<void> _open(MadeArtifact artifact) async {
    if (_openingHere(ref.read(artifactOpeningProvider)) == artifact) return;
    await openArtifactPage(
      this,
      ref,
      artifact,
      shows: () => _artifacts.contains(artifact),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_artifacts.isEmpty) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final opening = _openingHere(ref.watch(artifactOpeningProvider));
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.md),
      child: Wrap(
        spacing: Spacing.sm,
        runSpacing: Spacing.sm,
        children: [
          for (final artifact in _artifacts)
            AnswerChip(
              key: ValueKey(artifact.id),
              name: artifactName(artifact.title, l10n),
              icon: UiUtils.platformIcon(
                ios: CupertinoIcons.macwindow,
                android: Icons.web_asset_rounded,
              ),
              opening: artifact == opening,
              onTap: () => _open(artifact),
            ),
        ],
      ),
    );
  }
}
