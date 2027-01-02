import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:drift/drift.dart' show TableUpdateQuery;

import '../../../database/app_database.dart';
import '../../../database/daos/composer_drafts_dao.dart' show ComposerDraftsDao;
import '../../../database/daos/sent_words.dart';
import '../../../utils/debug_logger.dart';
import '../../hermes/models/hermes_model.dart' show kHermesDefaultModelId;
import 'composer_recording_store.dart';
import 'stored_composer_item.dart';

/// What a text the app put in lies over, until that is sent or emptied: the
/// [draft] that was there, and its recordings, those begun by [since]. With no
/// draft it is the recordings alone, if there are any.
typedef CoveredDraft = ({String? draft, DateTime since});

/// The draft [shown], as it is stored while it covers another one.
String coverDraft(String shown, CoveredDraft? covered) {
  if (covered == null) return shown;
  if (shown.isEmpty) return covered.draft ?? '';
  final draft = _draftMap(shown);
  if (draft == null) return shown;
  return jsonEncode({
    ...draft,
    'covered': {
      ..._draftMap(covered.draft ?? '') ?? const {'v': 1, 'text': ''},
      'since': covered.since.millisecondsSinceEpoch,
    },
  });
}

/// What [coverDraft] joined. A draft that can't be read is left out: it is the
/// whole draft once the text over it is gone. One stored without its time has
/// every recording there is by now.
({String shown, CoveredDraft? covered}) uncoverDraft(String stored) {
  final draft = _draftMap(stored);
  if (draft == null || !draft.containsKey('covered')) {
    return (shown: stored, covered: null);
  }
  final covered = draft.remove('covered');
  final since = covered is Map ? covered.remove('since') : null;
  return (
    shown: jsonEncode(draft),
    covered: (
      draft: switch (covered) {
        {'v': 1, 'text': final String text} when text.isNotEmpty => jsonEncode(
          covered,
        ),
        _ => null,
      },
      since: since is int
          ? DateTime.fromMillisecondsSinceEpoch(since)
          : clock.now(),
    ),
  );
}

/// [stored] once [draft] is out of it: what that covered, or what covers it.
/// Null when it is neither shown nor covered there.
String? takeDraftOut(String stored, String draft) {
  final (:shown, :covered) = uncoverDraft(stored);
  if (shown == draft) return covered?.draft ?? '';
  return covered?.draft == draft ? shown : null;
}

/// One draft of both, [below] on a new line under [above], or behind [between];
/// one that can't be read is left out.
String? joinDrafts(String? above, String? below, {String between = '\n'}) {
  final (first, second) = (_written(above), _written(below));
  if (first == null) return second == null ? null : below;
  if (second == null) return above;
  final shift = '${first['text']}'.length + between.length;
  return jsonEncode({
    ...first,
    'text': '${first['text']}$between${second['text']}',
    'mentions': [
      ...?first['mentions'] as List?,
      for (final mention in second['mentions'] as List? ?? const [])
        if (mention case {'start': final int start, 'end': final int end})
          {...mention, 'start': start + shift, 'end': end + shift},
    ],
  });
}

/// Whether [draft] is the plain [words] alone.
bool draftSays(String draft, String words) => switch (_written(draft)) {
  {'text': final text, 'mentions': final List mentions} =>
    text == words && mentions.isEmpty,
  {'text': final text} => text == words,
  _ => false,
};

/// [draft] with the plain [words] a blank line below its own, or null when it
/// has none.
String? draftWithWords(String draft, String words) => _written(draft) == null
    ? null
    : joinDrafts(
        draft,
        jsonEncode({'v': 1, 'text': words}),
        between: '\n\n',
      );

/// Whether [draft] says what [words] does, or ends with it as [joinDrafts]
/// joins them. A mention's text does not tell whom it names.
bool draftHolds(String? draft, String words) {
  if (draft == words) return true;
  final (all, end) = (_written(draft), _written(words));
  return all != null &&
      end != null &&
      (end['mentions'] as List? ?? const []).isEmpty &&
      '\n${all['text']}'.endsWith('\n${end['text']}');
}

