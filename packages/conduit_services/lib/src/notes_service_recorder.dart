part of 'notes_service.dart';

/// A note's recordings controller and the note it works on.
final class _NoteRecorder {
  _NoteRecorder(this.controller, this.noteId);

  final NoteAttachmentsController controller;

  /// The note it is kept under in `_recorders`: the recovered note's id
  /// once a deleted note's draft was kept as a new one.
  String noteId;
  Note? note;
  NoteAudioNotice? lastNotice;

  /// The server's client they were last listed over.
  Object? listedOver;

  /// The list as last announced with `notes.changed`.
  NoteRecordings? announced;
}
