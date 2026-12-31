part of 'modern_chat_input.dart';

/// The message box's controls while an answer runs: Queue, and a Hermes
/// Desktop turn's Steer and Send Next, as the core offers them
/// ([composerBusyActions]), and what they do. Where the gateway serves
/// Redirect ([composerRedirectOfferedProvider]), Steer opens a menu of Steer
/// and Redirect.
extension _ComposerBusyControls on _ModernChatInputState {
  /// What the open chat's answer allows in this box. In a channel's, nothing:
  /// the chat stays open behind the channel, and the words typed here are not
  /// for it, nor is its answer stopped from here.
  ComposerBusyFacts _busyFacts(ComposerAvailabilityRead read) =>
      widget.onPostDraft == null
      ? read(composerBusyFactsProvider)
      : (
          answering: false,
          stop: false,
          queue: false,
          hermes: ComposerBusyHermes.none,
        );

  List<Widget> _buildBusyControls(
    AppLocalizations l10n,
    ComposerBusyActions actions,
  ) {
    final steerMenu =
        actions.steer && ref.watch(composerRedirectOfferedProvider);
    return <Widget>[
      if (actions.steer) ...[
        Builder(
          builder: (anchor) => _buildPillButton(
            key: const ValueKey('composer-hermes-steer'),
            icon: Icons.turn_right_rounded,
            label: l10n.hermesTurnSteer,
            isActive: true,
            dense: true,
            menuArrow: steerMenu,
            haptic: !steerMenu,
            semanticsHint: steerMenu
                ? l10n.hermesTurnSteerMenuHint
                : l10n.hermesTurnSteerDetail,
            onTap: _busyTurnActionEnabled
                ? () => unawaited(
                    steerMenu
                        ? _openSteerMenu(anchor, l10n)
                        : _sendDesktopBusyMessage(HermesBusyTurnAction.steer),
                  )
                : null,
          ),
        ),
        const SizedBox(width: Spacing.xs),
        _buildPillButton(
          key: const ValueKey('composer-hermes-send-next'),
          icon: Icons.queue_rounded,
          label: l10n.hermesTurnSendNext,
          isActive: false,
          dense: true,
          onTap: _busyTurnActionEnabled
              ? () => unawaited(
                  _sendDesktopBusyMessage(HermesBusyTurnAction.sendNext),
                )
              : null,
        ),
      ],
      if (actions.queue) ...[
        _buildPillButton(
          icon: Platform.isIOS
              ? CupertinoIcons.list_bullet
              : Icons.queue_rounded,
          label: l10n.queueDraftAction,
          isActive: true,
          dense: true,
          // _queueDraft gives the one haptic, and only if it queued.
          haptic: false,
          onTap: widget.enabled && !_isRecording ? _queueDraft : null,
        ),
        const SizedBox(width: Spacing.xs),
      ],
    ];
  }