/// Whether the draft [row] is [sent], or ends with it: a message box that was not
/// emptied for it has it still, as it was typed.
bool _shows(String row, SentWords sent) {
  final (String? all, String? end) = sent.plain
      ? (row, sent.text)
      : (
          _written(uncoverDraft(row).shown)?['text'] as String?,
          _written(_draftOfMessage(sent.text))?['text'] as String?,
        );
  return all != null &&
      end != null &&
      '\n${all.trim()}'.endsWith('\n${end.trim()}');
}

/// Whether nothing but [sent] is in the draft [row]: not a text it covers either.
bool _isAllOf(String row, SentWords sent) {
  if (sent.plain) return row.trim() == sent.text.trim();
  final (:shown, :covered) = uncoverDraft(row);
  final (all, one) = (_written(shown), _written(_draftOfMessage(sent.text)));
  return covered?.draft == null &&
      all != null &&
      '${all['text']}'.trim() == '${one?['text']}'.trim();
}

Map<String, dynamic>? _written(String? stored) =>
    switch (_draftMap(stored ?? '')) {
      {'v': 1, 'text': final String text} && final draft when text.isNotEmpty =>
        draft,
      _ => null,
    };

/// Whether a stored [draft] says nothing, a text put in over it included.
bool draftIsBlank(String? draft) {
  final (:shown, :covered) = uncoverDraft(draft ?? '');
  return switch (_draftMap(shown)) {
    {'text': final String text} => text.trim().isEmpty,
    _ => shown.trim().isEmpty,
  } &&
      covered?.draft == null;
}

/// The draft stored as [row] with messages behind it that were written, but not
/// sent: [texts], as they would go out, a blank line between them. [plain] is
/// for a host whose drafts are plain texts, with what was picked by its name. Of
/// a text that covers a draft, they are behind the text, which is what the box
/// shows.
String draftWithMessages(
  String row,
  Iterable<String> texts, {
  bool plain = false,
}) {
  final written = texts.where((text) => text.trim().isNotEmpty);
  if (written.isEmpty) return row;
  if (plain) {
    return [
      if (row.trim().isNotEmpty) row,
      for (final text in written) text.replaceAllMapped(_picked, _shownName),
    ].join('\n\n');
  }
  final (:shown, :covered) = uncoverDraft(row);
  final below = written
      .map(_draftOfMessage)
      .reduce((above, below) => joinDrafts(above, below, between: '\n\n')!);
  return coverDraft(joinDrafts(shown, below, between: '\n\n')!, covered);
}

/// The draft stored as [row] with [draft], a box's own, above it: what a text put
/// in over the row covers stays under both.
String draftWithAbove(String row, String draft) {
  final (:shown, :covered) = uncoverDraft(row);
  final newer = shown.isEmpty || _draftMap(shown) != null
      ? shown
      : _draftOfMessage(shown);
  return coverDraft(joinDrafts(draft, newer, between: '\n\n') ?? '', covered);
}

/// What was picked in the box as the message has it (`ComposerMention.wireToken`).
final _picked = RegExp(r'<(?:@([MUC]):|\$)([^|>]+)\|([^>]+)>');

String _shownName(Match picked) =>
    '${picked[1] == null ? r'$' : '@'}${picked[3]}';

String _draftOfMessage(String message) {
  final text = StringBuffer();
  final mentions = <Map<String, Object?>>[];
  var from = 0;
  for (final match in _picked.allMatches(message)) {
    text.write(message.substring(from, match.start));
    from = match.end;
    final (idType, id, label) = (match[1], match[2]!, match[3]!);
    final start = text.length;
    text.write(_shownName(match));
    mentions.add({
      'start': start,
      'end': text.length,
      'idType': idType ?? 'M',
      'id': id,
      'label': label,
      'kind': idType == null ? 'skill' : 'entity',
    });
  }
  text.write(message.substring(from));
  return jsonEncode({'v': 1, 'text': '$text', 'mentions': mentions});
}

String _picksOfMessage(String message) => jsonEncode({
  'kind': 'mentions',
  'mentions': (jsonDecode(_draftOfMessage(message)) as Map)['mentions'],
});

Map<String, dynamic>? _draftMap(String stored) {
  try {
    final draft = jsonDecode(stored);
    return draft is Map<String, dynamic> ? draft : null;
  } on FormatException {
    return null;
  }
}

