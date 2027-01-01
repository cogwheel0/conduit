import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/sync/chat_merger.dart';
import 'package:test/test.dart';

/// Builds a `ChatRows` for [chatId] from a `history.messages`-shaped spec.
///
/// Each entry of [messages] is `id -> {parentId, role, content, timestamp}`;
/// `childrenIds` are derived deterministically so the fixture is always
/// tree-consistent before the merge runs.
ChatRows rowsFor({
  required String chatId,
  required Map<String, Map<String, dynamic>> messages,
  String? currentId,
  String title = 'Title',
  String? folderId,
  bool pinned = false,
  bool archived = false,
  int createdAt = 100,
  required int updatedAt,
  Map<String, dynamic> extra = const {},
}) {
  // First pass: derive childrenIds from parentId pointers.
  final childrenByParent = <String, List<String>>{};
  for (final entry in messages.entries) {
    final parent = entry.value['parentId'];
    if (parent is String) {
      childrenByParent.putIfAbsent(parent, () => <String>[]).add(entry.key);
    }
  }

  final messageMap = <String, dynamic>{};
  for (final entry in messages.entries) {
    final spec = entry.value;
    messageMap[entry.key] = <String, dynamic>{
      'id': entry.key,
      if (spec['omitParentId'] != true) 'parentId': spec['parentId'],
      'childrenIds': childrenByParent[entry.key] ?? <String>[],
      'role': spec['role'] ?? 'user',
      'content': spec['content'] ?? 'content of ${entry.key}',
      'timestamp': spec['timestamp'] ?? 1000,
      if (spec['model'] != null) 'model': spec['model'],
      if (spec.containsKey('done')) 'done': spec['done'],
      if (spec['contextSummary'] != null)
        'contextSummary': spec['contextSummary'],
      ...?spec['more'] as Map<String, dynamic>?,
    };
  }

  final blob = <String, dynamic>{
    'title': title,
    ...extra,
    'history': <String, dynamic>{
      'messages': messageMap,
      'currentId': currentId,
    },
  };

  return ChatBlobMapper.blobToRows(
    chatId: chatId,
    blob: blob,
    title: title,
    folderId: folderId,
    pinned: pinned,
    archived: archived,
    createdAt: createdAt,
    updatedAt: updatedAt,
  );
}

/// Extracts `payload['childrenIds']` for [id] from merged rows.
List<String> childrenOf(ChatRows rows, String id) {
  final msg = rows.messages.firstWhere((m) => m.id == id);
  final raw = msg.payload['childrenIds'];
  return raw is List ? raw.cast<String>() : const <String>[];
}

Set<String> idsOf(ChatRows rows) => {for (final m in rows.messages) m.id};

