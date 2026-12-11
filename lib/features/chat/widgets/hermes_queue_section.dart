part of 'chat_draft_queue_sheet.dart';

/// The row for a Hermes chat's messages queued on its Desktop Gateway.
Widget _hermesQueueRow(
  BuildContext context,
  String storedId,
  List<HermesQueuedTurn> turns,
) => _queueRow(
  context,
  title: AppLocalizations.of(context)!.queuedDraftsCount(turns.length),
  detail: turns.first.text.replaceAll(RegExp(r'\s+'), ' '),
  onTap: () => showHermesQueueSheet(context, storedId),
);

Future<void> showHermesQueueSheet(BuildContext context, String storedId) {
  return ThemedSheets.showCustom<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => HermesQueueSheet(storedId: storedId),
  );
}

/// The messages a Hermes Desktop Gateway queued behind the running turn,
/// as it lists them, with Edit where the gateway takes new words and
/// Delete. There is no Send Now, Undo or files: the gateway has no "run
/// this now", a cancelled message cannot be put back, and these messages
/// carry text only.
class HermesQueueSheet extends ConsumerStatefulWidget {
  const HermesQueueSheet({super.key, required this.storedId});

  /// The Hermes session whose queue this is.
  final String storedId;

  @override
  ConsumerState<HermesQueueSheet> createState() => _HermesQueueSheetState();
}

class _HermesQueueSheetState extends ConsumerState<HermesQueueSheet> {
  final TextEditingController _editController = TextEditingController();

  /// The message being edited, as it was listed when Edit was tapped: kept
  /// on screen if it leaves the list meanwhile, so the words are not lost.
  HermesQueuedTurn? _editing;

  /// The id the last save of [_editing] went out under, once Hermes did not
  /// answer it: saving again under it is applied once.
  String? _editId;
  String? _editWords;
  bool _saving = false;
  final Set<String> _removing = {};

  /// The connection the sheet opened on: another one closes it.
  Object? _connection;
  bool _closing = false;

  /// The pop has begun, however it came. The sheet stays mounted through its
  /// exit animation, but what answers from now on is answered as to a
  /// closed sheet, and nothing pops again.
  bool _popped = false;
  bool get _shown => mounted && !_popped;

  /// Where words go back to the message box: read once, so a save that
  /// answers after the sheet is gone can still give them back.
  late final ComposerTextInsertionNotifier _insertion;

  @override
  void initState() {
    super.initState();
    _connection = ref.read(hermesApiServiceProvider);
    _insertion = ref.read(composerTextInsertionProvider.notifier);
  }

  @override
  void dispose() {
    _editController.dispose();
    super.dispose();
  }

  HermesChatQueueController get _queue =>
      ref.read(hermesChatQueueProvider(widget.storedId).notifier);

  void _close() {
    if (_closing || !_shown) return;
    _closing = true;
    Navigator.of(context).maybePop();
  }

  /// The sheet is going, however it was closed: words being edited go back
  /// to the message box when it is empty. A save still out gives them back
  /// itself, once it is answered.
  void _keepEditedWords() {
    final words = _editing == null ? '' : _editController.text.trim();
    _editing = null;
    if (words.isNotEmpty && !_saving) _giveBack(words, onlyIntoEmpty: true);
  }

  void _onPop(bool didPop, Object? _) {
    if (!didPop) return;
    _popped = true;
    _keepEditedWords();
  }

  void _giveBack(String words, {bool onlyIntoEmpty = false}) {
    _insertion.insert(
      targetId: chatComposerTextInsertionTargetId,
      text: words,
      onlyIntoEmpty: onlyIntoEmpty,
    );
  }

  void _startEdit(HermesQueuedTurn turn) {
    _editController.text = turn.text;
    setState(() {
      _editing = turn;
      _editId = null;
    });
  }

  void _cancelEdit() => setState(() {
    _editing = null;
    _editId = null;
  });

