import 'package:conduit_core/features/terminal/services/shown_terminal_file.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/structured_output.dart'
    show ShownTerminalFile, displayedTerminalFiles;
import 'package:conduit_core/utils/utf16_sanitizer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/file_type_utils.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../terminal/controllers/terminal_controller_gateways.dart';
import '../../terminal/models/terminal_models.dart';
import '../../terminal/providers/terminal_providers.dart';
import '../../terminal/widgets/terminal_files_section.dart';

/// Where a chip is: the answer, its version and its model, and the file it
/// names. A terminal made per model has another file at the same path.
typedef _Chip = ({
  String answer,
  int version,
  String? model,
  String server,
  String path,
});

/// One tap on a chip. Another tap is another opening, also on the same chip,
/// and one from a reply that has gone is nobody's.
final class _Opening {
  const _Opening(this.reply, this.chip);

  final State reply;
  final _Chip chip;
}

/// The one file being opened from the chat's replies. A later tap, in any
/// reply, takes its place, and the read it replaces shows nothing.
final _openingProvider = NotifierProvider.autoDispose<_OpeningFile, _Opening?>(
  _OpeningFile.new,
);

class _OpeningFile extends Notifier<_Opening?> {
  @override
  _Opening? build() => null;

  bool holds(_Opening opening) => ref.mounted && identical(state, opening);

  void begin(_Opening opening) => state = opening;

  void end(_Opening opening) {
    if (holds(opening)) state = null;
  }
}

/// The files a reply shows from a terminal, each its name alone: a picture
/// too, as nothing is loaded before a tap.
///
/// A tap reads the file from the terminal it names, which need not be the
/// selected one, and leaves the selection as it is.
class ShownTerminalFiles extends ConsumerStatefulWidget {
  const ShownTerminalFiles({
    super.key,
    required this.message,
    required this.versionIndex,
  });

  final ChatMessage message;

  /// The version on screen, or a negative index for the message itself.
  final int versionIndex;

  @override
  ConsumerState<ShownTerminalFiles> createState() => _ShownTerminalFilesState();
}

class _ShownTerminalFilesState extends ConsumerState<ShownTerminalFiles> {
  List<dynamic>? _output;
  List<ShownTerminalFile> _files = const [];

  /// The chips as last built. A streaming reply rebuilds far more often than
  /// its files change, and the same widget again costs nothing.
  Widget? _chips;
  _Chip? _chipsOpening;

  ({List<dynamic>? output, String? model}) get _shown {
    final index = widget.versionIndex;
    final message = widget.message;
    if (index < 0 || index >= message.versions.length) {
      return (output: message.output, model: message.model);
    }
    final version = message.versions[index];
    return (output: version.output, model: version.model);
  }

  @override
  void initState() {
    super.initState();
    _readFiles();
  }

