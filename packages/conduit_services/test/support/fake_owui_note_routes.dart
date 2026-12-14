import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/testing/fake_open_webui_server.dart';

Future<void> fakeOwuiNoteRoute(
  HttpRequest request,
  FakeOpenWebUiServer notes,
  Iterable<FakeOpenWebUiServer> allNotes,
  String userId,
  Future<void> Function(Object?, [int]) json,
) async {
  final post = request.method == 'POST';
  final rest = request.uri.path.substring('/api/v1/notes/'.length);
  final body = post && !rest.endsWith('/pin')
      ? jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>
      : const <String, dynamic>{};
  Map<String, dynamic> own(Map<String, dynamic> note) => <String, dynamic>{
    ...note,
    'user_id': userId,
  };
  // Another user's note, which `get_note_by_id` and `update_note_by_id`
  // refuse with 403; a note nobody has is a 404.
  Future<void> missing(String id) =>
      allNotes.any((other) => other.getNoteById(id) != null)
      ? json(<String, dynamic>{'detail': 'Forbidden'}, 403)
      : json(<String, dynamic>{'detail': 'Not found'}, 404);
  if (post && rest.endsWith('/pin')) {
    await request.drain<void>();
    final id = rest.substring(0, rest.length - '/pin'.length);
    final note = notes.togglePinNote(id);
    return note == null ? missing(id) : json(own(note));
  }
  if (request.method == 'DELETE' && rest.endsWith('/delete')) {
    await request.drain<void>();
    final id = rest.substring(0, rest.length - '/delete'.length);
    return notes.deleteNote(id) ? json(true) : missing(id);
  }
  if (!post && rest.isEmpty) {
    final page = int.tryParse(request.uri.queryParameters['page'] ?? '');
    return json([for (final note in notes.getNotes(page: page)) own(note)]);
  }
  if (post && rest == 'create') {
    return json(
      own(
        notes.createNote(
          title: body['title'] as String,
          data: (body['data'] as Map?)?.cast<String, dynamic>(),
          meta: (body['meta'] as Map?)?.cast<String, dynamic>(),
        ),
      ),
    );
  }
  if (post && rest.endsWith('/update')) {
    final updated = notes.updateNote(
      rest.substring(0, rest.length - '/update'.length),
      body,
    );
    return updated == null
        ? missing(rest.substring(0, rest.length - '/update'.length))
        : json(own(updated));
  }
  if (!post && rest != 'search' && !rest.contains('/')) {
    final note = notes.getNoteById(rest);
    return note == null ? missing(rest) : json(own(note));
  }
  if (!post) await request.drain<void>();
  return json(request.method == 'GET' ? <Object>[] : <String, dynamic>{});
}