  Future<void> _save(HermesQueuedTurn turn) async {
    final words = _editController.text.trim();
    if (words.isEmpty || _saving) return;
    final l10n = AppLocalizations.of(context)!;
    final report = Navigator.of(context, rootNavigator: true).context;
    setState(() => _saving = true);
    // An id is one edit's: saved again with other words, it is a new edit,
    // or Hermes would answer for the first and these would be lost.
    if (words != _editWords) _editId = null;
    _editWords = words;
    final result = await _queue.edit(turn.id, words, submissionId: _editId);
    if (!mounted || _popped) {
      // The sheet went, or is leaving, while the save was out: the words go
      // back unless Hermes took them, and the reason shows below.
      _saving = false;
      switch (result?.outcome) {
        case HermesQueueOutcome.done:
          break;
        case null || HermesQueueOutcome.unknown:
          _giveBack(words, onlyIntoEmpty: true);
        case HermesQueueOutcome.started ||
            HermesQueueOutcome.gone ||
            HermesQueueOutcome.unsupported:
          _giveBack(words);
          if (report.mounted) {
            AdaptiveSnackBar.show(
              report,
              message: _editNotice(l10n, result!.outcome)!,
              type: AdaptiveSnackBarType.warning,
            );
          }
      }
      return;
    }
    setState(() => _saving = false);
    // Another connection: the sheet closes on it, giving the words back.
    if (result == null || _editing?.id != turn.id) return;
    final notice = _editNotice(l10n, result.outcome);
    switch (result.outcome) {
      case HermesQueueOutcome.done:
        ConduitHaptics.success();
        _cancelEdit();
      case HermesQueueOutcome.unknown:
        setState(() => _editId = result.submissionId);
      case HermesQueueOutcome.started ||
          HermesQueueOutcome.gone ||
          HermesQueueOutcome.unsupported:
        // The edit was not used: the words go to the message box, which the
        // sheet makes way for.
        setState(() => _editing = null);
        _closing = true;
        Navigator.of(context).maybePop();
        _giveBack(words);
        if (!report.mounted) return;
        AdaptiveSnackBar.show(
          report,
          message: notice!,
          type: AdaptiveSnackBarType.warning,
        );
    }
  }

  static String? _editNotice(
    AppLocalizations l10n,
    HermesQueueOutcome outcome,
  ) => switch (outcome) {
    HermesQueueOutcome.done || HermesQueueOutcome.unknown => null,
    HermesQueueOutcome.started => l10n.hermesQueueEditStarted,
    HermesQueueOutcome.gone => l10n.hermesQueueEditGone,
    HermesQueueOutcome.unsupported => l10n.hermesQueueEditUnsupported,
  };