/// All that is unsent in a draft.
typedef Unsent = ({
  String text,
  List<String> items,
  StoredComposerModel? model,
});

/// Takes back what was put into a draft only to show it so.
final class _OnlyShown implements Exception {
  const _OnlyShown(this.shown);

  final ({Unsent unsent, List<String> returned}) shown;
}

/// Serializes input writes so a slow older edit cannot replace a newer one.
/// The DAO is captured from the owning account's database, never resolved
/// again after an asynchronous boundary.
class ComposerDraftStore {
  ComposerDraftStore(this._database, {Set<String>? going})
    : _going = going ?? {};

  final AppDatabase _database;
  late final recordings = ComposerRecordingStore(_database);
  Future<void> _pending = Future<void>.value();
  int _lastUpdatedAt = 0;

  /// The sent messages of this run whose words are not to come back. Only who keeps
  /// them says so (`SentMessages`); a read takes this as it is. One for the whole
  /// run, as an account that is opened again has another store.
  final Set<String> _going;

  /// Those that waited and are in a draft now, in place of what was kept of them.
  final _inDraft = <String>{};

  final _lookedAt = <(String from, String scope, String chatId)>{};

  /// What is unsent in [chatId] was kept at [from] once, and belongs to [scope].
  /// Looked at once in a run, before anything asked for after this; again where
  /// that failed. It stays at [from] if [staysThere] by the time it would move.
  void takesFrom(
    String from,
    String scope,
    String chatId, {
    required bool Function() staysThere,
  }) {
    final look = (from, scope, chatId);
    if (!_lookedAt.add(look)) return;
    recordings.moving = _queue(
      () => _bringOwn(from, scope, chatId, staysThere),
    ).then(
      (_) {},
      onError: (Object error) {
        _lookedAt.remove(look);
        DebugLogger.warning(
          'draft-not-moved',
          scope: 'chat/drafts',
          data: {'errorType': error.runtimeType.toString()},
        );
      },
    );
  }

  /// Only the plain case: nothing is at [scope] yet, and at [from] no edit waits,
  /// no message is on its way and no draft is covered. Anything else stays where it
  /// is, as it is. Nothing goes that wasn't moved in the same write.
  Future<void> _bringOwn(
    String from,
    String scope,
    String chatId,
    bool Function() staysThere,
  ) =>
      _database.transaction(() async {
        final dao = _database.composerItemsDao;
        final drafts = _database.composerDraftsDao;
        if (await _database.keepsSentWords(scope, chatId) ||
            !await _isIdle(scope, chatId, await dao.read(scope, chatId)) ||
            await _database.keepsSentWords(from, chatId, but: _going)) {
          return;
        }
        final row = await drafts.readDraft(from, chatId);
        if (uncoverDraft(row?.content ?? '').covered != null) return;
        await _putBack(from, chatId);
        if (await _isIdle(from, chatId, await dao.read(from, chatId))) return;
        if (staysThere()) return;
        await dao.replace(scope, chatId, const []);
        await dao.move(from, chatId, scope, chatId);
        await _database.composerRecordingsDao.moveChat(from, chatId, scope);
        await drafts.moveDraft(from, chatId, scope, updatedAt: _stamp());
      });

  /// [words] are sent from the draft [scope]/[chatId] as message [id], with what
  /// is stored beside its words, unless not [withItems]; with [takes] that draft
  /// is empty then. Kept until [safe], also when the process ends;
  /// once that has happened, or with [notSent], reading the draft has them in it
  /// again. [model]: the one it goes to. [picked]: what was picked in plain words,
  /// by the places in these ([StoredPicks]).
  Future<void> sending(
    String id,
    String scope,
    String chatId,
    SentWords words, {
    bool withItems = true,
    bool takes = false,
    String? typedFrom,
    String? picked,
    StoredComposerModel? model,
  }) {
    _going.add(id);
    return _queue(
      () => _database.putSentWords(
        id,
        scope,
        chatId,
        words,
        withItems: withItems,
        takes: takes,
        typedFrom: typedFrom,
        picked: picked,
        // A stored chat has a model of its own.
        model: chatId.isEmpty ? model?.encode() : null,
      ),
    );
  }

