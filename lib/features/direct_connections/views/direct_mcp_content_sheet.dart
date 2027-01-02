import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/conduit_input_styles.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/adaptive_dropdown_field.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';
import '../../../shared/widgets/closes_for_chat.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/discard_changes.dart';
import '../../../shared/widgets/themed_sheets.dart';

import 'package:conduit_core/features/direct_connections/controllers/direct_mcp_content_load_session.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_content.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/src/hint_lines.dart';
import 'package:conduit/shared/widgets/platform_ui/src/label_over.dart';

class DirectMcpContentSheet extends ConsumerStatefulWidget {
  const DirectMcpContentSheet({super.key});

  static Future<String?> show(BuildContext context) =>
      ThemedSheets.showRoundedPage<String>(
        context: context,
        routeSettings: const ClosesForChat(),
        builder: (_) => const DirectMcpContentSheet(),
      );

  @override
  ConsumerState<DirectMcpContentSheet> createState() =>
      _DirectMcpContentSheetState();
}

class _DirectMcpContentSheetState extends ConsumerState<DirectMcpContentSheet>
    with HoldsOpen {
  final _searchController = TextEditingController();
  String? _serverId;
  String? _preview;
  String? _error;

  /// The prompt whose arguments are asked for. Its form is under what it asked for,
  /// the load and the preview, and there again as it was filled in after them.
  DirectMcpServer? _argumentServer;
  DirectMcpPromptSummary? _argumentPrompt;
  Map<String, String> _arguments = const {};

  /// Whether an argument of [_argumentPrompt] is filled in.
  bool _filledIn = false;
  bool _loading = false;
  final _loads = DirectMcpContentLoadSession();

  /// Closing would throw away words typed here, or what was asked for with them.
  @override
  bool get holdsOpen => _argumentPrompt != null && _filledIn;

  @override
  void dispose() {
    _loads.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _selectPrompt(DirectMcpServer server, DirectMcpPromptSummary prompt) {
    if (prompt.arguments.isEmpty) {
      unawaited(_loadPrompt(server, prompt, const {}));
      return;
    }
    _cancelLoad();
    setState(() {
      _argumentServer = server;
      _argumentPrompt = prompt;
      _arguments = const {};
      _filledIn = false;
      _error = null;
    });
  }

  Future<void> _loadPrompt(
    DirectMcpServer server,
    DirectMcpPromptSummary prompt,
    Map<String, String> arguments,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final loader = ref.read(directMcpPromptPreviewLoaderProvider);
    _beginLoad();
    final outcome = await _loads.loadPrompt(loader, server, prompt, arguments);
    _finishLoad(
      outcome,
      (preview) => formatDirectMcpPromptInsertion(
        heading: l10n.directMcpContentPromptHeading(
          server.name,
          prompt.displayName,
        ),
        preview: preview,
        roleLabel: (role) => switch (role) {
          'system' => l10n.directMcpContentRoleSystem,
          'assistant' => l10n.directMcpContentRoleAssistant,
          _ => l10n.directMcpContentRoleUser,
        },
      ),
    );
  }

  Future<void> _loadResource(
    DirectMcpServer server,
    DirectMcpResourceSummary resource,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final loader = ref.read(directMcpResourcePreviewLoaderProvider);
    _beginLoad();
    final outcome = await _loads.loadResource(loader, server, resource);
    _finishLoad(
      outcome,
      (preview) => formatDirectMcpResourceInsertion(
        heading: l10n.directMcpContentResourceHeading(
          server.name,
          resource.uri,
        ),
        preview: preview,
      ),
    );
  }

  void _beginLoad() {
    setState(() {
      _loading = true;
      _error = null;
    });
  }

  /// Shows [outcome] unless it was superseded: cancelling already reset the
  /// loading state, and a newer load owns it.
  void _finishLoad<T>(
    DirectMcpLoadOutcome<T> outcome,
    String Function(T value) format,
  ) {
    if (!mounted) return;
    switch (outcome) {
      case DirectMcpLoadSuperseded<T>():
        return;
      case DirectMcpLoaded<T>(:final value):
        final preview = format(value);
        setState(() {
          _loading = false;
          if (directMcpInsertionTooLarge(preview)) {
            _error = AppLocalizations.of(context)!.directMcpContentTooLarge;
          } else {
            _preview = preview;
          }
        });
      case DirectMcpLoadFailed<T>(:final error):
        setState(() {
          _loading = false;
          _error = _messageFor(error);
        });
        if (error case DirectProviderException(
          reason: DirectProviderFailureReason.changed,
        )) {
          if (_argumentServer case final server?) _readAgain(server);
        }
    }
  }

  void _readAgain(DirectMcpServer server) =>
      ref.invalidate(directMcpContentInventoryProvider(server.id));

  /// Has the form ask for the arguments its prompt has by [now]: its server takes no
  /// other. A prompt that is gone takes its form along.
  void _takePromptOf(AsyncValue<DirectMcpContentInventory> now) {
    final prompt = _argumentPrompt;
    if (prompt == null || now.isLoading) return;
    if (now.hasError) {
      final failed = AppLocalizations.of(context)!.directMcpContentLoadFailed;
      return setState(() => _error = failed);
    }
    final current = now.requireValue.prompts
        .where((other) => other.name == prompt.name)
        .firstOrNull;
    if (current?.inventoryIdentity == prompt.inventoryIdentity) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _argumentPrompt = current;
      if (current == null) _argumentServer = null;
      _error = current == null
          ? l10n.directMcpContentChanged
          : l10n.directMcpContentPromptRenewed;
    });
  }

  void _cancelLoad() {
    _loads.cancel();
    setState(() {
      _loading = false;
      _error = null;
    });
  }

  String _messageFor(Object error) {
    final l10n = AppLocalizations.of(context)!;
    final reason = error is DirectProviderException ? error.reason : null;
    return switch (reason) {
      DirectProviderFailureReason.changed => l10n.directMcpContentChanged,
      DirectProviderFailureReason.unsupported =>
        l10n.directMcpContentUnsupported,
      DirectProviderFailureReason.tooLarge => l10n.directMcpContentTooLarge,
      null => l10n.directMcpContentRequestFailed,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final searchLines = HintLines(
      context,
      hint: l10n.directMcpContentSearch,
      maxLines: 1,
    );
    final serversAsync = ref.watch(directMcpServersProvider);
    if (_argumentServer case final server?) {
      ref.listen(
        directMcpContentInventoryProvider(server.id),
        (_, now) => _takePromptOf(now),
      );
    }
    final sheet = Material(
      color: theme.surfaceBackground,
      child: SafeArea(
        child: serversAsync.when(
          loading: () => const Center(child: AdaptiveProgressIndicator()),
          error: (_, _) => _buildMessage(l10n.directMcpContentLoadFailed),
          data: (allServers) {
            final servers = allServers
                .where((server) => server.enabled)
                .toList();
            if (servers.isEmpty) {
              return _buildMessage(l10n.directMcpContentEmpty);
            }
            final selected = servers.firstWhere(
              (server) => server.id == _serverId,
              orElse: () => servers.first,
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(selected),
                if (_error != null && !_loading) _buildError(_error!),
                if (_preview != null)
                  Expanded(child: _buildPreview())
                else if (_loading)
                  Expanded(child: _buildLoading())
                else if (_argumentPrompt != null)
                  Expanded(child: _buildArguments())
                else ...[
                  if (servers.length > 1)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        Spacing.lg,
                        Spacing.md,
                        Spacing.lg,
                        0,
                      ),
                      child: AdaptiveDropdownField<String>(
                        value: selected.id,
                        nativeTitle: l10n.directMcpContentServer,
                        cancelLabel: l10n.cancel,
                        decoration: context.conduitInputStyles
                            .standard()
                            .copyWith(labelText: l10n.directMcpContentServer),
                        options: [
                          for (final server in servers)
                            AdaptiveDropdownOption(
                              value: server.id,
                              label: server.name,
                            ),
                        ],
                        onChanged: (serverId) => setState(() {
                          _serverId = serverId;
                          _error = null;
                        }),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      Spacing.lg,
                      Spacing.md,
                      Spacing.lg,
                      Spacing.sm,
                    ),
                    child: Semantics(
                      textField: true,
                      label: l10n.directMcpContentSearch,
                      child: TextField(
                        magnifierConfiguration:
                            nativeIosTextMagnifierConfiguration,
                        key: const Key('direct-mcp-content-search'),
                        controller: _searchController,
                        onChanged: (_) => setState(() {}),
                        maxLines: searchLines.maxLines,
                        minLines: searchLines.minLines,
                        keyboardType: searchLines.keyboardType,
                        inputFormatters: searchLines.inputFormatters,
                        decoration: context.conduitInputStyles
                            .standard(hint: l10n.directMcpContentSearch)
                            .copyWith(
                              prefixIcon: const Icon(Icons.search),
                              maintainHintSize: searchLines.maintainHintSize,
                            ),
                      ),
                    ),
                  ),
                  Expanded(child: _buildInventory(selected)),
                ],
              ],
            );
          },
        ),
      ),
    );
    return DiscardChangesScope(
      dirty: holdsOpen,
      child: SheetDismissGuard(guarded: holdsOpen, child: sheet),
    );
  }

  Widget _buildHeader(DirectMcpServer selected) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.sm,
        Spacing.sm,
        Spacing.sm,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(l10n.directMcpContentTitle, style: theme.headingSmall),
          ),
          if (_preview == null && !_loading)
            ConduitAdaptiveAppBarIconButton(
              key: const Key('direct-mcp-content-refresh'),
              semanticLabel: l10n.directMcpContentRefresh,
              onPressed: () {
                _readAgain(_argumentServer ?? selected);
                setState(() => _error = null);
              },
              icon: Icons.refresh,
            ),
          SheetCloseButton(
            tooltip: l10n.close,
            onPressed: () => Navigator.of(context).maybePop(),
          ),
        ],
      ),
    );
  }

  Widget _buildInventory(DirectMcpServer server) {
    final l10n = AppLocalizations.of(context)!;
    final inventory = ref.watch(directMcpContentInventoryProvider(server.id));
    return inventory.when(
      loading: () => const Center(child: AdaptiveProgressIndicator()),
      error: (_, _) => _buildMessage(
        l10n.directMcpContentLoadFailed,
        action: ConduitButton(
          text: l10n.retry,
          onPressed: () =>
              ref.invalidate(directMcpContentInventoryProvider(server.id)),
        ),
      ),
      data: (content) {
        final query = _searchController.text.trim();
        final prompts = filterDirectMcpPrompts(content.prompts, query);
        final resources = filterDirectMcpResources(content.resources, query);
        if (prompts.isEmpty && resources.isEmpty) {
          return _buildMessage(
            query.isEmpty
                ? l10n.directMcpContentEmpty
                : l10n.directMcpContentNoMatches,
          );
        }
        return ListView(
          padding: const EdgeInsets.fromLTRB(
            Spacing.lg,
            Spacing.sm,
            Spacing.lg,
            Spacing.lg,
          ),
          children: [
            if (prompts.isNotEmpty) ...[
              _sectionLabel(l10n.directMcpContentPrompts),
              for (final prompt in prompts)
                ListTile(
                  key: ValueKey('direct-mcp-prompt-${prompt.name}'),
                  title: Text(prompt.displayName),
                  subtitle: prompt.description.isEmpty
                      ? null
                      : Text(prompt.description),
                  leading: const Icon(Icons.chat_bubble_outline),
                  onTap: () => _selectPrompt(server, prompt),
                ),
            ],
            if (resources.isNotEmpty) ...[
              const SizedBox(height: Spacing.md),
              _sectionLabel(l10n.directMcpContentResources),
              for (final resource in resources)
                ListTile(
                  key: ValueKey('direct-mcp-resource-${resource.uri}'),
                  title: Text(resource.displayName),
                  subtitle: Text(
                    resource.description.isEmpty
                        ? resource.uri
                        : '${resource.description}\n${resource.uri}',
                  ),
                  leading: const Icon(Icons.description_outlined),
                  onTap: () => _loadResource(server, resource),
                ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildLoading() {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      liveRegion: true,
      label: l10n.directMcpContentLoading,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const AdaptiveProgressIndicator(),
            const SizedBox(height: Spacing.md),
            Text(l10n.directMcpContentLoading),
            const SizedBox(height: Spacing.md),
            ConduitButton(
              key: const Key('direct-mcp-content-cancel'),
              text: l10n.cancel,
              isSecondary: true,
              onPressed: _cancelLoad,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildArguments() {
    final server = _argumentServer!;
    final prompt = _argumentPrompt!;
    return _DirectMcpPromptArgumentsForm(
      prompt: prompt,
      filledIn: _arguments,
      onFilledIn: (filledIn) => setState(() => _filledIn = filledIn),
      onCancel: () => setState(() {
        _argumentServer = null;
        _argumentPrompt = null;
        _error = null;
      }),
      onSubmit: (arguments) {
        _arguments = arguments;
        unawaited(_loadPrompt(server, prompt, arguments));
      },
    );
  }

  Widget _buildPreview() {
    final l10n = AppLocalizations.of(context)!;
    final preview = _preview!;
    return Padding(
      padding: const EdgeInsets.all(Spacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.directMcpContentPreviewTitle,
            style: context.conduitTheme.headingSmall,
          ),
          const SizedBox(height: Spacing.sm),
          Expanded(
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border.all(color: context.conduitTheme.dividerColor),
                borderRadius: BorderRadius.circular(AppBorderRadius.medium),
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(Spacing.md),
                child: SelectableText(
                  preview,
                  magnifierConfiguration: nativeIosTextMagnifierConfiguration,
                  contextMenuBuilder: AdaptiveTextSelectionMenu.editableText,
                ),
              ),
            ),
          ),
          const SizedBox(height: Spacing.sm),
          Semantics(
            liveRegion: true,
            label: l10n.charCount(preview.length),
            child: Text(
              l10n.charCount(preview.length),
              textAlign: TextAlign.end,
              style: context.conduitTheme.bodySmall?.copyWith(
                color: context.conduitTheme.textSecondary,
              ),
            ),
          ),
          const SizedBox(height: Spacing.sm),
          ConduitButtonRow.equal(
            children: [
              ConduitButton(
                text: l10n.back,
                isSecondary: true,
                onPressed: () => setState(() {
                  _preview = null;
                  _error = null;
                }),
              ),
              ConduitButton(
                key: const Key('direct-mcp-content-insert'),
                text: l10n.directMcpContentInsert,
                onPressed: () => Navigator.of(context).pop(preview),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMessage(String message, {Widget? action}) => Center(
    child: Padding(
      padding: const EdgeInsets.all(Spacing.lg),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(message, textAlign: TextAlign.center),
          if (action != null) ...[const SizedBox(height: Spacing.md), action],
        ],
      ),
    ),
  );

  Widget _buildError(String message) => Semantics(
    liveRegion: true,
    child: Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.lg,
        vertical: Spacing.sm,
      ),
      child: Text(
        message,
        textAlign: TextAlign.center,
        style: TextStyle(color: context.conduitTheme.error),
      ),
    ),
  );

  Widget _sectionLabel(String label) => Semantics(
    header: true,
    child: Text(label, style: context.conduitTheme.label),
  );
}

class _DirectMcpPromptArgumentsForm extends StatefulWidget {
  const _DirectMcpPromptArgumentsForm({
    required this.prompt,
    required this.filledIn,
    required this.onFilledIn,
    required this.onCancel,
    required this.onSubmit,
  });

  final DirectMcpPromptSummary prompt;

  /// What it opens with, by the argument's name.
  final Map<String, String> filledIn;

  /// Whether there is something in the form now.
  final ValueChanged<bool> onFilledIn;
  final VoidCallback onCancel;
  final ValueChanged<Map<String, String>> onSubmit;

  @override
  State<_DirectMcpPromptArgumentsForm> createState() =>
      _DirectMcpPromptArgumentsFormState();
}

class _DirectMcpPromptArgumentsFormState
    extends State<_DirectMcpPromptArgumentsForm>
    with HoldsOpen {
  final _formKey = GlobalKey<FormState>();
  final _controllers = <String, TextEditingController>{};

  /// Of each argument the prompt has now.
  Map<String, TextEditingController> get _fields => {
    for (final DirectMcpPromptArgument(:name) in widget.prompt.arguments)
      name: _controllers[name] ??= TextEditingController(
        text: widget.filledIn[name],
      ),
  };

  @override
  bool get holdsOpen =>
      _fields.values.any((controller) => controller.text.isNotEmpty);

  @override
  void didUpdateWidget(_DirectMcpPromptArgumentsForm old) {
    super.didUpdateWidget(old);
    if (identical(old.prompt, widget.prompt)) return;
    // An argument that is gone takes its words along.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onFilledIn(holdsOpen);
    });
  }

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Widget _field(
    DirectMcpPromptArgument argument,
    TextEditingController? controller,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final lines = HintLines(context, hint: argument.description, maxLines: 1);
    return Padding(
      padding: const EdgeInsets.only(bottom: Spacing.md),
      child: LabelOver(
        label: argument.required ? '${argument.label} *' : argument.label,
        builder: (label) => TextFormField(
          magnifierConfiguration: nativeIosTextMagnifierConfiguration,
          key: ValueKey('direct-mcp-argument-${argument.name}'),
          controller: controller,
          onChanged: (_) => widget.onFilledIn(holdsOpen),
          maxLines: lines.maxLines,
          minLines: lines.minLines,
          keyboardType: lines.keyboardType,
          inputFormatters: lines.inputFormatters,
          decoration: context.conduitInputStyles
              .standard(
                hint: argument.description.isEmpty
                    ? null
                    : argument.description,
              )
              .copyWith(
                labelText: label,
                maintainHintSize: lines.maintainHintSize,
              ),
          validator: (value) {
            if (argument.required && (value == null || value.trim().isEmpty)) {
              return l10n.requiredFieldHelper;
            }
            if (directMcpArgumentValueTooLarge(value ?? '')) {
              return l10n.directMcpContentTooLarge;
            }
            return null;
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final fields = _fields;
    return Padding(
      padding: const EdgeInsets.all(Spacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.prompt.displayName,
            style: context.conduitTheme.headingSmall,
          ),
          const SizedBox(height: Spacing.md),
          Expanded(
            child: Form(
              key: _formKey,
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    for (final argument in widget.prompt.arguments)
                      _field(argument, fields[argument.name]),
                  ],
                ),
              ),
            ),
          ),
          ConduitButtonRow.equal(
            children: [
              ConduitButton(
                text: l10n.cancel,
                isSecondary: true,
                onPressed: widget.onCancel,
              ),
              ConduitButton(
                text: l10n.continueAction,
                onPressed: () {
                  if (!_formKey.currentState!.validate()) return;
                  widget.onSubmit({
                    for (final entry in _fields.entries)
                      if (entry.value.text.isNotEmpty)
                        entry.key: entry.value.text,
                  });
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}
