import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/notes/utils/note_page_data.dart';

/// `rawExtra` key naming the texts this device tried to save in a note, as
/// [noteSentText]s, until the server's answer to one is stored. It tells our
/// own text, whose answer got lost, from one written somewhere else. The key
/// is Conduit's own: the server never sends it.
const String kNoteSentTextsKey = 'conduit_sent_texts';

/// The texts recorded under [kNoteSentTextsKey] in [raw].
List<String> noteSentTexts(Map<String, dynamic> raw) => switch (raw) {
  {kNoteSentTextsKey: final List texts} => [...texts.whereType<String>()],
  _ => const <String>[],
};

/// What page [pageId] says in [data]: its markdown and, for a note in the
/// older shape, the files listed beside it.
String noteSentText(Map<String, dynamic> data, String pageId) {
  final hash = noteCreateContentHash(
    title: '',
    data: {
      'content': {'md': notePageMarkdown(data, pageId)},
      if (!noteDataHasPages(data)) 'files': data['files'],
    },
  );
  return '$pageId:$hash';
}

/// The pages of [data] edited here. Null when the edit belongs to no page.
List<String>? noteEditedPageIds(Map<String, dynamic> data) {
  if (noteDataIsMultiPage(data) && noteCombinedContentEdited(data)) return null;
  final dirty = noteDirtyPageIds(data);
  if (dirty.isNotEmpty) return dirty;
  final single = noteSinglePageId(data);
  return single == null ? null : [single];
}

/// What a newer note on the server says where it was edited here.
enum NoteTextThere {
  /// Something else, or nobody can tell.
  changed,

  /// Still what the edit was made from, or an earlier save of ours.
  kept,

  /// The same as here.
  same,
}

NoteTextThere noteTextThere(NoteRow note, Object? serverData) {
  final there = serverData is Map
      ? Map<String, dynamic>.from(serverData)
      : const <String, dynamic>{};
  final here = decodeNoteData(note.data);
  final edited = noteEditedPageIds(here);
  if (edited == null) return NoteTextThere.changed;
  final sent = noteSentTexts(decodeJsonMap(note.rawExtra));
  final pagesThere = notePagesOf(there);
  var same = true;
  for (final id in edited) {
    if (pagesThere.isNotEmpty && !pagesThere.any((page) => page['id'] == id)) {
      return NoteTextThere.changed;
    }
    final text = noteSentText(there, id);
    if (text == noteSentText(here, id)) continue;
    same = false;
    final revision = notePageRevision(there, id);
    final untouched =
        revision != null && revision == notePageRevision(here, id);
    if (!untouched && !sent.contains(text)) return NoteTextThere.changed;
  }
  return same ? NoteTextThere.same : NoteTextThere.kept;
}

/// [there], the server's note data, with the text edited here in [here].
Map<String, dynamic> noteDataWithEditsOf(
  Map<String, dynamic> here,
  Map<String, dynamic> there,
) {
  if (!noteDataHasPages(there)) {
    return {
      ...there,
      for (final key in const ['content', 'files'])
        if (here.containsKey(key)) key: here[key],
    };
  }
  // The push writes an older-shape note's files into its text.
  if (!noteDataHasPages(here)) return here;
  return [...?noteEditedPageIds(here)].fold(
    there,
    (data, id) => applyNoteContentEdit(data, {
      'content': notePageContent(here, id),
    }, pageId: id),
  );
}
