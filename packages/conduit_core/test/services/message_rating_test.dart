import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/message_rating.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

class _Api extends Mock implements ApiService {}

/// A chat in Open WebUI's shape: one question with two answers, the second
/// also in the flat list older clients read.
Map<String, dynamic> _chat({
  Map<String, dynamic>? answerExtra,
  bool answerDone = true,
}) => {
  'id': 'c1',
  'title': 'T',
  'chat': {
    'history': {
      'currentId': 'a2',
      'messages': {
        'q': {
          'id': 'q',
          'role': 'user',
          'parentId': null,
          'childrenIds': ['a1', 'a2'],
        },
        'a1': {'id': 'a1', 'role': 'assistant', 'parentId': 'q', 'model': 'm1'},
        'a2': {
          'id': 'a2',
          'role': 'assistant',
          'parentId': 'q',
          'model': 'm2',
          'done': answerDone,
          ...?answerExtra,
        },
      },
    },
    'messages': [
      {'id': 'q', 'role': 'user'},
      {'id': 'a2', 'role': 'assistant', ...?answerExtra},
    ],
  },
};

Map<String, dynamic> _copy(Map<String, dynamic> value) =>
    jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

/// The server's copy of chat `c1`: reads answer what was last written, and
/// a write keeps an assistant answer the server holds as unfinished, as Open
/// WebUI 0.13.4's `update_chat_by_id` does. Its keys go over the stored chat's;
/// from 0.10.0 on (not 0.9.6) the messages it leaves out stay.
class _Server {
  _Server(this.chat, {this.version});

  Map<String, dynamic> chat;
  int reads = 0;

  /// What `/api/config` says; an [Exception] is a config that can't be read.
  final Object? version;
  bool get _merges => version == '0.10.0' || version == '0.14.3';

  /// The chat bodies written, as they came.
  final writes = <Map<String, dynamic>>[];

  /// Runs once a chat was read for a write, before that write arrives.
  void Function(Map<String, dynamic> chat)? beforeWrite;

  /// Runs before each read is answered (another client's change).
  void Function(Map<String, dynamic> chat, int read)? meanwhile;

  Map<String, dynamic> answer(String id) =>
      Map<String, dynamic>.from(messagesOf(chat)[id] as Map);

  Map<String, dynamic> flat(String id) => Map<String, dynamic>.from(
    ((chat['chat'] as Map)['messages'] as List).cast<Map>().firstWhere(
      (m) => m['id'] == id,
    ),
  );

  static Map messagesOf(Map<String, dynamic> chat) =>
      ((chat['chat'] as Map)['history'] as Map)['messages'] as Map;

  void serve(_Api api) {
    when(() => api.getBackendConfig(withAudio: false)).thenAnswer(
      (_) async => version is Exception
          ? throw version!
          : BackendConfig.fromJson({'version': version}),
    );
    when(() => api.getChatRaw('c1')).thenAnswer((_) async {
      final read = reads++;
      meanwhile?.call(chat, read);
      return _copy(chat);
    });
    when(() => api.updateChatRaw('c1', any())).thenAnswer((call) async {
      final incoming = _copy(
        call.positionalArguments[1] as Map<String, dynamic>,
      );
      writes.add(_copy(incoming));
      beforeWrite?.call(chat);
      final stored = messagesOf(chat);
      final messages = {
        if (_merges) ...stored,
        ...(incoming['history'] as Map)['messages'] as Map,
      };
      incoming['history'] = {
        if (_merges) ...(chat['chat'] as Map)['history'] as Map,
        ...incoming['history'] as Map,
        'messages': messages,
      };
      for (final entry in stored.entries) {
        final m = entry.value as Map;
        if (m['role'] == 'assistant' && m['done'] == false) {
          messages[entry.key] = m;
        }
      }
      chat = {
        ...chat,
        'chat': {...chat['chat'] as Map, ...incoming},
      };
      return <String, dynamic>{};
    });
  }
}

