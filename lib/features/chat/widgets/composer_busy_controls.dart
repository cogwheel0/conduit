part of 'modern_chat_input.dart';

/// The message box's controls while an answer runs: Queue, and a Hermes
/// Desktop turn's Steer, Send Next and Redirect, as the core offers them
/// ([composerBusyActions], [composerRedirectOfferedProvider]), and what they
/// do.
extension _ComposerBusyControls on _ModernChatInputState {
  List<Widget> _buildBusyControls(
    AppLocalizations l10n,
    ComposerBusyActions actions,
  ) => <Widget>[
    if (actions.steer) ...[
      _buildPillButton(
        icon: Icons.turn_right_rounded,
        label: l10n.hermesTurnSteer,
        isActive: true,
        dense: true,
        semanticsHint: l10n.hermesTurnSteerDetail,
        onTap: _busyTurnActionEnabled
            ? () =>
                  unawaited(_sendDesktopBusyMessage(HermesBusyTurnAction.steer))
            : null,
      ),
      const SizedBox(width: Spacing.xs),
      _buildPillButton(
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
      if (ref.watch(composerRedirectOfferedProvider)) ...[
        const SizedBox(width: Spacing.xs),
        _buildPillButton(
          key: const ValueKey('composer-hermes-redirect'),
          icon: Icons.alt_route_rounded,
          label: l10n.hermesTurnRedirect,
          isActive: false,
          dense: true,
          semanticsHint: l10n.hermesTurnRedirectDetail,
          onTap: _busyTurnActionEnabled
              ? () => unawaited(
                  _sendDesktopBusyMessage(HermesBusyTurnAction.redirect),
                )
              : null,
        ),
      ],
    ],
    if (actions.queue) ...[
      _buildPillButton(
        icon: Platform.isIOS ? CupertinoIcons.list_bullet : Icons.queue_rounded,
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

  bool get _busyTurnActionEnabled =>
      widget.enabled && !_isRecording && !_desktopQueueActionBusy;

  /// Queues what is typed, with the composer's files, and clears the composer.
  /// A draft the queue refuses (the response just ended) leaves it untouched.
  /// Queueing is a send, so it is felt once, as one, whichever way it came.
  void _queueDraft() {
    if (!widget.enabled ||
        (_controller.text.trim().isEmpty &&
            ref.read(attachedFilesProvider).isEmpty)) {
      return;
    }
    final wireText = _outgoingText();
    final queue = ref.read(chatDraftQueueProvider.notifier);
    if (queue.enqueue(wireText) == null) return;
    ConduitHaptics.mediumImpact();
    _controller.clearMentions();
    _controller.clear();
    _focusNode.requestFocus();
    // Drafts do not survive a restart, so say so once per session.
    if (queue.takeLifetimeNotice() && mounted) {
      AdaptiveSnackBar.show(
        context,
        message: AppLocalizations.of(context)!.queuedDraftsSessionNote,
        type: AdaptiveSnackBarType.info,
        duration: const Duration(seconds: 5),
      );
    }
  }

  Future<void> _sendDesktopBusyMessage(HermesBusyTurnAction action) async {
    if (!widget.enabled || _isRecording || _desktopQueueActionBusy) return;
    final text = _controller.toWireFormat().trim();
    if (text.isEmpty) return;
    _setDesktopQueueActionBusy(true);
    try {
      final accepted = await ref
          .read(hermesBusyTurnControllerProvider)
          .submit(
            action: action,
            text: text,
            localStreaming: ref.read(isChatStreamingProvider),
          );
      if (!mounted || !accepted) return;
      if (_controller.toWireFormat().trim() != text) return;
      _controller.clearMentions();
      _controller.clear();
      _focusNode.requestFocus();
    } on HermesSteerUncertain {
      // The turn may have it already: the text stays, and is not resent.
      if (!mounted) return;
      AdaptiveSnackBar.show(
        context,
        message: AppLocalizations.of(context)!.hermesSteerUncertain,
        type: AdaptiveSnackBarType.warning,
      );
    } finally {
      if (mounted) _setDesktopQueueActionBusy(false);
    }
  }
}
