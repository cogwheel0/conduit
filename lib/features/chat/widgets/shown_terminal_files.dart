import 'package:conduit_core/features/terminal/services/shown_terminal_file.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/structured_output.dart'
    show ShownTerminalFile, displayedTerminalFiles;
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
  ShownTerminalFile? _opening;

  /// The chips as last built. A streaming reply rebuilds far more often than
  /// its files change, and the same widget again costs nothing.
  Widget? _chips;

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

  void _setOpening(ShownTerminalFile? file) => setState(() {
    _opening = file;
    _chips = null;
  });

  Future<void> _open(ShownTerminalFile file) async {
    if (_opening != null) return;
    final service = ref.read(terminalServiceProvider);
    final scope = ref.read(terminalSessionScopeIdProvider);
    if (service == null) {
      return _say((l10n) => l10n.nativeChatPageFileNotOpened);
    }
    // Another account or chat meanwhile: the file is not theirs to show.
    bool current() =>
        mounted &&
        identical(ref.read(terminalServiceProvider), service) &&
        ref.read(terminalSessionScopeIdProvider) == scope;

    _setOpening(file);
    try {
      final server = await terminalOfShownFile(
        service,
        file,
        sessionScopeId: scope,
        modelId: _shown.model,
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
      _setOpening(null);
      await showTerminalFileDialog(
        context,
        title: file.name,
        path: file.path,
        preview: read,
        page: file.page,
        onDownload: () => _download(service, server, file.path, scope),
      );
    } catch (_) {
      if (current()) _say((l10n) => l10n.nativeChatPageFileNotOpened);
    } finally {
      if (mounted && _opening != null) _setOpening(null);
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
    return _chips ??= Padding(
      padding: const EdgeInsets.only(bottom: Spacing.md),
      child: Wrap(
        spacing: Spacing.sm,
        runSpacing: Spacing.sm,
        children: [
          for (final file in _files)
            _FileChip(
              key: ValueKey((file.serverId, file.path)),
              name: file.name,
              opening: identical(file, _opening),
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