  /// The space between + and Stop: the quick pills ([leading]) and the busy
  /// controls. The busy controls keep their own width while it fits; past
  /// it (a narrow phone at a large text size) they scroll sideways in the
  /// space that is left, and never reach Stop.
  Widget _buildBusyRegion({Widget? leading, required List<Widget> busy}) {
    if (busy.isEmpty) return leading ?? const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) => Row(
        children: [
          if (leading != null) Expanded(child: leading) else const Spacer(),
          ConstrainedBox(
            key: const ValueKey('composer-busy-controls'),
            constraints: BoxConstraints(maxWidth: constraints.maxWidth),
            child: HorizontalOverflowFade(
              child: HorizontalScrollGestureBoundary(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  child: Row(mainAxisSize: MainAxisSize.min, children: busy),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Steer's menu where Redirect is offered: the system pull-down from
  /// iOS 26, which shows each item's line of detail; the platform's menu
  /// elsewhere.
  Future<void> _openSteerMenu(
    BuildContext anchor,
    AppLocalizations l10n,
  ) async {
    ConduitHaptics.selectionClick();
    // The chat and Hermes session the menu opens for: a pick made after
    // another chat came on screen is not that chat's.
    final chat = ref.read(activeConversationProvider)?.id;
    final session = ref.read(hermesActiveSessionProvider);
    HermesBusyTurnAction? picked;
    if (AdaptiveAnchoredMenu.canShow(anchor)) {
      final id = await AdaptiveAnchoredMenu.show(
        anchorContext: anchor,
        items: [
          AdaptiveAnchoredMenuItem(
            id: HermesBusyTurnAction.steer.name,
            label: l10n.hermesTurnSteer,
            subtitle: l10n.hermesTurnSteerDetail,
            sfSymbol: 'arrow.turn.up.right',
          ),
          AdaptiveAnchoredMenuItem(
            id: HermesBusyTurnAction.redirect.name,
            label: l10n.hermesTurnRedirect,
            subtitle: l10n.hermesTurnRedirectDetail,
            sfSymbol: 'arrow.triangle.branch',
          ),
        ],
      );
      picked = id == null ? null : HermesBusyTurnAction.values.byName(id);
    } else {
      await AdaptivePopupMenuButton.show<HermesBusyTurnAction>(
        anchor,
        items: [
          AdaptivePopupMenuItem(
            label: l10n.hermesTurnSteer,
            subtitle: l10n.hermesTurnSteerDetail,
            icon: Icons.turn_right_rounded,
            value: HermesBusyTurnAction.steer,
          ),
          AdaptivePopupMenuItem(
            label: l10n.hermesTurnRedirect,
            subtitle: l10n.hermesTurnRedirectDetail,
            icon: Icons.alt_route_rounded,
            value: HermesBusyTurnAction.redirect,
          ),
        ],
        onSelected: (_, item) => picked = item.value,
      );
    }
    final action = picked;
    if (action == null ||
        !mounted ||
        ref.read(activeConversationProvider)?.id != chat ||
        ref.read(hermesActiveSessionProvider) != session) {
      return;
    }
    await _sendDesktopBusyMessage(action);
  }

  /// Says why words with a file stay in the box while a Hermes turn runs: the
  /// turn takes words alone. Stop stands beside it.
  Widget _buildKeptForFiles(AppLocalizations l10n) => ConstrainedBox(
    // Past this height, at the largest text sizes, it scrolls.
    constraints: BoxConstraints(
      maxHeight: MediaQuery.sizeOf(context).height * 0.12,
    ),
    child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(Spacing.md, 0, Spacing.md, Spacing.xs),
      child: SizedBox(
        width: double.infinity,
        child: Semantics(
          liveRegion: true,
          child: Text(
            l10n.chatDataControlsResponseRunning,
            key: const ValueKey('composer-kept-for-files'),
            style: AppTypography.captionStyle.copyWith(
              color: context.conduitTheme.textSecondary,
            ),
          ),
        ),
      ),
    ),
  );

  bool get _busyTurnActionEnabled =>
      widget.enabled && !_isRecording && !_desktopQueueActionBusy;

  /// Queues what is typed, with the composer's files, and clears the composer.
  /// A draft the queue refuses (the response just ended, or context its
  /// model cannot use, which is said as at Send) leaves it untouched.
  /// Queueing is a send, so it is felt once, as one, whichever way it came.
  void _queueDraft() {
    if (!widget.enabled ||
        (_controller.text.trim().isEmpty &&
            ref.read(boxFilesProvider).isEmpty)) {
      return;
    }
    final wireText = _controller.toWireFormat().trim();
    final queue = ref.read(chatDraftQueueProvider.notifier);
    try {
      if (queue.enqueue(wireText) == null) return;
    } on ChatContextNotTakenException {
      showChatContextNotTaken(context);
      return;
    }
    ConduitHaptics.mediumImpact();
    _controller.clearMentions();
    _controller.clear();
    _focusNode.requestFocus();
    if (mounted) sayQueuedDraftsLifetime(context, queue);
  }

  Future<void> _sendDesktopBusyMessage(HermesBusyTurnAction action) async {
    if (!widget.enabled || _isRecording || _desktopQueueActionBusy) return;
    // Hermes reads no Open WebUI markup.
    final text = _controller.text.trim();
    // A file can come while Steer's menu is open.
    if (text.isEmpty || ref.read(boxFilesProvider).isNotEmpty) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final origin = ref.read(composerDraftContextProvider);
    final binding = _draftBinding;
    final snapshot = _controller.snapshotDraft();
    var taken = false;
    String? why;
    _setDesktopQueueActionBusy(true);
    final pressed = pressMessage(container, text);
    final send = _emptyBox();
    try {
      await ref
          .read(hermesBusyTurnControllerProvider)
          .submit(
            action: action,
            text: text,
            localStreaming: ref.read(isChatStreamingProvider),
            onTaken: () => taken = true,
          );
    } on HermesSteerUncertain {
      // The turn may have it already: the text comes back, and is not resent.
      if (mounted) why = AppLocalizations.of(context)!.hermesSteerUncertain;
    } finally {
      if (taken) {
        unawaited(pressed.record?.safe());
        binding?.sendTaken(send);
      } else {
        await _giveBack(
          null,
          binding,
          origin,
          snapshot,
          Future.value(const []),
          pressed,
        );
      }
      if (mounted) {
        _setDesktopQueueActionBusy(false);
        // Only in the chat it was written in.
        if (!taken &&
            composerDraftKey(ref.read(composerDraftContextProvider)) ==
                composerDraftKey(origin)) {
          AdaptiveSnackBar.show(
            context,
            message: why ?? AppLocalizations.of(context)!.errorMessage,
            type: why == null
                ? AdaptiveSnackBarType.error
                : AdaptiveSnackBarType.warning,
          );
        }
      }
    }
  }
}

/// Says once per session, where nothing is kept, that what was queued does not
/// survive a restart.
void sayQueuedDraftsLifetime(
  BuildContext context,
  ChatDraftQueueController queue,
) {
  if (!queue.takeLifetimeNotice()) return;
  AdaptiveSnackBar.show(
    context,
    message: AppLocalizations.of(context)!.queuedDraftsSessionNote,
    type: AdaptiveSnackBarType.info,
    duration: const Duration(seconds: 5),
  );
}
