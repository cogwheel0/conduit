import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit_core/features/artifacts/made_item.dart';
import 'package:conduit_core/features/artifacts/made_item_opening.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/structured_output.dart' show madeItems;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';
import '../../notes/utils/note_from_chat.dart';
import 'answer_chip.dart';
import 'artifact_page_view.dart' show openArtifactInBrowser;

/// The notes and canvases a reply made or changed with Open WebUI's tools,
/// each its title alone. A note opens in the app's Notes, a canvas in the
/// browser.
class MadeItems extends ConsumerStatefulWidget {
  const MadeItems({
    super.key,
    required this.message,
    required this.versionIndex,
  });

  final ChatMessage message;

  /// The version on screen, or a negative index for the message itself.
  final int versionIndex;

  @override
  ConsumerState<MadeItems> createState() => _MadeItemsState();
}

class _MadeItemsState extends ConsumerState<MadeItems> {
  List<dynamic>? _output;
  List<MadeItem> _items = const [];

  @override
  void initState() {
    super.initState();
    _read();
  }

  @override
  void didUpdateWidget(MadeItems oldWidget) {
    super.didUpdateWidget(oldWidget);
    _read();
  }

  void _read() {
    final index = widget.versionIndex;
    final message = widget.message;
    final output = index < 0 || index >= message.versions.length
        ? message.output
        : message.versions[index].output;
    if (identical(output, _output)) return;
    _output = output;
    _items = madeItems(output);
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final opening = ref.watch(madeItemOpeningProvider);
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.md),
      child: Wrap(
        spacing: Spacing.sm,
        runSpacing: Spacing.sm,
        children: [
          for (final item in _items)
            AnswerChip(
              key: ValueKey((item.kind, item.id)),
              name: item.title.isEmpty ? l10n.untitled : item.title,
              kind: switch (item.kind) {
                MadeItemKind.note => l10n.folderProjectKindNote,
                MadeItemKind.canvas => l10n.madeItemCanvas,
              },
              icon: switch (item.kind) {
                MadeItemKind.note =>
                  Platform.isIOS
                      ? CupertinoIcons.doc_text
                      : Icons.sticky_note_2_outlined,
                MadeItemKind.canvas =>
                  Platform.isIOS
                      ? CupertinoIcons.scribble
                      : Icons.draw_outlined,
              },
              onTap: opening.opens(item.kind)
                  ? () => _open(item, opening)
                  : null,
            ),
        ],
      ),
    );
  }

  Future<void> _openCanvas(Uri address) async {
    final opened = await openArtifactInBrowser(address);
    if (opened || !mounted) return;
    AdaptiveSnackBar.show(
      context,
      message: AppLocalizations.of(context)!.artifactNotOpened,
      type: AdaptiveSnackBarType.error,
    );
  }

  void _open(MadeItem item, MadeItemOpening opening) {
    switch (item.kind) {
      case MadeItemKind.note:
        openNoteFromChat(item.id);
      case MadeItemKind.canvas:
        unawaited(_openCanvas(opening.canvasAddress(item.id)!));
    }
  }
}