  /// Message [id] waits in the queue of the chat whose draft is [scope]/[chatId],
  /// as [words] and [items]. Kept as one that is sent ([sending]). Whether they are
  /// with their chat, which may not be stored yet ([placeWaiting]).
  Future<bool> waiting(
    String id,
    String scope,
    String chatId,
    SentWords words,
    List<String> items, {
    StoredComposerModel? model,
    bool takes = false,
  }) {
    _going.add(id);
    return _queue(() async {
      // Written once more as it was put into the draft: it is there.
      if (_inDraft.contains(id)) return true;
      return _database.putWaitingWords(
        id,
        scope,
        chatId,
        words,
        items,
        model: model?.encode(),
        takes: takes,
      );
    });
  }

  /// Puts the waiting message [id] with its chat [chatId], if that is stored now.
  Future<bool> placeWaiting(String id, String chatId) =>
      _queue(() => _database.placeWaitingWords(id, chatId));

  /// Message [id] on its way has [items] beside its words, too.
  Future<void> sendingWith(String id, List<String> items) =>
      _queue(() => _database.addSentItems(id, items));

  /// What became known of message [id] on its way.
  Future<void> sendingAs(String id, SentWords words) =>
      _queue(() => _database.updateSentWords(id, words));

  /// Message [id] is stored in its chat, its server has it, or its words are in
  /// a message box: nothing of it is kept here.
  Future<void> safe(String id) => _queue(() async {
    await _database.dropSentWords(id);
    _going.remove(id);
  });

  /// Whether edits sent in chat [scope]/[chatId] before the app ended wait for that
  /// chat to be read from its server ([settleEdits]). [read] leaves them out.
  Future<bool> hasUnsettledEdits(String scope, String chatId) async =>
      (await _queue(
        () => _database.unsettledEdits(scope, chatId, going: _going),
      )).isNotEmpty;

  /// Asks Hermes for all the questions of the session each edit went into
  /// ([questionsAt]; null where they can't be read now, and the edit waits). What
  /// was taken is no draft; the rest is in it when it is read next.
  Future<void> settleEdits(
    String scope,
    String chatId, {
    required Future<List<HermesQuestion>?> Function(EditPlace edit) questionsAt,
  }) async {
    final edits = await _queue(
      () => _database.unsettledEdits(scope, chatId, going: _going),
    );
    for (final MapEntry(key: id, value: words) in edits.entries) {
      final edit = words.edit!;
      final there = await questionsAt(edit);
      if (there == null) continue;
      final taken = edit.isTakenIn(there, words.text);
      await _queue(() => _database.settleEdit(id, words, taken: taken));
    }
  }

  /// Message [id] is no longer on its way, and nobody has it.
  void notSent(String id) => _going.remove(id);