void main() {
  for (final version in ['0.9.6', '0.14.3']) {
    group('on Open WebUI $version', () => _ratings(version));
  }

  group('a rating', () {
    Future<_Server> rated(
      Object? version, {
      void Function(Map<String, dynamic> chat)? beforeWrite,
    }) async {
      final api = _Api();
      final server = _Server(
        _chat(answerExtra: {'content': 'Two spoons', 'sources': <Object?>[]}),
        version: version,
      )..beforeWrite = beforeWrite;
      server.serve(api);
      when(() => api.createFeedback(any()))
          .thenAnswer((_) async => <String, dynamic>{'id': 'fb1'});
      await MessageRating(api).rate(chatId: 'c1', messageId: 'a2', rating: 1);
      return server;
    }

    for (final version in <Object?>[
      null,
      '',
      'dev',
      14,
      '0.9.6',
      '0.9.6-custom',
      '0.10.0-dev',
      '0.14.3-custom',
      '0.14',
      Exception('no config'),
    ]) {
      test('sends the whole chat to a server that says $version', () async {
        final server = await rated(version);
        final sent = server.writes.single;
        expect((sent['history'] as Map)['currentId'], 'a2');
        expect(((sent['history'] as Map)['messages'] as Map).keys, [
          'q',
          'a1',
          'a2',
        ]);
        expect(_Server.messagesOf(server.chat).keys, ['q', 'a1', 'a2']);
        expect(server.answer('a2')['feedbackId'], 'fb1');
      });
    }

    for (final version in ['0.10.0', '0.14.3']) {
      test(
        'sends the rated message alone, whole, to Open WebUI $version, and a '
        'message deleted meanwhile stays deleted',
        () async {
          final server = await rated(
            version,
            beforeWrite: (chat) => _Server.messagesOf(chat).remove('a1'),
          );
          expect(server.writes, [
            {
              'history': {
                'messages': {
                  'a2': {
                    'id': 'a2',
                    'role': 'assistant',
                    'parentId': 'q',
                    'model': 'm2',
                    'done': true,
                    'content': 'Two spoons',
                    'sources': <Object?>[],
                    'annotation': {
                      'rating': 1,
                      'reason': null,
                      'details': null,
                    },
                    'feedbackId': 'fb1',
                  },
                },
              },
            },
          ]);
          expect(_Server.messagesOf(server.chat).keys, ['q', 'a2']);
        },
      );
    }

    test('goes by the version of its own account\'s server', () async {
      expect((await rated('0.14.3')).writes.single.keys, ['history']);
      expect((await rated('0.9.6')).writes.single, contains('messages'));
    });

    test('sends the whole chat when the version does not come', () {
      fakeAsync((async) {
        final api = _Api();
        final server = _Server(_chat(), version: '0.14.3')..serve(api);
        when(() => api.getBackendConfig(withAudio: false))
            .thenAnswer((_) => Completer<BackendConfig?>().future);
        when(() => api.createFeedback(any()))
            .thenAnswer((_) async => <String, dynamic>{'id': 'fb1'});
        MessageRating(api).rate(chatId: 'c1', messageId: 'a2', rating: 1);
        async.elapse(const Duration(seconds: 5));
        expect(server.writes.single, contains('messages'));
      });
    });
  });
}

