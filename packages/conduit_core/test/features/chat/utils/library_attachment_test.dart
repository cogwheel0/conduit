import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:test/test.dart';

void main() {
  group('libraryAttachmentOf', () {
    // Each entry as Open WebUI 0.14.3's web client stores it on a message
    // (see the cases' comments), with invented names and ids.
    final cases = <String, (Map<String, dynamic>, LibraryAttachment?)>{
      // InputMenu/Library.svelte, then InputMenu.svelte's onSelect.
      'canvas': (
        {
          'id': 'cv-1',
          'type': 'canvas',
          'name': 'Tide chart sketch',
          'updated_at': 1766300000,
          'status': 'processed',
        },
        (kind: LibraryAttachmentKind.canvas, name: 'Tide chart sketch'),
      ),
      'artifact': (
        {
          'id': 'ar-1',
          'type': 'artifact',
          'name': 'Ferry timetable',
          'updated_at': 1766300000,
          'status': 'processed',
        },
        (kind: LibraryAttachmentKind.artifact, name: 'Ferry timetable'),
      ),
      // InputMenu/Chats.svelte: the chat's list item, with its title as name.
      'chat': (
        {
          'id': 'ch-1',
          'title': 'Harbour walk plans',
          'updated_at': 1766300000,
          'created_at': 1766200000,
          'snippet': null,
          'type': 'chat',
          'name': 'Harbour walk plans',
          'status': 'processed',
        },
        (kind: LibraryAttachmentKind.chat, name: 'Harbour walk plans'),
      ),
      // MessageInput.svelte's drop of a sidebar chat.
      'dropped chat': (
        {
          'type': 'chat',
          'id': 'ch-2',
          'name': 'Lighthouse trivia',
          'collection_name': '',
          'status': 'processed',
        },
        (kind: LibraryAttachmentKind.chat, name: 'Lighthouse trivia'),
      ),
      // InputMenu/Knowledge.svelte: the knowledge base itself.
      'collection': (
        {
          'type': 'collection',
          'id': 'kb-1',
          'user_id': 'u-1',
          'name': 'Coastal field guide',
          'description': 'Birds and shells',
          'status': 'processed',
        },
        (kind: LibraryAttachmentKind.collection, name: 'Coastal field guide'),
      ),
      'a name with spaces around it': (
        {'type': 'canvas', 'id': 'cv-2', 'name': '  Dune survey  '},
        (kind: LibraryAttachmentKind.canvas, name: 'Dune survey'),
      ),
      'a chat named only by its title': (
        {'type': 'chat', 'id': 'ch-3', 'title': 'Kite plans'},
        (kind: LibraryAttachmentKind.chat, name: 'Kite plans'),
      ),
      // Not library items: drawn as they were.
      'a file': (
        {'type': 'file', 'id': 'f-1', 'url': 'f-1', 'name': 'notes.txt'},
        null,
      ),
      'an image': ({'type': 'image', 'url': 'data:image/png;base64,AA'}, null),
      'a note': ({'type': 'note', 'id': 'n-1', 'name': 'Shopping'}, null),
      'no type': ({'id': 'x', 'name': 'Loose'}, null),
    };
    for (final MapEntry(key: label, value: (entry, expected))
        in cases.entries) {
      test(label, () {
        check(libraryAttachmentOf(entry)).equals(expected);
        check(isLibraryAttachment(entry)).equals(expected != null);
      });
    }

    // A library entry with no usable name is still a library entry, so it
    // is never treated as a file to load by its id, but it draws nothing.
    test('a malformed library entry is known but has no chip', () {
      for (final entry in <Object?>[
        {'type': 'canvas', 'id': 'cv-3'},
        {'type': 'artifact', 'id': 'ar-2', 'name': '   '},
        {'type': 'collection', 'id': 'kb-2', 'name': 42},
        {
          'type': 'chat',
          'name': <String, dynamic>{'x': 1},
        },
      ]) {
        check(isLibraryAttachment(entry)).isTrue();
        check(libraryAttachmentOf(entry)).isNull();
      }
      check(isLibraryAttachment('canvas')).isFalse();
      check(isLibraryAttachment(null)).isFalse();
      check(isLibraryAttachment({'type': 'Canvas', 'name': 'x'})).isFalse();
    });
  });
}