  /// What [read] finds of the draft [scope]/[chatId] once what was sent from it
  /// and never became safe is back in it: behind the words it has by now, and once
  /// only. One transaction, so that nothing asked of the database comes between.
  Future<T> _withTakenBack<T>(
    String scope,
    String chatId,
    Future<T> Function() read,
  ) async {
    try {
      return await _queue(
        () => _database.transaction(() async {
          await _putBack(scope, chatId);
          return read();
        }),
      );
    } catch (error) {
      // The draft is read all the same. They stay where they are, and are looked
      // for again next time.
      DebugLogger.warning(
        'sent-words-not-put-back',
        scope: 'chat/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
      return read();
    }
  }

  /// What came back, or of that [only] those, is in the draft. Gives its ids.
  Future<List<String>> _putBack(
    String scope,
    String chatId, {
    Set<String>? only,
  }) =>
    _database.transaction(() async {
      final back = await _database.takeSentWords(
        scope,
        chatId,
        going: _going,
        only: only,
      );
      final ids = [for (final message in back) message.id];
      if (back.isEmpty) return ids;
      final drafts = _database.composerDraftsDao;
      final there = await _database.composerItemsDao.read(scope, chatId);
      final items = [...there.where(_isOther)];
      final picks = [
        for (final item in there)
          if (StoredPicks.isOne(item)) (payload: item, by: 0),
      ];
      final model = StoredComposerModel.whereMet([
        (
          holds: !await _isIdle(scope, chatId, there),
          model: StoredComposerModel.among(there),
        ),
        for (final (id: _, words: _, items: beside) in back)
          (holds: true, model: StoredComposerModel.ofMessage(beside)),
      ]);
      var row = (await drafts.readDraft(scope, chatId))?.content ?? '';
      for (final (id: _, :words, items: beside) in back) {
        if (words.place != null || !_shows(row, words)) {
          row = draftWithMessages(row, [words.text], plain: words.plain);
        }
        // Where its own words begin now: they end the draft, but for spaces.
        final from =
            row.trimRight().length -
            draftWithMessages('', [words.text], plain: words.plain)
                .trimRight()
                .length;
        if (words.plain && words.place != null) {
          // It has what was picked in its own text.
          picks.add((payload: _picksOfMessage(words.text), by: from));
        }
        for (final item in beside) {
          if (StoredPicks.isOne(item)) {
            picks.add((payload: item, by: from));
          } else if (_isOther(item) && !items.contains(item)) {
            items.add(item);
          }
        }
      }
      items.addAll([?StoredPicks.joined(picks), ?model?.encode()]);
      try {
        await drafts.saveDraft(
          scope: scope,
          chatId: chatId,
          content: row,
          updatedAt: _stamp(),
        );
        await _database.composerItemsDao.replace(scope, chatId, items);
      } on StateError {
        // Its chat was deleted, and what was unsent there with it.
      }
      return ids;
    });

  /// All that is unsent in [scope]/[chatId], as it is at one moment.
  Future<Unsent> readAll(String scope, String chatId) =>
      _withTakenBack(scope, chatId, () => _unsent(scope, chatId));

  Future<Unsent> _unsent(String scope, String chatId) =>
      _database.transaction(() async {
        final row = await _database.composerDraftsDao.readDraft(scope, chatId);
        final items = await _database.composerItemsDao.read(scope, chatId);
        return (
          text: row?.content ?? '',
          items: [...items.where(_isNoModel)],
          model: await _modelOf(scope, chatId, items),
        );
      });

  /// [readAll] for who may never get the answer: what came back is shown in it, and
  /// `returned` names that, but it is kept as it was until [hasReturned].
  Future<({Unsent unsent, List<String> returned})> show(
    String scope,
    String chatId,
  ) => _queue(() async {
    try {
      // What is safe goes for good.
      await _database.takeSentWords(
        scope,
        chatId,
        going: _going,
        only: const {},
      );
      return await _database.transaction(() async {
        final returned = await _putBack(scope, chatId);
        final shown = (
          unsent: await _unsent(scope, chatId),
          returned: returned,
        );
        return returned.isEmpty ? shown : throw _OnlyShown(shown);
      });
    } on _OnlyShown catch (it) {
      return it.shown;
    } catch (error) {
      DebugLogger.warning(
        'sent-words-not-put-back',
        scope: 'chat/drafts',
        data: {'errorType': error.runtimeType.toString()},
      );
      return (unsent: await _unsent(scope, chatId), returned: const <String>[]);
    }
  });

  /// Who was [show]n the messages [ids] has them: they are in the draft from now on,
  /// and what is stored after this takes their place.
  /// [atOnce]: in the write that the caller is in, not in its turn.
  Future<void> hasReturned(
    String scope,
    String chatId,
    Iterable<String> ids, {
    bool atOnce = false,
  }) {
    Future<void> put() => _putBack(scope, chatId, only: {...ids});
    return atOnce ? put() : _queue(put);
  }

  Future<String?> read(String scope, String chatId) => _withTakenBack(
    scope,
    chatId,
    () async =>
        (await _database.composerDraftsDao.readDraft(scope, chatId))?.content,
  );

  /// The open edits beside the draft, as [writeEdits] left them.
  Future<String?> readEdits(String scope, String chatId) =>
      _queue(() => _database.composerDraftsDao.readEdits(scope, chatId));

  /// Writes what [edits] gives in its turn.
  Future<void> writeEdits(
    String scope,
    String chatId,
    String Function() edits,
  ) => _queue(
    () => _database.composerDraftsDao.saveEdits(
      scope: scope,
      chatId: chatId,
      content: edits(),
      updatedAt: clock.now().millisecondsSinceEpoch,
    ),
  );

  Future<String> resolveChatId(String scope, String chatId) =>
      _database.composerDraftsDao.resolveChatId(scope, chatId);

  int _stamp() => _lastUpdatedAt = math.max(
    DateTime.now().millisecondsSinceEpoch,
    _lastUpdatedAt + 1,
  );

  /// Saves what [content] makes of the row as it is. The messages [instead] of
  /// which it is written are kept no more, in the same step.
  Future<void> saveOver(
    String scope,
    String chatId,
    String Function(String row) content, {
    Set<String> instead = const {},
  }) {
    final updatedAt = _stamp();
    return _queue(
      () => _database.transaction(() async {
        for (final id in instead) {
          await _database.dropSentWords(id);
        }
        final row = await _database.composerDraftsDao.readDraft(scope, chatId);
        await _database.composerDraftsDao.saveDraft(
          scope: scope,
          chatId: chatId,
          content: content(row?.content ?? ''),
          updatedAt: updatedAt,
        );
      }).then((_) => _going.removeAll(instead)),
    );
  }

  /// What the draft holds beside its words, each as `StoredComposerItem.encode`
  /// gave it.
  Future<List<String>> readItems(String scope, String chatId) => _withTakenBack(
    scope,
    chatId,
    () async => [
      ...(await _database.composerItemsDao.read(scope, chatId)).where(
        _isNoModel,
      ),
    ],
  );

  /// [readItems], with nothing put back that the draft's window has not seen:
  /// for who writes them anew.
  Future<List<String>> itemsThere(String scope, String chatId) => _queue(
    () async => [
      ...(await _database.composerItemsDao.read(scope, chatId)).where(
        _isNoModel,
      ),
    ],
  );

  static bool _isNoModel(String item) => !StoredComposerModel.isOne(item);

  static bool _isOther(String item) =>
      _isNoModel(item) && !StoredPicks.isOne(item);

  /// The draft holds [items], and the model it is for as before.
  Future<bool> _replaceItems(
    String scope,
    String chatId,
    List<String> items,
  ) => _database.transaction(() async {
    final dao = _database.composerItemsDao;
    return dao.replace(scope, chatId, [
      ...items,
      ...(await dao.read(scope, chatId)).where(StoredComposerModel.isOne),
    ]);
  });

  /// The model that somebody picked for what is unsent in [scope]/[chatId]. None
  /// where nobody did, or nothing is unsent.
  Future<StoredComposerModel?> readModel(String scope, String chatId) =>
      _withTakenBack(
        scope,
        chatId,
        () async => _modelOf(
          scope,
          chatId,
          await _database.composerItemsDao.read(scope, chatId),
        ),
      );

  Future<StoredComposerModel?> _modelOf(
    String scope,
    String chatId,
    List<String> items,
  ) async {
    final model = StoredComposerModel.among(items);
    if (model == null || await _isIdle(scope, chatId, items)) return null;
    // Still in the box of a message that is on its way, they are no more unsent.
    final row = await _database.composerDraftsDao.readDraft(scope, chatId);
    // What is beside them is that message's too, or not sent yet.
    final onTheWay = await _database.sentWordsFrom(scope, chatId, ids: _going);
    final allGoes = onTheWay.any(
      (sent) =>
          sent.words.place == null &&
          _isAllOf(row?.content ?? '', sent.words) &&
          items.where(_isNoModel).every(sent.items.contains),
    );
    return allGoes && !await recordings.listsAny(scope, chatId) ? null : model;
  }

  /// Whether nothing is unsent there. A recording alone is something.
  Future<bool> _isIdle(String scope, String chatId, List<String> items) async =>
      items.every(StoredComposerModel.isOne) &&
      draftIsBlank(
        (await _database.composerDraftsDao.readDraft(scope, chatId))?.content,
      ) &&
      !await recordings.listsAny(scope, chatId);

  /// The model of [scope]/[chatId] goes where nothing is unsent, so that it is not
  /// taken for that of the next words there.
  Future<void> forgetModelOfNothing(String scope, String chatId) => _queue(
    () => _database.transaction(() async {
      final items = await _database.composerItemsDao.read(scope, chatId);
      if (items.isEmpty || !await _isIdle(scope, chatId, items)) return;
      await _database.composerItemsDao.discardChat(scope, chatId);
    }),
  );

  /// What is unsent in [scope]/[chatId] is for [model], or for the usual one: that
  /// is not stored, as nobody picked it. Not [picked], it only goes along with what
  /// is written: one stored under its id stays, with whose it is.
  Future<void> saveModel(
    String scope,
    String chatId,
    StoredComposerModel? model, {
    bool picked = true,
  }) => _queue(() => _setModel(scope, chatId, model, picked: picked));

  /// The items [there], for [model] ([saveModel]).
  static List<String> withModel(
    List<String> there,
    StoredComposerModel? model, {
    required bool picked,
  }) => !picked && model != null && StoredComposerModel.among(there)?.id == model.id
      ? there
      : [...there.where(_isNoModel), ?model?.encode()];

  Future<void> _setModel(
    String scope,
    String chatId,
    StoredComposerModel? model, {
    bool picked = true,
  }) => _database.transaction(() async {
    final dao = _database.composerItemsDao;
    final there = await dao.read(scope, chatId);
    if (model == null && there.every(_isNoModel)) return;
    await dao.replace(scope, chatId, withModel(there, model, picked: picked));
  });

  /// False for a deleted chat, whose draft holds nothing.
  /// With [seen], what the writer knows the draft to hold, whatever else came into
  /// it stays: a write takes away only what it has seen.
  Future<bool> saveItems(
    String scope,
    String chatId,
    List<String> items, {
    Set<String>? seen,
  }) => _queue(() => _database.transaction(() async {
    if (seen == null) return _replaceItems(scope, chatId, items);
    final there = await _database.composerItemsDao.read(scope, chatId);
    return _replaceItems(scope, chatId, [
      ...items,
      ...there.where((item) => _isNoModel(item) && !seen.contains(item)),
    ]);
  }));

  /// Runs [work], which ends before the account's storage is closed: what is
  /// made ready to be stored counts, too.
  Future<void> whileOpen(Future<void> Function() work) =>
      _database.trackComposerDraftWrite(work);

  /// Runs [write] of a caller's own behind the writes asked for before it, and
  /// before those asked for after.
  Future<void> inTurn(Future<void> Function() write) => _queue(write);

  /// [saveItems] within [whileOpen], also when the storage waits to be closed.
  Future<void> putItems(String scope, String chatId, List<String> items) =>
      _inTurn(() => _replaceItems(scope, chatId, items));

  /// [putItems], and makes [words] of the draft's row: all of it, or nothing.
  /// [stored] is called once it is, before any later write. The messages [instead]
  /// of which it is written, waiting ones, are kept no more.
  Future<void> putWithWords(
    String scope,
    String chatId,
    List<String> items,
    String Function(String row) words, {
    void Function()? stored,
    Set<String> instead = const {},
  }) {
    final updatedAt = _stamp();
    return _inTurn(() async {
      await _database.transaction(() async {
        for (final id in instead) {
          await _database.dropSentWords(id);
        }
        await _replaceItems(scope, chatId, items);
        final drafts = _database.composerDraftsDao;
        final row = await drafts.readDraft(scope, chatId);
        await drafts.saveDraft(
          scope: scope,
          chatId: chatId,
          content: words(row?.content ?? ''),
          updatedAt: updatedAt,
        );
      });
      _inDraft.addAll(instead);
      stored?.call();
    });
  }

  /// Done once a chat of this account is stored, changed or deleted.
  Future<void> get chatsChanged => _database
      .tableUpdates(TableUpdateQuery.onTable(_database.chats))
      .first;

  /// Whether the chat [chatId] is stored, under this id or its later one.
  Future<bool> holdsChat(String chatId) async =>
      await chatDeleted(chatId) != null;

  /// Whether the chat [chatId] was deleted here; null where it is not stored.
  Future<bool?> chatDeleted(String chatId) async => (await _database.chatsDao
          .getChat(await resolveChatId('chat', chatId)))
      ?.deleted;

  /// The stored uploads of this account.
  Future<List<AttachmentQueueData>> uploads() =>
      _database.attachmentQueueDao.getAll();

  Future<void> save(
    String scope,
    String chatId,
    String content, {
    Future<void> Function(ComposerDraftsDao drafts)? along,
  }) {
    final updatedAt = _stamp();
    return _queue(
      () => _database.transaction(() async {
        final drafts = _database.composerDraftsDao;
        await drafts.saveDraft(
          scope: scope,
          chatId: chatId,
          content: content,
          updatedAt: updatedAt,
        );
        await along?.call(drafts);
      }),
    );
  }

  /// Native session remaps have no server outbox. Serialize their draft move
  /// with this input's edits, using the exact app-owned remap proof at the UI.
  Future<void> remap(String scope, String from, String to) => _queue(
    () => _database.transaction(
      () => _database.composerDraftsDao.remapDraft(scope, from, to),
    ),
  );

  /// Moves the new chats' drafts whose scope is one [where] takes, and their
  /// recordings, to scope [to]: plain texts, the newest first, below what is
  /// there. All in one write, which [atWrite] is asked in last: when that
  /// throws, or anything fails, nothing has moved.
  Future<void> bring({
    required bool Function(String scope) where,
    required String to,
    required void Function() atWrite,
  }) => _queue(
    () => _database.transaction(() async {
      final drafts = _database.composerDraftsDao;
      final moving = await drafts.newChatsWhere(where);
      if (moving.scopes.isEmpty) return;
      final there = await drafts.readDraft(to, '');
      Future<UnsentPart> part(String scope) async {
        final items = await _database.composerItemsDao.read(scope, '');
        return (
          holds: !await _isIdle(scope, '', items),
          model:
              StoredComposerModel.among(items) ??
              // Its own place says whose words they are.
              switch (ComposerDraftsDao.hermesOwnerOf(scope)) {
                final owner? => StoredComposerModel(
                  id: kHermesDefaultModelId,
                  name: 'Hermes',
                  service: 'hermes',
                  hermesOwner: owner,
                ),
                null => null,
              },
        );
      }

      final model = StoredComposerModel.whereMet([
        await part(to),
        for (final scope in moving.scopes) await part(scope),
      ]);
      if (moving.drafts.isNotEmpty) {
        await drafts.saveDraft(
          scope: to,
          chatId: '',
          content: [
            ?there?.content,
            for (final draft in moving.drafts) draft.content,
          ].join('\n\n'),
          updatedAt: _stamp(),
        );
      }
      await _database.composerRecordingsDao.moveNewChats(moving.scopes, to);
      for (final scope in moving.scopes) {
        await _database.composerItemsDao.move(scope, '', to, '');
        await _database.moveSentWords(scope, '', to, '');
        await drafts.deleteDraft(scope, '');
      }
      await _setModel(to, '', model);
      atWrite();
    }),
  );

  Future<T> _queue<T>(Future<T> Function() operation) async {
    late final T result;
    await _database.trackComposerDraftWrite(
      () => _inTurn(() async => result = await operation()),
    );
    return result;
  }

  Future<T> _inTurn<T>(Future<T> Function() operation) {
    final write = _pending.then((_) => operation());
    // Later edits still run if an earlier disk write failed.
    _pending = write.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return write;
  }

  /// A send may finish after its editor is unmounted or a new editor opens.
  /// Only retire the exact snapshot that the committed turn admitted; the
  /// draft it covered is the draft again, unless its chat was deleted. Another
  /// box may have put words over it since: those stay.
  Future<void> clearIfUnchanged(String scope, String chatId, String content) =>
      _queue(
        () => _database.transaction(() async {
          final row = await _database.composerDraftsDao.readDraft(
            scope,
            chatId,
          );
          if (row == null) return;
          final rest = takeDraftOut(row.content, content);
          if (rest == null) return;
          Future<void> leave(String left) =>
              _database.composerDraftsDao.saveDraft(
                scope: scope,
                chatId: chatId,
                content: left,
                updatedAt: row.updatedAt,
              );
          try {
            await leave(rest);
          } on StateError {
            await leave('');
          }
        }),
      );

  Future<void> flush() => _pending;
}
