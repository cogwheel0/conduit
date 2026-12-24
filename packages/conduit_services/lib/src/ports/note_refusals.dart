/// How the core says that a server refused to delete a note
/// (`hostNoteDeleteRefusedProvider`): the notes service tells the windows. The first sync can come before that service is there, so what is
/// said until then waits.
final class NoteRefusalsPort {
  void Function(String title)? _tell;
  final List<String> _early = <String>[];

  void attach(void Function(String title) tell) {
    _tell = tell;
    _early
      ..forEach(tell)
      ..clear();
  }

  void detach() => _tell = null;

  void refused(String title) {
    final tell = _tell;
    tell == null ? _early.add(title) : tell(title);
  }
}
