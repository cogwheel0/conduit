part of 'note_editor_page.dart';

/// A title and an enhancement by the model. Its answer is for the words it was asked
/// about: once they are others it is left out, as it can be asked for again and they
/// can't.
extension _NoteAi on _NoteEditorPageState {
  Future<void> _generateTitle() async {
    if (_note == null || _isGeneratingTitle || _readOnly) return;
    final l10n = AppLocalizations.of(context)!;

    _rebuild(() => _isGeneratingTitle = true);
    ConduitHaptics.lightImpact();
    try {
      final asked = _titleController.text;
      final result = await generateNoteTitle(_container, _contentMarkdown);
      if (!mounted) return;
      final stored = await _readStoredNote();
      if (!_isOpenHere) return;
      switch (result.outcome) {
        // It would be saved nowhere.
        case NoteAiOutcome.done when _readOnly:
          if (_note != null) _showError(l10n.failedToGenerateTitle);
        // The one that came meanwhile is there to see.
        case NoteAiOutcome.done when _titleController.text != asked:
          break;
        case NoteAiOutcome.done
            when stored != null && stored.title != _persistence.known.title:
          _showError(l10n.failedToGenerateTitle);
        case NoteAiOutcome.done:
          _titleController.text = result.text!;
          ConduitHaptics.mediumImpact();
        case NoteAiOutcome.noContent:
          _showError(l10n.noContentToGenerateTitle);
        case NoteAiOutcome.noModel:
          _showError(l10n.noModelSelected);
        case NoteAiOutcome.failed:
          _showError(l10n.failedToGenerateTitle);
        case NoteAiOutcome.unavailable:
        case NoteAiOutcome.empty:
          break;
      }
    } finally {
      if (mounted) {
        _rebuild(() => _isGeneratingTitle = false);
      }
    }
  }

  /// The text is locked until the model has answered or is stopped.
  Future<void> _enhanceContent() async {
    if (_note == null || _isEnhancing || _readOnly) return;
    final l10n = AppLocalizations.of(context)!;

    final run = Object();
    _rebuild(() => _enhancement = run);
    // Focused while it is locked, the text would bring the keyboard up as it is
    // free again.
    _contentFocusNode.canRequestFocus = false;
    ConduitHaptics.lightImpact();
    var changed = false;
    try {
      // Dictation would go on writing into the locked text. Its last words can take a
      // while: the note can be left, or its account, before the model is asked.
      _dictation.invalidateStart();
      if (_isRecording) await _stopDictation();
      if (!_isOpenHere || _enhancement != run || _note == null || _readOnly) {
        return;
      }
      final page = _pageId;
      final asked = _contentMarkdown;
      final result = await enhanceNote(_container, asked);
      if (!mounted || _enhancement != run) return;
      final stored = await _readStoredNote();
      if (!mounted || !_isOpenHere || _enhancement != run) return;
      // The result belongs to the page it was made from.
      if (_pageId != page || _persistence.pageMissing) return;
      switch (result.outcome) {
        // It would be saved nowhere.
        case NoteAiOutcome.done when _readOnly:
          if (_note != null) _showError(l10n.failedToEnhanceNote);
        case NoteAiOutcome.done
            when !_onlyGainsFiles(asked, _contentMarkdown) ||
                stored != null && _isOthersText(stored):
          _showError(l10n.failedToEnhanceNote);
        case NoteAiOutcome.done:
          // On Open WebUI 0.12.5 files are attached by links in the text; one
          // the model left out is put back, as enhancing detaches nothing.
          final before = noteFileLinksInMarkdown(_contentMarkdown);
          final enhanced = appendNoteFileLinks(result.text!, [
            for (final link in before) link.toAttachment(),
          ]);
          _rebuild(() {
            _installContentDocument(noteDocumentFromMarkdown(enhanced));
          });
          changed = true;
          // _installContentDocument deliberately leaves _persistence.savedMarkdown
          // untouched, so the enhanced content now differs from the saved
          // baseline; re-run change detection to flag the enhancement for
          // auto-save.
          _onContentChanged();
          ConduitHaptics.mediumImpact();
          AdaptiveSnackBar.show(
            context,
            message: l10n.noteEnhanced,
            type: AdaptiveSnackBarType.success,
            duration: const Duration(seconds: 2),
          );
        case NoteAiOutcome.noContent:
          _showError(l10n.noContentToEnhance);
        case NoteAiOutcome.noModel:
          _showError(l10n.noModelSelected);
        case NoteAiOutcome.failed:
          _showError(l10n.failedToEnhanceNote);
        case NoteAiOutcome.unavailable:
        case NoteAiOutcome.empty:
          break;
      }
    } finally {
      if (mounted && _enhancement == run) _endEnhancing(changed: changed);
    }
  }

  /// The text is free again, and the answer that is still to come goes nowhere.
  void _stopEnhancing() {
    if (_isEnhancing) _endEnhancing(changed: false);
  }

  void _endEnhancing({required bool changed}) {
    _rebuild(() => _enhancement = null);
    _contentFocusNode.canRequestFocus = true;
    if (changed) return;
    // What waited for the model shows now, unless words here are still to be saved.
    if (!_persistence.dirty && !_isSaving) {
      _rest?.cancel();
      _rest = null;
    }
    unawaited(_followStored());
  }

  /// Whether [stored] has another text of the page than the one given to the editor,
  /// files it gained aside.
  bool _isOthersText(Note stored) =>
      !noteEditorHasPage(stored, _pageId) ||
      !_onlyGainsFiles(_persistence.known.text ?? '', _pageMarkdown(stored));
}