void main() {
  test('a message edited here keeps the compaction summary the server wrote '
      'on it since', () {
    // Compacted on the web while this device's edit of the answer waited.
    final server = rowsFor(
      chatId: 'c',
      messages: {
        'q1': {'role': 'user', 'content': 'How far apart?'},
        'a1': {
          'parentId': 'q1',
          'role': 'assistant',
          'content': 'About 45 cm.',
          'contextSummary': 'Beans go 45 cm apart.',
        },
      },
      currentId: 'a1',
      updatedAt: 300,
    );
    final local = rowsFor(
      chatId: 'c',
      messages: {
        'q1': {'role': 'user', 'content': 'How far apart?'},
        'a1': {
          'parentId': 'q1',
          'role': 'assistant',
          'content': 'About 50 cm.',
        },
      },
      currentId: 'a1',
      updatedAt: 200,
    );
    final result = mergeChat(
      server: server,
      local: local,
      base: 200,
      chatEnvelopeDirty: false,
      dirtyMessageIds: {'a1'},
    );
    final answer = result.merged.messages.singleWhere((m) => m.id == 'a1');
    check(answer.payload['content']).equals('About 50 cm.');
    check(answer.payload['contextSummary']).equals('Beans go 45 cm apart.');
    final question = result.merged.messages.singleWhere((m) => m.id == 'q1');
    check(question.payload.containsKey('contextSummary')).isFalse();
  });

  group('mergeChat case table (§7.4)', () {
    test('case 1: S.updatedAt == base → noRemoteChange, rows untouched', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
        },
        currentId: 'm1',
        updatedAt: 200,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
        },
        currentId: 'm1',
        updatedAt: 200,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {},
      );

      check(result.outcome).equals(MergeOutcome.noRemoteChange);
      check(result.mustPush).isFalse();
      check(result.newServerUpdatedAt).equals(200);
      check(identical(result.merged, local)).isTrue();
    });

    test('case 1 with dirty: noRemoteChange still re-asserts push', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
        },
        updatedAt: 200,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
        },
        updatedAt: 200,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: true,
        dirtyMessageIds: const {},
      );

      check(result.outcome).equals(MergeOutcome.noRemoteChange);
      check(result.mustPush).isTrue();
      check(result.newServerUpdatedAt).equals(200);
    });

    test('case 2: S.updatedAt > base, not dirty → fastForward to server', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'm2',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
        },
        currentId: 'm1',
        updatedAt: 200,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {},
      );

      check(result.outcome).equals(MergeOutcome.fastForward);
      check(result.mustPush).isFalse();
      check(result.newServerUpdatedAt).equals(300);
      check(identical(result.merged, server)).isTrue();
      check(result.dirtyMessageIds).isEmpty();
    });
  });

  group('an answer finished here', () {
    // An answer this device stopped with its text, while the server holds the
    // copy it saved as the answer's task started: unfinished, with no text.
    final local = rowsFor(
      chatId: 'c',
      messages: {
        'q': {'role': 'user', 'content': 'Which shelf?'},
        'a': {
          'parentId': 'q',
          'role': 'assistant',
          'content': 'The top one',
          'done': true,
        },
      },
      currentId: 'a',
      updatedAt: 200,
    );

    ChatMergeResult pull(
      Map<String, dynamic> serverAnswer, {
      bool envelopeDirty = false,
    }) => mergeChat(
      server: rowsFor(
        chatId: 'c',
        title: 'Shelves',
        messages: {
          'q': {'role': 'user', 'content': 'Which shelf?'},
          'a': {'parentId': 'q', 'role': 'assistant', ...serverAnswer},
        },
        currentId: 'a',
        updatedAt: 300,
      ),
      local: local,
      base: 200,
      chatEnvelopeDirty: envelopeDirty,
      dirtyMessageIds: const {},
    );

    MessageRowData answer(ChatMergeResult result) =>
        result.merged.messages.singleWhere((m) => m.id == 'a');

    test('is kept through a fast-forward, which takes the rest from the '
        'server', () {
      final result = pull({'content': '', 'done': false});

      check(result.outcome).equals(MergeOutcome.fastForward);
      check(result.mustPush).isFalse();
      check(answer(result).content).equals('The top one');
      check(answer(result).payload['done']).equals(true);
      check(result.merged.chat.title).equals('Shelves');
    });

    test('is kept through a three-way', () {
      final result = pull({'content': '', 'done': false}, envelopeDirty: true);

      check(result.outcome).equals(MergeOutcome.threeWay);
      check(answer(result).content).equals('The top one');
      check(answer(result).payload['done']).equals(true);
    });

    Map<String, dynamic> blocks(String text) => {
      'output': [
        {
          'type': 'message',
          'content': [
            {'type': 'output_text', 'text': text},
          ],
        },
      ],
    };

    test('keeps the follow-ups told of it here for its words alone', () {
      ChatRows copy(String content, [String? asks, String? inBlocks]) => pull({
        'content': content,
        'done': true,
        'more': {
          if (asks != null) 'followUps': [asks],
          if (inBlocks != null) ...blocks(inBlocks),
        },
      }).merged;
      Object? after(ChatRows server, [ChatRows? local]) =>
          withAnswersFinishedHere(
            server,
            (local ?? copy('The top one', 'Why?')).messages,
          ).messages.singleWhere((m) => m.id == 'a').payload['followUps'];
      check('${after(copy('The top one'))}').equals('[Why?]');
      check('${after(copy('The top one', 'Who?'))}').equals('[Who?]');
      check(after(copy('The cellar'))).isNull();
      final inBlocks = copy('', 'Why?', 'The top one');
      check(after(copy('', null, 'The cellar'), inBlocks)).isNull();
      final thought = copy('<details type="reasoning" done="true" duration="3">'
          '\n<summary>Thought</summary>\n> Hm\n</details>\nThe top one', 'Why?');
      check('${after(copy('', null, 'The top one'), thought)}').equals('[Why?]');
    });

    // The words of one can be in its blocks alone, or it is a picture.
    const picture = {
      'files': [
        {'type': 'image', 'url': '/api/v1/files/shelf/content'},
      ],
    };
    const failed = {
      'error': {'content': 'The model is busy.'},
    };
    const sources = {
      'sources': [
        {
          'source': {'name': 'Shelf list'},
        },
      ],
    };
    for (final (what, holds, copy, kept)
        in <(String, Map<String, dynamic>, Map<String, dynamic>, bool)>[
          ('blocks', blocks('The top one'), {'done': true}, true),
          ('blocks', blocks('The top one'), {'done': false}, true),
          ('a picture', picture, {'done': true}, true),
          ('a picture', picture, {'done': false}, true),
          ('an error', failed, {'done': true}, true),
          ('an error', failed, {'done': false}, true),
          ('sources', sources, {'done': true}, true),
          (
            'an error of an end that is only guessed',
            {
              ...failed,
              'metadata': {'endUnknown': true},
            },
            {'done': true},
            false,
          ),
          ('blocks with nothing in them', blocks(''), {'done': true}, false),
          (
            'less in its blocks',
            blocks('The top'),
            {'done': false, 'more': blocks('The top one, or')},
            false,
          ),
        ]) {
      test('that is only $what ${kept ? 'is kept over' : 'gives way to'} a copy '
          '${copy['done'] == true ? '' : 'not '}finished, without a text', () {
        ChatRows rows(Map<String, dynamic> answer, int at) => rowsFor(
          chatId: 'c',
          messages: {
            'q': {'role': 'user', 'content': 'Which shelf?'},
            'a': {
              'parentId': 'q',
              'role': 'assistant',
              'content': '',
              ...answer,
            },
          },
          currentId: 'a',
          updatedAt: at,
        );
        final result = mergeChat(
          server: rows(copy, 300),
          local: rows({'done': true, 'more': holds}, 200),
          base: 200,
          chatEnvelopeDirty: false,
          dirtyMessageIds: const {},
        );
        final MessageRowData(:payload) = answer(result);
        final from = kept ? holds : copy['more'] as Map<String, dynamic>?;
        check(payload['done']).equals(kept || copy['done'] == true);
        check(jsonEncode(payload['output'])).equals(jsonEncode(from?['output']));
        for (final part in ['files', 'error', 'sources']) {
          check(jsonEncode(payload[part])).equals(jsonEncode(from?[part]));
        }
      });
    }

    // An unfinished copy only says how far the server was: it counts where it
    // holds more. A finished one is the answer, as a filter or somebody left
    // it, but for one without anything, which is what a server is left with
    // that could not save the answer.
    for (final (what, copy, taken) in <(String, Map<String, dynamic>, bool)>[
      ('unfinished, longer', {'content': 'The top one, or', 'done': false}, true),
      ('unfinished, its first half', {'content': 'The top', 'done': false}, false),
      ('unfinished, as long', {'content': 'The top one', 'done': false}, false),
      (
        'unfinished, its first half in blocks',
        {'content': '', 'done': false, 'more': blocks('The top')},
        false,
      ),
      // An old chat's, whose answers say nothing of it.
      ('shorter, not said to be unfinished', {'content': 'The top'}, true),
      ('finished', {'content': 'The middle one', 'done': true}, true),
      ('finished, its first half', {'content': 'The top', 'done': true}, true),
      ('finished, empty', {'content': '', 'done': true}, false),
      (
        'finished, emptied by a filter or an edit',
        {
          'content': '',
          'done': true,
          'more': {'originalContent': 'The top one'},
        },
        true,
      ),
      (
        'finished, its blocks emptied',
        {'content': '', 'done': true, 'more': blocks('')},
        true,
      ),
      (
        'finished, a file without words',
        {
          'content': '',
          'done': true,
          'more': {
            'files': [
              {'type': 'image', 'url': '/api/v1/files/shelf/content'},
            ],
          },
        },
        true,
      ),
      (
        'finished, with an error',
        {
          'content': '',
          'done': true,
          'more': {
            'error': {'content': 'No such shelf.'},
          },
        },
        true,
      ),
    ]) {
      for (final edited in [false, true]) {
        test('${taken ? 'gives way to' : 'is kept over'} a copy: $what'
            '${edited ? ', in a chat changed here' : ''}', () {
          final kept = answer(pull(copy, envelopeDirty: edited));
          if (taken) {
            check(kept.content).equals(copy['content'] as String);
            check(kept.payload['done']).equals(copy['done']);
          } else {
            check(kept.content).equals('The top one');
            check(kept.payload['done']).equals(true);
          }
        });
      }
    }

    for (final (what, more, taken) in [
      ('empty', const <String, dynamic>{}, false),
      (
        'with structured output',
        const {
          'output': [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'The middle one'},
              ],
            },
          ],
        },
        true,
      ),
      (
        'with a file',
        const {
          'files': [
            {'type': 'image', 'url': '/api/v1/files/shelf/content'},
          ],
        },
        true,
      ),
      (
        'with an error',
        const {
          'error': {'content': 'No such shelf.'},
        },
        true,
      ),
    ]) {
      test('one refused here ${taken ? 'gives way to' : 'is kept over'} an '
          'unfinished copy without text, $what', () {
        final result = mergeChat(
          server: rowsFor(
            chatId: 'c',
            messages: {
              'a': {
                'role': 'assistant',
                'content': '',
                'done': false,
                'more': more,
              },
            },
            currentId: 'a',
            updatedAt: 300,
          ),
          local: rowsFor(
            chatId: 'c',
            messages: {
              'a': {
                'role': 'assistant',
                'content': '',
                'done': true,
                'more': {
                  'error': {'content': 'This model is not yours to ask.'},
                  'metadata': {'completionRefused': true},
                },
              },
            },
            currentId: 'a',
            updatedAt: 200,
          ),
          base: 200,
          chatEnvelopeDirty: false,
          dirtyMessageIds: const {},
        );

        check(answer(result).payload['done']).equals(!taken);
        check(answer(result).payload.containsKey('metadata')).equals(!taken);
      });
    }

    // Macroscope 4651764897.
    test('sits where the server has it, a parent the server no longer names '
        'included', () {
      final result = mergeChat(
        server: rowsFor(
          chatId: 'c',
          messages: {
            'a': {
              'role': 'assistant',
              'content': '',
              'done': false,
              'omitParentId': true,
            },
          },
          currentId: 'a',
          updatedAt: 300,
        ),
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {},
      );

      check(answer(result).content).equals('The top one');
      check(answer(result).parentId).isNull();
      final messages =
          (ChatBlobMapper.rowsToBlob(result.merged)['history']
                  as Map<String, dynamic>)['messages']
              as Map<String, dynamic>;
      check((messages['a'] as Map<String, dynamic>)['parentId']).isNull();
    });
  });

  group('three-way (§7.4 case 3)', () {
    test('both edited, DIFFERENT messages: union keeps both sides', () {
      // Base tree m1 -> m2. Server added m3 (child of m2). Local added a dirty
      // m4 (child of m2).
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
          'm3': {'parentId': 'm2', 'role': 'user'},
        },
        currentId: 'm3',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
          'm4': {'parentId': 'm2', 'role': 'user'},
        },
        currentId: 'm4',
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'m4'},
      );

      check(result.outcome).equals(MergeOutcome.threeWay);
      check(result.mustPush).isTrue();
      check(result.newServerUpdatedAt).equals(200); // base UNCHANGED
      check(idsOf(result.merged)).unorderedEquals(['m1', 'm2', 'm3', 'm4']);
      // childrenIds of m2 rebuilt to include BOTH new children.
      check(childrenOf(result.merged, 'm2')).unorderedEquals(['m3', 'm4']);
      // Only m4 survived from the dirty-local side.
      check(result.dirtyMessageIds).unorderedEquals(['m4']);
    });

    test('both edited SAME message: dirty local wins, else server wins', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user', 'content': 'SERVER edit'},
          'm2': {'parentId': 'm1', 'role': 'assistant', 'content': 'srv-m2'},
        },
        currentId: 'm2',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user', 'content': 'LOCAL edit'},
          'm2': {'parentId': 'm1', 'role': 'assistant', 'content': 'loc-m2'},
        },
        currentId: 'm2',
        updatedAt: 250,
      );

      // m1 is locally dirty → local wins; m2 is not dirty → server wins.
      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'m1'},
      );

      final m1 = result.merged.messages.firstWhere((m) => m.id == 'm1');
      final m2 = result.merged.messages.firstWhere((m) => m.id == 'm2');
      check(m1.content).equals('LOCAL edit');
      check(m2.content).equals('srv-m2');
      check(result.dirtyMessageIds).unorderedEquals(['m1']);
    });

    test('local-only NEW message is kept (dirty)', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
        },
        currentId: 'm1',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'mLocal': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'mLocal',
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'mLocal'},
      );

      check(idsOf(result.merged)).unorderedEquals(['m1', 'mLocal']);
      check(childrenOf(result.merged, 'm1')).deepEquals(['mLocal']);
      check(result.dirtyMessageIds).unorderedEquals(['mLocal']);
    });

    test('remotely-deleted message: non-dirty local DROPS', () {
      // Server removed m2 (no longer present). Local still has it but it is
      // NOT dirty → it was remotely deleted → drop.
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
        },
        currentId: 'm1',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
          'm3local': {'parentId': 'm1', 'role': 'user'},
        },
        currentId: 'm2',
        updatedAt: 250,
      );

      // m3local is dirty (locally new) so it stays; m2 is not dirty so it drops.
      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'m3local'},
      );

      check(idsOf(result.merged)).unorderedEquals(['m1', 'm3local']);
      check(idsOf(result.merged)).not((m) => m.contains('m2'));
      check(childrenOf(result.merged, 'm1')).deepEquals(['m3local']);
    });

    test('remotely-deleted message: DIRTY local is KEPT', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
        },
        currentId: 'm1',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2dirty': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'm2dirty',
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'m2dirty'},
      );

      check(idsOf(result.merged)).unorderedEquals(['m1', 'm2dirty']);
      check(result.dirtyMessageIds).unorderedEquals(['m2dirty']);
    });

    test('branch divergence: childrenIds rebuilt from parentId only', () {
      // Server reparented: m3 now child of m1. Local kept m3 child of m2 but
      // it is non-dirty → server payload wins → derived childrenIds follow the
      // surviving (server) parentId, NOT a merged childrenIds list.
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
          'm3': {'parentId': 'm1', 'role': 'user'},
        },
        currentId: 'm3',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
          'm3': {'parentId': 'm2', 'role': 'user'},
          'mNew': {'parentId': 'm1', 'role': 'user'},
        },
        currentId: 'mNew',
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'mNew'},
      );

      // m3 took the server payload (parentId m1). m1's derived children are
      // m2, m3 and mNew (the dirty local addition).
      check(childrenOf(result.merged, 'm1'))
          .unorderedEquals(['m2', 'm3', 'mNew']);
      check(childrenOf(result.merged, 'm2')).isEmpty();
      // tree-consistent against the rebuilt blob.
      check(
        ChatBlobMapper.treeIsConsistent(
          ChatBlobMapper.rowsToBlob(result.merged),
        ),
      ).isTrue();
    });

    test('currentId divergence: local wins when a local message is dirty', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'm2',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
          'm3': {'parentId': 'm2', 'role': 'user'},
        },
        currentId: 'm3',
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'m3'},
      );

      check(result.merged.chat.currentMessageId).equals('m3');
    });

    test('currentId divergence: server wins when no local message is dirty', () {
      // Only the envelope is dirty (e.g. a title edit); messages match server.
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'm2',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'm1',
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: true,
        dirtyMessageIds: const {},
      );

      check(result.merged.chat.currentMessageId).equals('m2');
    });

    test(
      'currentId clamp: chosen id not in survivors falls back to server',
      () {
        // Local current points at a message the merge drops (non-dirty,
        // remotely-deleted). Falls back to server's currentId.
        final server = rowsFor(
          chatId: 'c',
          messages: {
            'm1': {'role': 'user'},
          },
          currentId: 'm1',
          updatedAt: 300,
        );
        final local = rowsFor(
          chatId: 'c',
          messages: {
            'm1': {'role': 'user'},
            'mGone': {'parentId': 'm1', 'role': 'assistant'},
            'mDirty': {'parentId': 'm1', 'role': 'user'},
          },
          currentId: 'mGone',
          updatedAt: 250,
        );

        // mDirty is dirty so preferLocalCurrent is true, but local current
        // (mGone) is dropped → clamp to server's m1.
        final result = mergeChat(
          server: server,
          local: local,
          base: 200,
          chatEnvelopeDirty: false,
          dirtyMessageIds: const {'mDirty'},
        );

        check(idsOf(result.merged)).unorderedEquals(['m1', 'mDirty']);
        check(result.merged.chat.currentMessageId).equals('m1');
      },
    );

    test('currentId deepest-leaf fallback is cycle guarded', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'a': {'parentId': 'b'},
          'b': {'parentId': 'a'},
        },
        currentId: 'missing-server-current',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'a': {'parentId': 'b', 'content': 'dirty local'},
          'b': {'parentId': 'a'},
        },
        currentId: 'missing-local-current',
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'a'},
      );

      check(idsOf(result.merged)).unorderedEquals(['a', 'b']);
      check(result.merged.chat.currentMessageId).equals('a');
    });

    test('currentId null falls back to deepest leaf after server fallback', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
        },
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant', 'content': 'dirty'},
        },
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'m2'},
      );

      check(result.merged.chat.currentMessageId).equals('m2');
    });

    test('server currentId null also falls back to deepest leaf', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
        },
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'm1',
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: true,
        dirtyMessageIds: const {},
      );

      check(result.merged.chat.currentMessageId).equals('m2');
    });
  });

  group('metadata LWW (§7.4 d)', () {
    test('chatEnvelopeDirty=true → local title/folder/pinned/archived win', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'm2',
        title: 'Server Title',
        folderId: 'srv-folder',
        pinned: false,
        archived: false,
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'm2',
        title: 'Local Title',
        folderId: 'loc-folder',
        pinned: true,
        archived: true,
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: true,
        dirtyMessageIds: const {},
      );

      check(result.merged.chat.title).equals('Local Title');
      check(result.merged.chat.folderId).equals('loc-folder');
      check(result.merged.chat.pinned).isTrue();
      check(result.merged.chat.archived).isTrue();
    });

    test(
      'chatEnvelopeDirty=false → server envelope wins (message dirty only)',
      () {
        final server = rowsFor(
          chatId: 'c',
          messages: {
            'm1': {'role': 'user'},
          },
          currentId: 'm1',
          title: 'Server Title',
          folderId: 'srv-folder',
          pinned: true,
          updatedAt: 300,
        );
        final local = rowsFor(
          chatId: 'c',
          messages: {
            'm1': {'role': 'user'},
            'mDirty': {'parentId': 'm1', 'role': 'assistant'},
          },
          currentId: 'mDirty',
          title: 'Local Title',
          folderId: 'loc-folder',
          pinned: false,
          updatedAt: 250,
        );

        final result = mergeChat(
          server: server,
          local: local,
          base: 200,
          chatEnvelopeDirty: false,
          dirtyMessageIds: const {'mDirty'},
        );

        check(result.merged.chat.title).equals('Server Title');
        check(result.merged.chat.folderId).equals('srv-folder');
        check(result.merged.chat.pinned).isTrue();
      },
    );
  });

  group('rawExtra preservation (§7.4 e)', () {
    test('server rawExtra and blob bookkeeping are taken wholesale', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
        },
        currentId: 'm1',
        updatedAt: 300,
        extra: {
          'models': ['srv-model'],
          'params': {'temp': 0.9},
          'unknownFutureKey': 'from-server',
        },
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'mDirty': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'mDirty',
        updatedAt: 250,
        extra: {
          'models': ['local-model'],
          'unknownFutureKey': 'from-local',
        },
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'mDirty'},
      );

      check(result.merged.chat.rawExtra['models'] as List)
          .deepEquals(['srv-model']);
      check(result.merged.chat.rawExtra['params'] as Map)
          .deepEquals({'temp': 0.9});
      check(result.merged.chat.rawExtra['unknownFutureKey'])
          .equals('from-server');
      check(result.merged.blobHadHistory).equals(server.blobHadHistory);
      check(result.merged.blobHadTitle).equals(server.blobHadTitle);
    });

    // A settings edit marks the envelope dirty. A completion that lands on the
    // server first bumps its clock, so the next pull is a three-way merge: the
    // edit must not be replaced by the params the edit was made over.
    ChatMergeResult mergeAfterLocalSettingsEdit({
      required bool envelopeDirty,
      required Map<String, dynamic> localExtra,
      bool paramsEdited = false,
    }) {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'mAnswer': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'mAnswer',
        updatedAt: 300,
        extra: {
          'params': {'temperature': 0.9, 'seed': 1},
          'unknownFutureKey': 'from-server',
        },
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'mDirty': {'parentId': 'm1', 'role': 'user'},
        },
        currentId: 'mDirty',
        updatedAt: 250,
        extra: localExtra,
      );
      return mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: envelopeDirty,
        dirtyMessageIds: const {'mDirty'},
        localParamsEdited: paramsEdited,
      );
    }

    test(
      'a pending params edit keeps its locally edited params through a three-way',
      () {
        final result = mergeAfterLocalSettingsEdit(
          envelopeDirty: true,
          paramsEdited: true,
          localExtra: {
            'params': {'temperature': 0.1, 'system': ''},
          },
        );

        check(result.merged.chat.rawExtra['params'] as Map)
            .deepEquals({'temperature': 0.1, 'system': ''});
        // Everything else in the envelope is still the server's.
        check(result.merged.chat.rawExtra['unknownFutureKey'])
            .equals('from-server');
      },
    );

    test(
      'a dirty envelope with no params-edit evidence takes the server\'s params',
      () {
        // The envelope is dirty for another reason (a title, a folder): the
        // local params are only the copy this client last pulled.
        final result = mergeAfterLocalSettingsEdit(
          envelopeDirty: true,
          localExtra: {
            'params': {'temperature': 0.1},
          },
        );

        check(result.merged.chat.rawExtra['params'] as Map)
            .deepEquals({'temperature': 0.9, 'seed': 1});
      },
    );

    test(
      'a dirty envelope that never had params leaves the server\'s alone',
      () {
        final result = mergeAfterLocalSettingsEdit(
          envelopeDirty: true,
          paramsEdited: true,
          localExtra: const {},
        );

        check(result.merged.chat.rawExtra['params'] as Map)
            .deepEquals({'temperature': 0.9, 'seed': 1});
      },
    );

    test('a clean envelope still takes the server\'s params', () {
      final result = mergeAfterLocalSettingsEdit(
        envelopeDirty: false,
        paramsEdited: true,
        localExtra: {
          'params': {'temperature': 0.1},
        },
      );

      check(result.merged.chat.rawExtra['params'] as Map)
          .deepEquals({'temperature': 0.9, 'seed': 1});
    });
  });

  group('explicit branch choice', () {
    // Another client answered again under the same question, so the server's
    // active leaf is its new answer. This client picked the earlier answer and
    // has not pushed yet. Nothing in either message set is dirty: the choice is
    // only the envelope's currentId.
    ChatMergeResult mergeAfterLocalBranchChoice({
      required bool envelopeDirty,
      required bool branchChosen,
      Set<String> dirtyMessageIds = const {},
      String localCurrentId = 'a1',
      String? title,
    }) {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'u1': {'role': 'user'},
          'a1': {'parentId': 'u1', 'role': 'assistant', 'content': 'old'},
          'a2': {'parentId': 'u1', 'role': 'assistant', 'content': 'new'},
        },
        currentId: 'a2',
        title: 'Server title',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'u1': {'role': 'user'},
          'a1': {'parentId': 'u1', 'role': 'assistant', 'content': 'old'},
        },
        currentId: localCurrentId,
        title: title ?? 'Server title',
        updatedAt: 250,
      );
      return mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: envelopeDirty,
        dirtyMessageIds: dirtyMessageIds,
        localBranchChosen: branchChosen,
      );
    }

    test('a pending branch choice keeps its leaf through a three-way', () {
      final result = mergeAfterLocalBranchChoice(
        envelopeDirty: true,
        branchChosen: true,
      );

      check(result.outcome).equals(MergeOutcome.threeWay);
      check(result.merged.chat.currentMessageId).equals('a1');
      check(result.mustPush).isTrue();
      // The server's other answer is not lost, and no message became dirty.
      check(idsOf(result.merged)).unorderedEquals(['u1', 'a1', 'a2']);
      check(result.dirtyMessageIds).isEmpty();
      check(childrenOf(result.merged, 'u1')).unorderedEquals(['a1', 'a2']);
    });

    test('a dirty envelope with no branch evidence takes the server\'s leaf', () {
      // The envelope is dirty for another reason, here a title: the local
      // currentId is only the leaf this client last pulled.
      final result = mergeAfterLocalBranchChoice(
        envelopeDirty: true,
        branchChosen: false,
        title: 'Renamed offline',
      );

      check(result.merged.chat.title).equals('Renamed offline');
      check(result.merged.chat.currentMessageId).equals('a2');
      check(result.dirtyMessageIds).isEmpty();
    });

    test('a clean envelope fast-forwards even with stale evidence', () {
      final result = mergeAfterLocalBranchChoice(
        envelopeDirty: false,
        branchChosen: true,
      );

      check(result.outcome).equals(MergeOutcome.fastForward);
      check(result.merged.chat.currentMessageId).equals('a2');
    });

    test('a chosen leaf the server deleted falls back to the server\'s', () {
      final result = mergeAfterLocalBranchChoice(
        envelopeDirty: true,
        branchChosen: true,
        localCurrentId: 'gone',
      );

      check(result.merged.chat.currentMessageId).equals('a2');
    });

    test('a dirty message still wins the leaf with no branch evidence', () {
      final result = mergeAfterLocalBranchChoice(
        envelopeDirty: true,
        branchChosen: false,
        dirtyMessageIds: const {'a1'},
      );

      check(result.merged.chat.currentMessageId).equals('a1');
      check(result.dirtyMessageIds).unorderedEquals(['a1']);
    });
  });

  group('idempotence and "never drops a dirty message"', () {
    test('merge(merge(x)) == merge(x): re-pull of same S is a no-op', () {
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'm2',
        updatedAt: 300,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
          'mDirty': {'parentId': 'm2', 'role': 'user'},
        },
        currentId: 'mDirty',
        updatedAt: 250,
      );

      final first = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'mDirty'},
      );
      check(first.outcome).equals(MergeOutcome.threeWay);
      check(first.newServerUpdatedAt).equals(200);

      // Re-pull the SAME server blob. The three-way result is now the local
      // side, base is still 200 (B unchanged on three-way), so S.updatedAt
      // (300) > base (200) and the dirty set still holds → another three-way
      // that reproduces the identical survivor set + dirty set.
      final second = mergeChat(
        server: server,
        local: first.merged,
        base: first.newServerUpdatedAt,
        chatEnvelopeDirty: false,
        dirtyMessageIds: first.dirtyMessageIds,
      );

      check(idsOf(second.merged)).unorderedEquals(idsOf(first.merged).toList());
      check(second.dirtyMessageIds)
          .unorderedEquals(first.dirtyMessageIds.toList());
      check(second.merged.chat.currentMessageId)
          .equals(first.merged.chat.currentMessageId);
      check(second.mustPush).isTrue();
      check(second.newServerUpdatedAt).equals(200);
      check(childrenOf(second.merged, 'm2'))
          .unorderedEquals(childrenOf(first.merged, 'm2'));
    });

    test('overlap-window re-merge after B advances (push landed) is a no-op', () {
      // After a three-way push succeeds, B advances to the response
      // updated_at (== S.updatedAt here). A re-pull within the 5s window of the
      // SAME S now hits case 1 (S.updatedAt == base) → noRemoteChange.
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'mDirty': {'parentId': 'm1', 'role': 'assistant'},
        },
        currentId: 'mDirty',
        updatedAt: 300,
      );
      final local = server; // local now matches the pushed state

      final result = mergeChat(
        server: server,
        local: local,
        base: 300,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {},
      );

      check(result.outcome).equals(MergeOutcome.noRemoteChange);
      check(result.mustPush).isFalse();
      check(identical(result.merged, local)).isTrue();
    });

    test('a dirty message is NEVER dropped, even under heavy server churn', () {
      // Server replaced the entire tree; only the dirty local message has no
      // server counterpart. It must survive.
      final server = rowsFor(
        chatId: 'c',
        messages: {
          's1': {'role': 'user'},
          's2': {'parentId': 's1', 'role': 'assistant'},
        },
        currentId: 's2',
        updatedAt: 400,
      );
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'old1': {'role': 'user'},
          'dirtyKeep': {'parentId': 'old1', 'role': 'assistant'},
        },
        currentId: 'dirtyKeep',
        updatedAt: 250,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'dirtyKeep'},
      );

      check(idsOf(result.merged)).contains('dirtyKeep');
      check(result.dirtyMessageIds).contains('dirtyKeep');
      // old1 (non-dirty, remotely gone) is dropped; server tree comes in.
      check(idsOf(result.merged)).unorderedEquals(['s1', 's2', 'dirtyKeep']);
    });

    test('three-way re-parents a surviving dirty descendant when a CLEAN '
        'ancestor is remotely deleted (no dangling parentId)', () {
      // Server kept only the root m1 (it deleted the clean middle m2).
      final server = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
        },
        currentId: 'm1',
        updatedAt: 250,
      );
      // Local: m1 → m2 (clean) → m3 (locally composed, dirty).
      final local = rowsFor(
        chatId: 'c',
        messages: {
          'm1': {'role': 'user'},
          'm2': {'parentId': 'm1', 'role': 'assistant'},
          'm3': {'parentId': 'm2', 'role': 'user'},
        },
        currentId: 'm3',
        updatedAt: 300,
      );

      final result = mergeChat(
        server: server,
        local: local,
        base: 200,
        chatEnvelopeDirty: false,
        dirtyMessageIds: const {'m3'},
      );

      // m2 (clean, remotely deleted) drops; m3 (dirty) survives.
      check(idsOf(result.merged)).unorderedEquals(['m1', 'm3']);
      // m3's dropped parent m2 is walked up to the nearest survivor, m1.
      final m3 = result.merged.messages.firstWhere((m) => m.id == 'm3');
      check(m3.parentId).equals('m1');
      check(m3.payload['parentId']).equals('m1');
      check(childrenOf(result.merged, 'm1')).contains('m3');
      // The rebuilt tree is fully connected (no dangling parentId).
      check(
        ChatBlobMapper.treeIsConsistent(
          ChatBlobMapper.rowsToBlob(result.merged),
        ),
      ).isTrue();
    });
  });
}