void _ratings(String version) {
  late _Api api;

  setUp(() => api = _Api());

  _Server serve(Map<String, dynamic> chat) =>
      _Server(chat, version: version)..serve(api);

  test('files an evaluation and records it on the message, with a score, a '
      'reason and a comment', () async {
    final server = serve(_chat());
    Map<String, dynamic>? filed;
    when(() => api.createFeedback(any())).thenAnswer((call) async {
      filed = call.positionalArguments.single as Map<String, dynamic>;
      return <String, dynamic>{'id': 'fb1'};
    });

    await MessageRating(api).rate(
      chatId: 'c1',
      messageId: 'a2',
      rating: 1,
      details: const MessageRatingDetails(
        score: 8,
        reason: 'thorough_explanation',
        comment: 'Clear steps',
      ),
    );

    expect(filed!['type'], 'rating');
    final data = filed!['data'] as Map<String, dynamic>;
    expect(data['rating'], 1);
    expect(data['model_id'], 'm2');
    expect(data['sibling_model_ids'], ['m1']);
    expect(data['reason'], 'thorough_explanation');
    expect(data['comment'], 'Clear steps');
    expect(data['details'], {'rating': 8});
    final meta = filed!['meta'] as Map<String, dynamic>;
    expect(meta['message_index'], 2);
    expect(meta['chat_id'], 'c1');

    final message = server.answer('a2');
    final annotation = message['annotation'] as Map;
    expect(annotation['rating'], 1);
    expect(annotation['reason'], 'thorough_explanation');
    expect(annotation['comment'], 'Clear steps');
    expect(annotation['details'], {'rating': 8});
    expect(message['feedbackId'], 'fb1');
    // The flat list too, where the whole chat is sent.
    if (version == '0.9.6') expect(server.flat('a2')['feedbackId'], 'fb1');
  });

  test('a second rating updates the same evaluation', () async {
    final server = serve(
      _chat(
        answerExtra: {
          'feedbackId': 'fb1',
          'annotation': {'rating': 1, 'reason': 'accurate'},
        },
      ),
    );
    when(() => api.updateFeedback('fb1', any()))
        .thenAnswer((_) async => <String, dynamic>{'id': 'fb1'});

    await MessageRating(api).rate(chatId: 'c1', messageId: 'a2', rating: -1);

    verifyNever(() => api.createFeedback(any()));
    final annotation = server.answer('a2')['annotation'] as Map;
    expect(annotation['rating'], -1);
    // A changed verdict drops the reason given for the old one.
    expect(annotation['reason'], isNull);
  });

  test('a vanished evaluation is filed again', () async {
    final server = serve(_chat(answerExtra: {'feedbackId': 'gone'}));
    when(() => api.updateFeedback('gone', any())).thenAnswer((_) async => null);
    when(() => api.createFeedback(any()))
        .thenAnswer((_) async => <String, dynamic>{'id': 'fb2'});

    await MessageRating(api).rate(chatId: 'c1', messageId: 'a2', rating: 1);

    expect(server.answer('a2')['feedbackId'], 'fb2');
  });

  test('the thumb is kept even when the evaluation is refused', () async {
    final server = serve(_chat());
    when(() => api.createFeedback(any())).thenThrow(StateError('refused'));

    await expectLater(
      MessageRating(api).rate(chatId: 'c1', messageId: 'a2', rating: 1),
      throwsStateError,
    );
    expect((server.answer('a2')['annotation'] as Map)['rating'], 1);
  });

  group('the full rating', () {
    test("a score outside the thumb's half is refused before anything is "
        'read or saved', () async {
      final server = serve(_chat());

      await expectLater(
        MessageRating(api).rate(
          chatId: 'c1',
          messageId: 'a2',
          rating: -1,
          details: const MessageRatingDetails(score: 7),
        ),
        throwsArgumentError,
      );
      expect(server.reads, 0);
    });

    test('reads back what was saved', () async {
      serve(
        _chat(
          answerExtra: {
            'feedbackId': 'fb1',
            'annotation': {
              'rating': -1,
              'reason': 'too_verbose',
              'comment': 'Shorter, please',
              'details': {'rating': 3},
            },
          },
        ),
      );

      final saved = await MessageRating(api)
          .read(chatId: 'c1', messageId: 'a2');

      expect(saved.rating, -1);
      expect(saved.details.score, 3);
      expect(saved.details.reason, 'too_verbose');
      expect(saved.details.comment, 'Shorter, please');
    });

    test('an unrated answer reads as nothing saved', () async {
      serve(_chat());

      final saved = await MessageRating(api)
          .read(chatId: 'c1', messageId: 'a2');

      expect(saved.rating, isNull);
      expect(saved.details.score, isNull);
      expect(saved.details.reason, isNull);
      expect(saved.details.comment, isNull);
    });

    test('removing the rating deletes its evaluation and clears the '
        'message, in the tree and the flat list', () async {
      final deleted = <String>[];
      final server = serve(
        _chat(
          answerExtra: {
            'feedbackId': 'fb1',
            'annotation': {
              'rating': 1,
              'details': {'rating': 9},
            },
          },
        ),
      );
      when(() => api.deleteFeedback(any())).thenAnswer((call) async {
        deleted.add(call.positionalArguments.single as String);
        return true;
      });

      await MessageRating(api).remove(chatId: 'c1', messageId: 'a2');

      expect(deleted, ['fb1']);
      expect(server.answer('a2').containsKey('annotation'), isFalse);
      expect(server.answer('a2').containsKey('feedbackId'), isFalse);
      if (version != '0.9.6') return;
      expect(server.flat('a2').containsKey('annotation'), isFalse);
      expect(server.flat('a2').containsKey('feedbackId'), isFalse);
    });

    test(
      'a refused delete leaves the rating on the message as it was',
      () async {
        final server = serve(
          _chat(
            answerExtra: {
              'feedbackId': 'fb1',
              'annotation': {'rating': 1},
            },
          ),
        );
        when(() => api.feedbackExists('fb1')).thenAnswer((_) async => true);
        when(() => api.deleteFeedback(any())).thenThrow(StateError('refused'));

        await expectLater(
          MessageRating(api).remove(chatId: 'c1', messageId: 'a2'),
          throwsStateError,
        );
        expect(server.answer('a2')['feedbackId'], 'fb1');
        expect(server.answer('a2')['annotation'], {'rating': 1});
      },
    );

    test(
      'a chat that cannot be written keeps its evaluation: the message never '
      'names a deleted one',
      () async {
        final deleted = <String>[];
        serve(
          _chat(
            answerExtra: {
              'feedbackId': 'fb1',
              'annotation': {'rating': 1},
            },
          ),
        );
        when(() => api.updateChatRaw(any(), any()))
            .thenThrow(StateError('chat not saved'));
        when(() => api.deleteFeedback(any())).thenAnswer((call) async {
          deleted.add(call.positionalArguments.single as String);
          return true;
        });

        await expectLater(
          MessageRating(api).remove(chatId: 'c1', messageId: 'a2'),
          throwsStateError,
        );
        expect(deleted, isEmpty);
      },
    );

    test('an answer the server keeps as unfinished keeps its evaluation: the '
        'clear did not land', () async {
      final deleted = <String>[];
      final server = serve(
        _chat(
          answerDone: false,
          answerExtra: {
            'feedbackId': 'fb1',
            'annotation': {'rating': 1},
          },
        ),
      );
      when(() => api.deleteFeedback(any())).thenAnswer((call) async {
        deleted.add(call.positionalArguments.single as String);
        return true;
      });

      await expectLater(
        MessageRating(api).remove(chatId: 'c1', messageId: 'a2'),
        throwsA(isA<RatingNotStored>()),
      );
      expect(deleted, isEmpty);
      expect(server.answer('a2')['feedbackId'], 'fb1');
    });
  });

  test('a read-back that fails after the clear puts the rating back and keeps '
      'its evaluation', () async {
    final deleted = <String>[];
    final server = serve(
      _chat(
        answerExtra: {
          'feedbackId': 'fb1',
          'annotation': {'rating': 1},
        },
      ),
    );
    // Reads: the rating, the clear's own, the read-back (refused), the
    // restore's.
    server.meanwhile = (chat, read) {
      if (read == 2) throw StateError('the server did not answer');
    };
    when(() => api.feedbackExists('fb1')).thenAnswer((_) async => true);
    when(() => api.deleteFeedback(any())).thenAnswer((call) async {
      deleted.add(call.positionalArguments.single as String);
      return true;
    });

    await expectLater(
      MessageRating(api).remove(chatId: 'c1', messageId: 'a2'),
      throwsStateError,
    );
    expect(deleted, isEmpty);
    expect(server.answer('a2')['feedbackId'], 'fb1');
    expect(server.answer('a2')['annotation'], {'rating': 1});
  });

  test('after a failed removal, the next rating updates the same evaluation '
      'and the next removal deletes it', () async {
    final deleted = <String>[];
    final server = serve(
      _chat(
        answerExtra: {
          'feedbackId': 'fb1',
          'annotation': {'rating': 1},
        },
      ),
    );
    var refuse = true;
    when(() => api.feedbackExists('fb1')).thenAnswer((_) async => true);
    when(() => api.deleteFeedback(any())).thenAnswer((call) async {
      if (refuse) throw StateError('refused');
      deleted.add(call.positionalArguments.single as String);
      return true;
    });
    final updated = <String>[];
    when(() => api.updateFeedback(any(), any())).thenAnswer((call) async {
      updated.add(call.positionalArguments.first as String);
      return <String, dynamic>{'id': call.positionalArguments.first};
    });

    await expectLater(
      MessageRating(api).remove(chatId: 'c1', messageId: 'a2'),
      throwsStateError,
    );
    await MessageRating(api).rate(chatId: 'c1', messageId: 'a2', rating: -1);
    expect(updated, ['fb1']);
    expect(server.answer('a2')['feedbackId'], 'fb1');

    refuse = false;
    await MessageRating(api).remove(chatId: 'c1', messageId: 'a2');
    expect(deleted, ['fb1']);
    expect(server.answer('a2').containsKey('feedbackId'), isFalse);
  });

  group('a write changes only this answer, on the chat as it is now', () {
    /// Another client adds message `n1` and edits answer `a1` just before
    /// read number [at] is answered.
    void changedAt(_Server server, int at) {
      server.meanwhile = (chat, read) {
        if (read != at) return;
        final messages = _Server.messagesOf(chat);
        messages['n1'] = {'id': 'n1', 'role': 'user', 'parentId': 'a2'};
        (messages['a1'] as Map)['content'] = 'Edited elsewhere';
      };
    }

    test('a thumb saved after a slow evaluation keeps what changed '
        'meanwhile', () async {
      final server = serve(_chat());
      changedAt(server, 1);
      when(() => api.createFeedback(any()))
          .thenAnswer((_) async => <String, dynamic>{'id': 'fb1'});

      await MessageRating(api).rate(chatId: 'c1', messageId: 'a2', rating: 1);

      expect(server.answer('n1'), isNotEmpty);
      expect(server.answer('a1')['content'], 'Edited elsewhere');
      expect(server.answer('a2')['feedbackId'], 'fb1');
    });

    test(
      'a refused delete puts the thumb back on the chat as it is now',
      () async {
        final server = serve(
          _chat(
            answerExtra: {
              'feedbackId': 'fb1',
              'annotation': {'rating': 1},
            },
          ),
        );
        changedAt(server, 2);
        when(() => api.feedbackExists('fb1')).thenAnswer((_) async => true);
        when(() => api.deleteFeedback(any())).thenThrow(StateError('refused'));

        await expectLater(
          MessageRating(api).remove(chatId: 'c1', messageId: 'a2'),
          throwsStateError,
        );
        expect(server.answer('n1'), isNotEmpty);
        expect(server.answer('a1')['content'], 'Edited elsewhere');
        expect(server.answer('a2')['feedbackId'], 'fb1');
        expect(server.answer('a2')['annotation'], {'rating': 1});
      },
    );
  });

  test('a thumb with no evaluation that the server keeps is reported, not '
      'taken as removed', () async {
    serve(
      _chat(
        answerDone: false,
        answerExtra: {
          'annotation': {'rating': 1},
        },
      ),
    );

    await expectLater(
      MessageRating(api).remove(chatId: 'c1', messageId: 'a2'),
      throwsA(isA<RatingNotStored>()),
    );
  });

  group('a stored message never names an evaluation that is gone', () {
    final rated = {
      'feedbackId': 'fb1',
      'annotation': {'rating': 1},
    };

    test('changes of two answers in one chat run in order: a removal waits '
        'for a rating still saving', () async {
      final server = serve(_chat(answerExtra: rated));
      final filingStarted = Completer<void>();
      final filing = Completer<Map<String, dynamic>>();
      when(() => api.createFeedback(any())).thenAnswer((_) {
        filingStarted.complete();
        return filing.future;
      });
      final deleted = <String>[];
      when(() => api.deleteFeedback(any())).thenAnswer((call) async {
        deleted.add(call.positionalArguments.single as String);
        return true;
      });

      final rating = MessageRating(api)
          .rate(chatId: 'c1', messageId: 'a1', rating: -1);
      await filingStarted.future;
      final removal = MessageRating(api).remove(chatId: 'c1', messageId: 'a2');
      expect(deleted, isEmpty);
      filing.complete(<String, dynamic>{'id': 'fbA'});
      await rating;
      await removal;

      expect(deleted, ['fb1']);
      expect(server.answer('a1')['feedbackId'], 'fbA');
      expect(server.answer('a2').containsKey('feedbackId'), isFalse);
      expect(server.answer('a2').containsKey('annotation'), isFalse);
    });

    for (final (kept, before) in <(String, Map<String, dynamic>?)>[
      ('a rating', null),
      (
        'what was said with the same thumb',
        {
          'feedbackId': 'fb1',
          'annotation': {
            'rating': 1,
            'reason': 'accurate_information',
            'comment': 'Old words',
            'details': {'rating': 7},
          },
        },
      ),
    ]) {
      test('$kept the server keeps out (an unfinished answer) is reported, '
          'not shown as saved', () async {
        serve(_chat(answerDone: false, answerExtra: before));
        when(() => api.createFeedback(any()))
            .thenAnswer((_) async => <String, dynamic>{'id': 'fb1'});
        when(() => api.updateFeedback(any(), any()))
            .thenAnswer((_) async => <String, dynamic>{'id': 'fb1'});

        await expectLater(
          MessageRating(api).rate(
            chatId: 'c1',
            messageId: 'a2',
            rating: 1,
            details: const MessageRatingDetails(
              score: 9,
              reason: 'showcased_creativity',
              comment: 'New words',
            ),
          ),
          throwsA(isA<RatingNotStored>()),
        );
      });
    }

    test('a rating whose chat write fails leaves the answer unrated', () async {
      final server = serve(_chat());
      when(() => api.createFeedback(any()))
          .thenAnswer((_) async => <String, dynamic>{'id': 'fb1'});
      when(() => api.updateChatRaw('c1', any()))
          .thenThrow(StateError('chat not saved'));

      await expectLater(
        MessageRating(api).rate(chatId: 'c1', messageId: 'a2', rating: 1),
        throwsStateError,
      );
      // One evaluation record may stay on the server, named by none.
      expect(server.answer('a2').containsKey('feedbackId'), isFalse);
      expect(server.answer('a2').containsKey('annotation'), isFalse);
    });

    test('a delete whose reply was lost, with the evaluation gone, leaves '
        'the answer unrated', () async {
      final server = serve(_chat(answerExtra: rated));
      when(() => api.deleteFeedback(any())).thenThrow(StateError('no reply'));
      when(() => api.feedbackExists('fb1')).thenAnswer((_) async => false);

      await MessageRating(api).remove(chatId: 'c1', messageId: 'a2');

      expect(server.answer('a2').containsKey('feedbackId'), isFalse);
      expect(server.answer('a2').containsKey('annotation'), isFalse);
    });

    test('a delete whose reply was lost, with the lookup failing too, leaves '
        'the answer unrated', () async {
      final server = serve(_chat(answerExtra: rated));
      when(() => api.deleteFeedback(any())).thenThrow(StateError('no reply'));
      when(() => api.feedbackExists('fb1'))
          .thenThrow(StateError('no reply either'));

      await MessageRating(api).remove(chatId: 'c1', messageId: 'a2');

      expect(server.answer('a2').containsKey('feedbackId'), isFalse);
      expect(server.answer('a2').containsKey('annotation'), isFalse);
    });

    test('a refused delete never puts the old rating over a newer one made '
        'meanwhile', () async {
      final server = serve(_chat(answerExtra: rated));
      // Another client rates the answer again just before the restore reads
      // (reads: the rating, the clear's, the read-back, the restore's).
      server.meanwhile = (chat, read) {
        if (read != 3) return;
        final answer = _Server.messagesOf(chat)['a2'] as Map;
        answer['feedbackId'] = 'fb2';
        answer['annotation'] = {'rating': -1};
      };
      when(() => api.deleteFeedback(any())).thenThrow(StateError('refused'));
      when(() => api.feedbackExists('fb1')).thenAnswer((_) async => true);

      await expectLater(
        MessageRating(api).remove(chatId: 'c1', messageId: 'a2'),
        throwsStateError,
      );
      expect(server.answer('a2')['feedbackId'], 'fb2');
      expect(server.answer('a2')['annotation'], {'rating': -1});
    });

    test('a refused delete whose restore also fails leaves the answer '
        'unrated', () async {
      final server = serve(_chat(answerExtra: rated));
      when(() => api.deleteFeedback(any())).thenThrow(StateError('refused'));
      when(() => api.feedbackExists('fb1')).thenAnswer((_) async => true);
      var writes = 0;
      when(() => api.updateChatRaw('c1', any())).thenAnswer((call) async {
        // The clear lands; the restore is refused.
        if (writes++ == 1) throw StateError('chat not saved');
        server.chat = {
          ...server.chat,
          'chat': _copy(call.positionalArguments[1] as Map<String, dynamic>),
        };
        return <String, dynamic>{};
      });

      await expectLater(
        MessageRating(api).remove(chatId: 'c1', messageId: 'a2'),
        throwsStateError,
      );
      // The evaluation stays on the server, named by none.
      expect(server.answer('a2').containsKey('feedbackId'), isFalse);
      expect(server.answer('a2').containsKey('annotation'), isFalse);
    });
  });

  test('only up or down', () {
    expect(
      MessageRating(api).rate(chatId: 'c1', messageId: 'a2', rating: 5),
      throwsArgumentError,
    );
  });

  group('an evaluation id from the server', () {
    late List<String> paths;
    late ApiService real;

    setUp(() {
      paths = [];
      real = ApiService(
        serverConfig: const ServerConfig(
          id: 'test',
          name: 'Test',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
      );
      real.dio.interceptors.clear();
      real.dio.httpClientAdapter = _Adapter((request) {
        paths.add(request.uri.path);
        return ResponseBody(
          Stream.value(Uint8List.fromList(utf8.encode('{"id": "x"}'))),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        );
      });
    });

    test('stays one path segment, whatever it holds', () async {
      const id = '../../chats/c1';
      await real.updateFeedback(id, const <String, dynamic>{});
      await real.feedbackExists(id);
      await real.deleteFeedback(id);

      expect(paths, [
        for (var i = 0; i < 3; i++)
          '/api/v1/evaluations/feedback/..%2F..%2Fchats%2Fc1',
      ]);
    });

    test(
      'is refused when a URL would read it as no step or a step up',
      () async {
        for (final id in ['  ', '.', '..']) {
          await expectLater(real.deleteFeedback(id), throwsArgumentError);
          await expectLater(real.feedbackExists(id), throwsArgumentError);
          await expectLater(
            real.updateFeedback(id, const <String, dynamic>{}),
            throwsArgumentError,
          );
        }
        expect(paths, isEmpty);
      },
    );
  });
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.handler);

  final ResponseBody Function(RequestOptions request) handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => handler(options);

  @override
  void close({bool force = false}) {}
}
