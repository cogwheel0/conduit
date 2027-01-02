import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/providers/open_edits.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _NullConversationNotifier extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

class _SeededConversationNotifier extends ActiveConversationNotifier {
  _SeededConversationNotifier(this._conversation);

  final Conversation _conversation;

  @override
  Conversation? build() => _conversation;
}

class _RecordingApi extends ApiService {
  _RecordingApi({this.failAfter})
    : super(
        serverConfig: const ServerConfig(
          id: 'actions-test',
          name: 'Actions test',
          url: 'http://localhost:0',
        ),
        workerManager: WorkerManager(),
      );

  /// How many deletes succeed before the next one throws; null never throws.
  final int? failAfter;
  final deleted = <String>[];

  /// While set, each delete waits for it before the server answers.
  Completer<void>? hold;

  @override
  Future<void> deleteConversationMessage(
    String conversationId,
    String messageId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    await hold?.future;
    if (failAfter != null && deleted.length >= failAfter!) {
      throw StateError('server rejected the delete');
    }
    deleted.add(messageId);
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(
    String id, {
    ApiAuthSnapshot? authSnapshot,
  }) async => null;
}

class _TestMessagesNotifier extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => [];

  @override
  void setMessages(List<ChatMessage> messages) {
    state = List<ChatMessage>.from(messages);
  }

  @override
  void cancelActiveMessageStream() {}
}

ChatMessage _message(
  String id,
  String role, {
  String? parentId,
  List<String> childrenIds = const [],
  List<String>? attachmentIds,
  List<Map<String, dynamic>>? files,
}) => ChatMessage(
  id: id,
  role: role,
  content: '$role $id',
  timestamp: DateTime.utc(2026, 9, 25),
  attachmentIds: attachmentIds,
  files: files,
  metadata: <String, dynamic>{
    'parentId': ?parentId,
    'childrenIds': childrenIds,
  },
);

/// u1 -> a1 -> u2 -> a2, a linear Open WebUI tree.
List<ChatMessage> _linearChat() => [
  _message('u1', 'user', childrenIds: ['a1']),
  _message('a1', 'assistant', parentId: 'u1', childrenIds: ['u2']),
  _message('u2', 'user', parentId: 'a1', childrenIds: ['a2']),
  _message('a2', 'assistant', parentId: 'u2'),
];

