part of 'note_editor_page.dart';

/// What the stored note says once a file was put in it or taken out.
extension _NoteStoredWords on _NoteEditorPageState {
  /// Whether the page has words that are not stored, or is working on them.
  bool get _hasOwnWords =>
      _persistence.dirty ||
      _isRecording ||
      _dictationStarting ||
      _isEnhancing ||
      _contentMarkdown != _persistence.savedMarkdown;

  /// Takes in [note], with what somebody else wrote in it since it was shown: left
  /// out of sight, the next save would take the page's older text for an edit of it.
  /// A page with words of its own keeps them, and gains only the files.
  void _takeStoredWords(Note note) {
    final known = _persistence.known;
    final text = _pageMarkdown(note);
    if (_hasOwnWords ||
        !noteEditorHasPage(note, _pageId) ||
        note.title == known.title && _onlyGainsFiles(known.text ?? '', text)) {
      _takeStoredNote(note);
      _showFileLinksOf(note);
      return;
    }
    _setNote(note);
    if (_titleController.text != note.title) _titleController.text = note.title;
    final before = _contentController;
    final document = noteDocumentFromMarkdown(text);
    final change = before?.document.toDelta().diff(document.toDelta());
    final caret = before?.selection;
    _installContentDocument(document);
    if (caret != null && caret.isValid && change != null) {
      int moved(int offset) =>
          math.min(change.transformPosition(offset), document.length - 1);
      _contentController!.updateSelection(
        TextSelection(
          baseOffset: moved(caret.baseOffset),
          extentOffset: moved(caret.extentOffset),
        ),
      );
    }
    _persistence
      ..tookStored(_contentMarkdown, title: note.title, stored: text)
      ..dirty = false
      ..cancel();
    _linkBase = text;
    _updateWordCount();
  }

  bool _onlyGainsFiles(String known, String text) {
    final had = {for (final link in noteFileLinksInMarkdown(known)) link.id};
    var words = text;
    for (final link in noteFileLinksInMarkdown(text)) {
      if (!had.contains(link.id)) words = removeNoteFileLinks(words, link.id);
    }
    return sameNoteText(words, known);
  }
}
