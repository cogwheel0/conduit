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

/// The file list of paged [data], which an earlier build left beside the
/// pages: the push still has to write it into the main page.
List<Object?>? _filesBeside(Map<String, dynamic> data) => switch (data) {
  {'files': final List files} when files.isNotEmpty && noteDataHasPages(data) =>
    files,
  _ => null,
};

/// What page [pageId] of [data] says: its markdown, the files its content
/// attaches, and those listed beside it.
String noteSentText(Map<String, dynamic> data, String pageId) {
  var content = notePageContent(data, pageId) ?? const <String, dynamic>{};
  final beside = pageId == kNoteMainPageId ? _filesBeside(data) : null;
  if (beside != null) content = noteContentWithLinkedFiles(content, beside);
  final Object? listed = noteDataHasPages(data) ? null : data['files'];
  final files = {
    ...noteContentFileIds(content),
    if (listed is List)
      for (final file in listed)
        if (file is Map) '${file['id'] ?? file['url']}',
  };
  final hash = noteCreateContentHash(
    title: '',
    data: {
      'content': {
        'md': content['md'] is String ? content['md'] : '',
        'files': files.toList()..sort(),
      },
    },
  );
  return '$pageId:$hash';
}

/// The pages of [data] with an edit to send. Null when it belongs to no page.
List<String>? noteEditedPageIds(Map<String, dynamic> data) {
  if (noteDataIsMultiPage(data) && noteCombinedContentEdited(data)) return null;
  final edited = {
    ...noteDirtyPageIds(data),
    if (_filesBeside(data) != null) kNoteMainPageId,
  };
  if (edited.isNotEmpty) return edited.toList();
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

/// A word with its marks, or one symbol: a currency sign, an arrow, an emoji or
/// a part of one. Not the ASCII symbols, which are Markdown's own marks and
/// written in more than one way, nor punctuation, for the same reason.
final _word = RegExp(
  r'[\p{L}\p{N}\p{M}]+|\p{Sc}|(?![\x00-\x7F])[\p{So}\p{Sm}\p{Sk}]',
  unicode: true,
);

({List<String> words, Set<String> files}) _wordsOf(Map<String, dynamic> data) {
  final Object? raw = data['content'];
  final content = raw is Map
      ? Map<String, dynamic>.from(raw)
      : const <String, dynamic>{};
  final Object? files = data['files'];
  return (
    words: [
      if (content['md'] case final String md)
        for (final match in _word.allMatches(md)) match[0]!,
    ],
    files: {
      ...noteContentFileIds(content),
      if (files is List)
        for (final file in files)
          if (file is Map) '${file['id'] ?? file['url']}',
    },
  );
}

/// Whether note [text] has every file and every word of note [part], the words
/// in that order, so that nothing is lost with [part]. Its last word may have
/// been written on. How a line is marked (ticked, struck out, bold), its
/// punctuation, and what [part] left out are not looked at.
bool noteTextHolds(Map<String, dynamic> text, Map<String, dynamic> part) {
  final (:words, :files) = _wordsOf(part);
  final whole = _wordsOf(text);
  if (!whole.files.containsAll(files)) return false;
  var at = 0;
  for (final word in whole.words) {
    if (at == words.length) break;
    if (word == words[at] ||
        at == words.length - 1 && word.startsWith(words[at])) {
      at++;
    }
  }
  return at == words.length;
}

/// [there], the server's note data, with the text edited here in [here] and
/// the files still beside its pages.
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
  return {
    ...[...?noteEditedPageIds(here)].fold(
      there,
      (data, id) => applyNoteContentEdit(data, {
        'content': notePageContent(here, id),
      }, pageId: id),
    ),
    'files': ?_filesBeside(here),
  };
}