  @override
  void didUpdateWidget(ShownTerminalFiles oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(_shown.output, _output)) _readFiles();
  }

  void _readFiles() {
    _output = _shown.output;
    _files = displayedTerminalFiles(_output);
    _chips = null;
  }

  _Chip _chipOf(ShownTerminalFile file) => (
    answer: widget.message.id,
    version: widget.versionIndex,
    model: _shown.model,
    server: file.serverId,
    path: file.path,
  );

  /// The chip [opening] is for, when it is one shown here.
  _Chip? _openingHere(_Opening? opening) =>
      identical(opening?.reply, this) &&
          opening?.chip.answer == widget.message.id &&
          opening?.chip.version == widget.versionIndex &&
          opening?.chip.model == _shown.model
      ? opening?.chip
      : null;

  Future<void> _open(ShownTerminalFile file) async {
    final chip = _chipOf(file);
    if (_openingHere(ref.read(_openingProvider)) == chip) return;
    final opening = _Opening(this, chip);
    final openings = ref.read(_openingProvider.notifier);
    final service = ref.read(terminalServiceProvider);
    final scope = ref.read(terminalSessionScopeIdProvider);
    openings.begin(opening);
    // Not over a file tapped later, another answer in this one's place, or
    // another account's or chat's page.
    bool current() =>
        mounted &&
        openings.holds(opening) &&
        _files.map(_chipOf).contains(chip) &&
        identical(ref.read(terminalServiceProvider), service) &&
        ref.read(terminalSessionScopeIdProvider) == scope;

    try {
      if (service == null) {
        return _say((l10n) => l10n.nativeChatPageFileNotOpened);
      }
      final server = await terminalOfShownFile(
        service,
        file,
        sessionScopeId: scope,
        modelId: chip.model,
      );
      if (!current()) return;
      if (server == null) {
        return _say((l10n) => l10n.nativeChatPageFileNotOpened);
      }
      final read = await service.readFile(
        server,
        file.path,
        sessionScopeId: scope,
      );
      if (!current() || !mounted) return;
      // The answer may have named another page while this was read.
      file = _files.firstWhere((file) => _chipOf(file) == chip);
      openings.end(opening);
      await showTerminalFileDialog(
        context,
        title: file.name,
        path: file.path,
        preview: read,
        page: file.page,
        // The file previewed: the session's folder may be another by then.
        onDownload: () =>
            _download(service, server, read.path ?? file.path, scope),
      );
    } catch (_) {
      if (current()) _say((l10n) => l10n.nativeChatPageFileNotOpened);
    } finally {
      openings.end(opening);
    }
  }

  Future<void> _download(
    TerminalService service,
    TerminalServerInfo server,
    String path,
    String scope,
  ) async {
    try {
      final file = await service.downloadFile(
        server,
        path,
        sessionScopeId: scope,
      );
      if (!mounted || !identical(ref.read(terminalServiceProvider), service)) {
        return;
      }
      await const DefaultTerminalBrowserPlatformGateway().saveDownload(file);
    } catch (_) {
      _say((l10n) => l10n.terminalDownloadFailed);
    }
  }

  void _say(String Function(AppLocalizations l10n) words) {
    if (!mounted) return;
    AdaptiveSnackBar.show(
      context,
      message: words(AppLocalizations.of(context)!),
      type: AdaptiveSnackBarType.error,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_files.isEmpty) return const SizedBox.shrink();
    final opening = ref.watch(_openingProvider.select(_openingHere));
    if (opening != _chipsOpening) {
      _chipsOpening = opening;
      _chips = null;
    }
    return _chips ??= Padding(
      padding: const EdgeInsets.only(bottom: Spacing.md),
      child: Wrap(
        spacing: Spacing.sm,
        runSpacing: Spacing.sm,
        children: [
          for (final file in _files)
            _FileChip(
              key: ValueKey((file.serverId, file.path)),
              name: sanitizeUtf16(file.name),
              opening: _chipOf(file) == opening,
              onTap: () => _open(file),
            ),
        ],
      ),
    );
  }
}

class _FileChip extends StatelessWidget {
  const _FileChip({
    super.key,
    required this.name,
    required this.opening,
    required this.onTap,
  });

  final String name;
  final bool opening;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return Semantics(
      button: true,
      label: name,
      excludeSemantics: true,
      onTap: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(
            maxWidth: 300,
            minHeight: TouchTarget.minimum,
          ),
          padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
          decoration: BoxDecoration(
            color: theme.cardBackground,
            borderRadius: BorderRadius.circular(AppBorderRadius.md),
            border: Border.all(
              color: theme.textPrimary.withValues(alpha: 0.12),
              width: BorderWidth.regular,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (opening)
                const SizedBox.square(
                  dimension: IconSize.md,
                  child: AdaptiveProgressIndicator(),
                )
              else
                Icon(
                  FileTypeUtils.iconForExtension(
                    FileTypeUtils.extensionFromName(name),
                  ),
                  size: IconSize.md,
                  color: theme.iconSecondary,
                ),
              const SizedBox(width: Spacing.sm),
              Flexible(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.labelStyle.copyWith(
                    color: theme.textPrimary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