  Future<void> _remove(HermesQueuedTurn turn) async {
    final l10n = AppLocalizations.of(context)!;
    final report = Navigator.of(context, rootNavigator: true).context;
    setState(() => _removing.add(turn.id));
    final outcome = await _queue.remove(turn.id);
    if (mounted) setState(() => _removing.remove(turn.id));
    final notice = switch (outcome) {
      null || HermesQueueOutcome.done => null,
      HermesQueueOutcome.started => l10n.hermesQueueRemoveStarted,
      HermesQueueOutcome.gone => l10n.hermesQueueRemoveGone,
      HermesQueueOutcome.unknown ||
      HermesQueueOutcome.unsupported => l10n.hermesQueueRemoveUnknown,
    };
    if (outcome == HermesQueueOutcome.done) ConduitHaptics.success();
    if (notice == null || !report.mounted) return;
    AdaptiveSnackBar.show(
      mounted ? context : report,
      message: notice,
      type: outcome == HermesQueueOutcome.gone
          ? AdaptiveSnackBarType.info
          : AdaptiveSnackBarType.warning,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final listed = ref.watch(hermesChatQueueProvider(widget.storedId));
    final open = ref.watch(hermesOpenChatQueueIdProvider) == widget.storedId;
    final sameConnection = identical(
      ref.watch(hermesApiServiceProvider),
      _connection,
    );
    final turns = [...?listed];
    final editing = _editing;
    if (editing != null && !turns.any((turn) => turn.id == editing.id)) {
      // It left the queue while being edited: Save asks Hermes, which says
      // why, and the words go to the message box.
      turns.add(editing);
    }
    if (!open || !sameConnection || turns.isEmpty) {
      // Everything ran or was removed, another chat is on screen, or another
      // Hermes connection is in use.
      WidgetsBinding.instance.addPostFrameCallback((_) => _close());
      return PopScope<void>(
        onPopInvokedWithResult: _onPop,
        child: const SizedBox.shrink(),
      );
    }

    return PopScope<void>(
      onPopInvokedWithResult: _onPop,
      child: AnimatedPadding(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: ConduitModalSheetSurface(
          child: Column(
            key: const Key('hermes-queue-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.queuedDraftsTitle,
                      style: theme.headingSmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  SheetCloseButton(tooltip: l10n.close, onPressed: _close),
                ],
              ),
              const SizedBox(height: Spacing.xs),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final turn in turns) _turnCard(context, l10n, turn),
                    ],
                  ),
                ),
              ),
              if (turns.any((turn) => turn.editable)) ...[
                const SizedBox(height: Spacing.sm),
                Text(
                  l10n.hermesQueueEditMovesLast,
                  style: theme.bodySmall?.copyWith(color: theme.textSecondary),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _turnCard(
    BuildContext context,
    AppLocalizations l10n,
    HermesQueuedTurn turn,
  ) {
    final theme = context.conduitTheme;
    final editing = _editing?.id == turn.id;
    final removing = _removing.contains(turn.id);
    return Container(
      key: Key('hermes-queued-${turn.id}'),
      margin: const EdgeInsets.only(bottom: Spacing.sm),
      padding: const EdgeInsets.all(Spacing.sm),
      decoration: BoxDecoration(
        color: theme.surfaceContainer,
        borderRadius: BorderRadius.circular(AppBorderRadius.card),
        border: Border.all(color: theme.cardBorder, width: BorderWidth.thin),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (editing)
            AdaptiveTextField(
              key: Key('hermes-queued-editor-${turn.id}'),
              controller: _editController,
              autofocus: true,
              enabled: !_saving,
              minLines: 1,
              maxLines: 6,
            )
          else
            Text(
              turn.text,
              style: theme.bodyMedium,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
            ),
          if (editing && _editId != null)
            Padding(
              padding: const EdgeInsets.only(top: Spacing.xs),
              child: Text(
                l10n.hermesQueueEditUnknown,
                key: Key('hermes-queued-unknown-${turn.id}'),
                style: theme.bodySmall?.copyWith(color: theme.warning),
              ),
            ),
          const SizedBox(height: Spacing.xs),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: editing
                ? [
                    ConduitButton(
                      text: l10n.cancel,
                      isSecondary: true,
                      isCompact: true,
                      onPressed: _saving ? null : _cancelEdit,
                    ),
                    const SizedBox(width: Spacing.xs),
                    ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _editController,
                      builder: (context, value, _) => ConduitButton(
                        key: Key('hermes-queued-save-${turn.id}'),
                        text: l10n.save,
                        isCompact: true,
                        isLoading: _saving,
                        onPressed: _saving || value.text.trim().isEmpty
                            ? null
                            : () => unawaited(_save(turn)),
                      ),
                    ),
                  ]
                : [
                    if (turn.editable)
                      ConduitIconButton(
                        key: Key('hermes-queued-edit-${turn.id}'),
                        tooltip: l10n.edit,
                        isCompact: true,
                        icon: Platform.isIOS
                            ? CupertinoIcons.pencil
                            : Icons.edit_outlined,
                        onPressed: removing || _editing != null
                            ? null
                            : () => _startEdit(turn),
                      ),
                    ConduitIconButton(
                      key: Key('hermes-queued-delete-${turn.id}'),
                      tooltip: l10n.delete,
                      isCompact: true,
                      icon: Platform.isIOS
                          ? CupertinoIcons.trash
                          : Icons.delete_outline,
                      onPressed: removing
                          ? null
                          : () => unawaited(_remove(turn)),
                    ),
                  ],
          ),
        ],
      ),
    );
  }
}