void main() {
  group('chatMessageIdsRemovedByDelete', () {
    test('counts a question with its answers, and an answer alone, whether '
        'the answer lists the next question or not', () {
      for (final chat in [
        _linearChat(),
        [
          for (final message in _linearChat())
            _message(
              message.id,
              message.role,
              parentId: message.metadata?['parentId'] as String?,
            ),
        ],
      ]) {
        check(chatMessageIdsRemovedByDelete(chat, ['u2']))
            .deepEquals({'u2', 'a2'});
        check(chatMessageIdsRemovedByDelete(chat, ['a1'])).deepEquals({'a1'});
      }
    });

    test('unions a grouped response and ignores unknown ids', () {
      check(chatMessageIdsRemovedByDelete(_linearChat(), ['a2', 'missing']))
          .deepEquals({'a2'});
    });
    test('counts the parts of a grouped response and not the question after '
        'it', () {
      final chat = [
        _message('u1', 'user', childrenIds: ['a1']),
        _message('a1', 'assistant', parentId: 'u1', childrenIds: ['a2']),
        _message('a2', 'assistant', parentId: 'a1', childrenIds: ['u2']),
        _message('u2', 'user', parentId: 'a2', childrenIds: ['b']),
        _message('b', 'assistant', parentId: 'u2'),
      ];
      check(chatMessageIdsRemovedByDelete(chat, ['a1', 'a2']))
          .deepEquals({'a1', 'a2'});
      check(chatMessageIdsRemovedByDelete(chat, ['a2'])).deepEquals({'a2'});
    });
  });

  group('editedMessageAttachmentIds', () {
    test('prefers trimmed attachment ids', () {
      check(
        editedMessageAttachmentIds(
          _message('u', 'user', attachmentIds: [' f1 ', '', 'f2']),
        ),
      ).isNotNull().deepEquals(['f1', 'f2']);
    });

    test('reads the ids of uploaded files and images only', () {
      final ids = editedMessageAttachmentIds(
        _message(
          'u',
          'user',
          files: [
            {'type': 'note', 'id': 'note-1'},
            {'type': 'canvas', 'id': 'canvas-1', 'name': 'Floor plan'},
            {'type': 'artifact', 'id': 'artifact-1', 'name': 'Timer'},
            {'type': 'chat', 'id': 'chat-1', 'name': 'Trip ideas'},
            {'type': 'collection', 'id': 'kb-1', 'name': 'Recipes'},
            {'type': 'folder', 'id': 'folder-1', 'name': 'Garden'},
            {'type': 'text', 'id': 'text-1', 'content': 'Pasted notes'},
            {'type': 'doc', 'id': 'doc-1', 'name': 'Soil guide'},
            {'type': 'filesystem', 'id': '/home/demo/plan.md'},
            {'source': 'hermes_local', 'id': 'local-1'},
            {'type': 'file', 'id': 'file-1'},
            {'type': 'image', 'url': '/api/v1/files/file-2/content'},
            {'type': 'file', 'id': 'file-1'},
          ],
        ),
      );
      check(ids).isNotNull().deepEquals(['file-1', 'file-2']);
    });

    test('is null for a text-only message', () {
      check(editedMessageAttachmentIds(_message('u', 'user'))).isNull();
    });
  });

  group('deleteChatMessageGroup', () {
    ProviderContainer container() {
      final container = ProviderContainer(
        overrides: [
          chatMessagesProvider.overrideWith(_TestMessagesNotifier.new),
          activeConversationProvider.overrideWith(
            _NullConversationNotifier.new,
          ),
          apiServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      container.read(chatMessagesProvider.notifier).setMessages(_linearChat());
      return container;
    }

    test('removes the group from the transcript', () async {
      final ref = container();
      final outcome = await deleteChatMessageGroup(ref, ['u2']);
      check(outcome).equals(ChatMessageDeleteOutcome.deleted);
      check(ref.read(chatMessagesProvider).map((m) => m.id).toList())
          .deepEquals(['u1', 'a1']);
    });

    test('changes nothing when no id matches', () async {
      final ref = container();
      final outcome = await deleteChatMessageGroup(ref, ['missing']);
      check(outcome).equals(ChatMessageDeleteOutcome.nothingToDelete);
      check(ref.read(chatMessagesProvider)).length.equals(4);
    });
  });

  group('deleteChatMessageGroup on a server-backed chat', () {
    Conversation conversation() => Conversation(
      id: 'chat-1',
      title: 'Chat',
      createdAt: DateTime.utc(2026, 9, 25),
      updatedAt: DateTime.utc(2026, 9, 25),
      messages: _linearChat(),
    );

    ProviderContainer container(_RecordingApi api) {
      final container = ProviderContainer(
        overrides: [
          chatMessagesProvider.overrideWith(_TestMessagesNotifier.new),
          activeConversationProvider.overrideWith(
            () => _SeededConversationNotifier(conversation()),
          ),
          apiServiceProvider.overrideWithValue(api),
        ],
      );
      addTearDown(container.dispose);
      container.read(chatMessagesProvider.notifier).setMessages(_linearChat());
      return container;
    }

    test('lets go of what is typed over them, and of nothing else', () async {
      final ref = container(_RecordingApi());
      final box = ref.read(composerDraftContextProvider);
      final edits = ref.read(openEditsProvider.notifier)
        ..type(box, 'u1', 'First')
        ..type(box, 'u2', 'Second');
      await deleteChatMessageGroup(ref, ['a1', 'u2']);
      check(edits.of(box).keys).deepEquals(['u1']);
    });

    test('deletes each id on the server, bottom-up', () async {
      final api = _RecordingApi();
      final ref = container(api);

      final outcome = await deleteChatMessageGroup(ref, ['a1', 'u2']);

      check(outcome).equals(ChatMessageDeleteOutcome.deleted);
      check(api.deleted).deepEquals(['u2', 'a1']);
    });

    test('a rejected delete restores the whole transcript', () async {
      final api = _RecordingApi(failAfter: 0);
      final ref = container(api);

      final outcome = await deleteChatMessageGroup(ref, ['a2']);

      check(outcome).equals(ChatMessageDeleteOutcome.persistFailed);
      check(ref.read(chatMessagesProvider).map((m) => m.id).toList())
          .deepEquals(['u1', 'a1', 'u2', 'a2']);
      check(ref.read(activeConversationProvider)!.messages).length.equals(4);
    });

    test(
      'a partial failure keeps what the server already deleted gone',
      () async {
        // Bottom-up, so u2 is deleted on the server before a1 is rejected.
        final api = _RecordingApi(failAfter: 1);
        final ref = container(api);

        final outcome = await deleteChatMessageGroup(ref, ['a1', 'u2']);

        check(outcome).equals(ChatMessageDeleteOutcome.persistFailed);
        check(api.deleted).deepEquals(['u2']);
        final ids = ref.read(chatMessagesProvider).map((m) => m.id).toList();
        check(ids).not((it) => it.contains('u2'));
        check(ids).contains('a1');
        check(ref.read(activeConversationProvider)!.messages.map((m) => m.id))
            .not((it) => it.contains('u2'));
      },
    );

    test('a delete the server made after its view closed ends deleted, and '
        'touches nothing of that view', () async {
      final api = _RecordingApi()..hold = Completer<void>();
      final ref = container(api);
      var open = true;
      final deleting = deleteChatMessageGroup(
        ref,
        ['a2'],
        isStillCurrent: () => open,
      );
      await pumpEventQueue();

      open = false;
      ref.dispose();
      api.hold!.complete();

      check(await deleting).equals(ChatMessageDeleteOutcome.deleted);
      check(api.deleted).deepEquals(['a2']);
    });
  });

  group('resendEditedUserMessage', () {
    ProviderContainer container() {
      final container = ProviderContainer(
        overrides: [
          chatMessagesProvider.overrideWith(_TestMessagesNotifier.new),
          activeConversationProvider.overrideWith(
            _NullConversationNotifier.new,
          ),
          apiServiceProvider.overrideWithValue(null),
          messagesOnTheirWayProvider.overrideWithValue(
            MessagesOnTheirWay(pause: (_) => Completer<void>().future),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(chatMessagesProvider.notifier).setMessages(_linearChat());
      return container;
    }

    test('does nothing for blank, unchanged or unknown messages', () async {
      final ref = container();

      check(await resendEditedUserMessage(ref, messageId: 'u2', newText: ' '))
          .isFalse();
      check(
        await resendEditedUserMessage(ref, messageId: 'u2', newText: 'user u2'),
      ).isFalse();
      check(await resendEditedUserMessage(ref, messageId: 'nope', newText: 'x'))
          .isFalse();
      check(ref.read(chatMessagesProvider)).length.equals(4);

      // The server still answers it.
      final [...before, question, _] = _linearChat();
      ref.read(chatMessagesProvider.notifier).setMessages([
        ...before,
        question.copyWith(metadata: {kMessageHeldByServerMetadataKey: true}),
      ]);
      check(
        await resendEditedUserMessage(ref, messageId: 'u2', newText: 'user u2'),
      ).isFalse();
    });

    // Nothing could send it: the transcript is not cut for a send that fails.
    test('with no model to send it with, refuses before the transcript is '
        'cut', () async {
      final ref = container();

      await check(
        resendEditedUserMessage(ref, messageId: 'u2', newText: 'new text'),
      ).throws<StateError>();

      check(ref.read(chatMessagesProvider)).length.equals(4);

      // So are a question's own words, sent again for want of an answer.
      final unanswered = _linearChat().take(3).toList();
      ref.read(chatMessagesProvider.notifier).setMessages(unanswered);
      await check(
        resendEditedUserMessage(ref, messageId: 'u2', newText: 'user u2'),
      ).throws<StateError>();
      check(ref.read(chatMessagesProvider)).length.equals(3);
    });

    test('is a message on its way from its first wait on', () async {
      final ref = container();
      final onTheirWay = ref.read(messagesOnTheirWayProvider);

      final editing = resendEditedUserMessage(
        ref,
        messageId: 'u2',
        newText: 'new text',
      );
      check(onTheirWay.sent).isNotNull();
      await check(editing).throws<StateError>();
      check(onTheirWay.sent).isNull();
    });
  });
}
