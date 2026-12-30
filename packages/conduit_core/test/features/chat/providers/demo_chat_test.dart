import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, directLocalDatabaseProvider;
import 'package:conduit_core/features/chat/composer/composer_availability.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Demo extends ReviewerMode {
  @override
  bool build() => true;

  @override
  Future<void> setEnabled(bool enabled) async => state = enabled;
}

/// Any request at all fails the test.
final class _NoNetwork extends HttpOverrides {
  int clients = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    clients++;
    throw StateError('the demo opened a connection');
  }
}

/// The app's own `conversationSelectionProvider`, but for what its page shows.
final _selection =
    NotifierProvider<
      ConversationSelectionController,
      ConversationSelectionState
    >(ConversationSelectionController.new);

/// The demo answers by itself: it has no account, no server and no database.
void main() {
  late ProviderContainer container;
  final network = _NoNetwork();

  void inDemo(String name, void Function(FakeAsync clock) body) {
    test(name, () {
      HttpOverrides.runWithHttpOverrides(() {
        fakeAsync((clock) {
          final device = AppDatabase(NativeDatabase.memory());
          container = ProviderContainer(
            overrides: [
              reviewerModeProvider.overrideWith(_Demo.new),
              directLocalDatabaseProvider.overrideWithValue(device),
              appDatabaseProvider.overrideWithValue(null),
              apiServiceProvider.overrideWithValue(null),
            ],
          );
          container
            ..listen(conversationsProvider, (_, _) {})
            ..listen(modelsProvider, (_, _) {})
            ..listen(chatMessagesProvider, (_, _) {});
          clock.elapse(const Duration(seconds: 1));
          container
              .read(selectedModelProvider.notifier)
              .set(container.read(modelsProvider).requireValue.first);
          body(clock);
          check(network.clients).equals(0);
          container.dispose();
          device.close().ignore();
          clock.elapse(const Duration(seconds: 1));
        });
      }, network);
    });
  }

  List<ChatMessage> messages() => container.read(chatMessagesProvider);
  Conversation? open() => container.read(activeConversationProvider);
  List<Conversation> listed() =>
      container.read(conversationsProvider).requireValue;
  void done(FakeAsync clock) => clock.elapse(const Duration(minutes: 1));

  void answered(int turns, {int before = 0}) {
    check(messages().skip(before).map((m) => m.role)).deepEquals([
      for (var i = 0; i < turns; i++) ...['user', 'assistant'],
    ]);
    for (final message in messages()) {
      check(message.content.trim()).isNotEmpty();
      check(message.isStreaming).isFalse();
    }
  }

  inDemo('a new chat is answered, again and again, and stays in the list', (
    clock,
  ) {
    durableSend(container, 'Hello there', null).ignore();
    done(clock);
    answered(1);
    final id = open()!.id;
    durableSend(container, 'Show me code', null).ignore();
    done(clock);
    answered(2);
    check(open()!.id).equals(id);
    final row = listed().singleWhere((chat) => chat.id == id);
    check(row.title).equals('Hello there');
    check(row.messages).length.equals(4);
    check(isConversationUnread(row)).isFalse();

    // Left, and opened from the list again.
    container.read(activeConversationProvider.notifier).clear();
    Conversation? again;
    container.read(loadConversationProvider(id).future).then((c) => again = c);
    done(clock);
    check(again!.messages.map((m) => m.content))
        .deepEquals(row.messages.map((m) => m.content));
  });

  inDemo('its welcome chat is no unread one, which nothing could mark read', (
    clock,
  ) {
    check(isConversationUnread(listed().single)).isFalse();
  });

  inDemo('its welcome chat is answered, and offers nothing it cannot do', (
    clock,
  ) {
    Conversation? welcome;
    container
        .read(loadConversationProvider(listed().single.id).future)
        .then((chat) => welcome = chat);
    done(clock);
    container.read(activeConversationProvider.notifier).set(welcome);
    clock.flushMicrotasks();
    durableSend(container, 'Hello there', null).ignore();
    done(clock);
    answered(1, before: 1);

    final model = container.read(selectedModelProvider);
    final kinds = composerAttachmentKinds(container.read, model);
    final before = composerAttachmentKindsBeforeModel(container.read, open());
    for (final kinds in [kinds, before]) {
      check([
        kinds.file,
        kinds.serverFile,
        kinds.image,
        kinds.web,
        kinds.mcpContent,
      ]).not((it) => it.contains(true));
    }
    final menu = chatMenuAvailability(container, open()!);
    check([
      menu.share,
      menu.duplicate,
      menu.move,
      menu.markUnread,
      menu.generateTitle,
      menu.export,
      menu.tags,
      menu.delete,
    ]).not((it) => it.contains(true));
  });

  inDemo('an answer is written again', (clock) {
    durableSend(container, 'Show me code', null).ignore();
    done(clock);
    final first = messages().last;
    container.read(regenerateLastMessageProvider)().ignore();
    done(clock);
    final again = messages().last;
    check(again.id).not((it) => it.equals(first.id));
    check(again.isStreaming).isFalse();
    check(again.content.trim()).isNotEmpty();
    check(messages().where((m) => m.role == 'user')).length.equals(1);
  });

  inDemo('Stop ends its answer where it is, and it is not written on', (clock) {
    durableSend(container, 'Show me code', null).ignore();
    clock.elapse(const Duration(milliseconds: 200));
    check(messages().last.isStreaming).isTrue();
    container.read(stopGenerationProvider)();
    clock.flushMicrotasks();
    final stopped = messages().last;
    check(stopped.isStreaming).isFalse();
    check(stopped.content.trim()).isNotEmpty();
    done(clock);
    check(messages().last.content).equals(stopped.content);
  });

  inDemo('left while it answers, the chat opened then is not written into', (
    clock,
  ) {
    durableSend(container, 'Show me code', null).ignore();
    clock.elapse(const Duration(milliseconds: 200));
    final welcome = listed().singleWhere((chat) => chat.id == 'demo-conv-1');
    container.read(activeConversationProvider.notifier).set(welcome);
    done(clock);
    check(messages().single.content).equals(welcome.messages.single.content);
    check(open()!.id).equals(welcome.id);
  });

  /// Opens [chat] as the phone's drawer does.
  void pick(Conversation chat, FakeAsync clock) {
    ConversationSelectionResult? result;
    container.read(_selection.notifier).select(chat).then((it) => result = it);
    done(clock);
    check(result!.error).isNull();
    check(open()!.id).equals(chat.id);
  }

  Conversation row(String id) => listed().singleWhere((chat) => chat.id == id);

  /// New Chat, as the phone's page begins one.
  void newChat() {
    container.read(chatMessagesProvider.notifier).clearMessages();
    container.read(activeConversationProvider.notifier).clear();
  }

  inDemo('a chat of it opens from the list again, and goes on', (clock) {
    durableSend(container, 'Hello there', null).ignore();
    done(clock);
    final id = open()!.id;
    pick(row('demo-conv-1'), clock);
    pick(row(id), clock);
    answered(1);
    durableSend(container, 'Show me code', null).ignore();
    done(clock);
    answered(2);
  });

  for (final followUp in [false, true]) {
    inDemo('New Chat while ${followUp ? 'a later' : 'the first'} answer is '
        'written leaves the chat in the list with what stood there', (clock) {
      if (followUp) {
        durableSend(container, 'Hello there', null).ignore();
        done(clock);
      }
      durableSend(container, 'Show me code', null).ignore();
      clock.elapse(Duration.zero);
      final id = open()!.id;
      // In the list from the start.
      check(row(id).messages.last.role).equals('assistant');
      check(row(id).messages.last.isStreaming).isFalse();

      clock.elapse(const Duration(milliseconds: 200));
      newChat();
      done(clock);
      check(messages()).isEmpty();
      check(open()).isNull();

      final left = row(id);
      check(left.messages.map((m) => m.role)).deepEquals([
        for (var i = 0; i < (followUp ? 2 : 1); i++) ...['user', 'assistant'],
      ]);
      final words = left.messages.last.content;
      check(words.trim().split(' ')).length.isGreaterThan(2);
      check(isConversationUnread(left)).isFalse();
      pick(left, clock);
      check(messages().last.content).equals(words);
      check(messages().last.isStreaming).isFalse();
    });
  }

  inDemo('the demo left while it answers leaves nothing in the next list', (
    clock,
  ) {
    durableSend(container, 'Show me code', null).ignore();
    clock.elapse(const Duration(milliseconds: 200));
    container.read(reviewerModeProvider.notifier).setEnabled(false).ignore();
    newChat();
    done(clock);
    check(listed()).isEmpty();
  });

  inDemo('a temporary chat is not in the list', (clock) {
    container.read(temporaryChatEnabledProvider.notifier).set(true);
    final before = listed().length;
    durableSend(container, 'Hello there', null).ignore();
    done(clock);
    answered(1);
    check(listed()).length.equals(before);
  });

  inDemo('a message deleted leaves the others, also as the chat is opened '
      'again', (clock) {
    durableSend(container, 'Hello there', null).ignore();
    done(clock);
    durableSend(container, 'Show me code', null).ignore();
    done(clock);
    final id = open()!.id;
    final [question, answer, ...] = messages();
    deleteChatMessageGroup(container, [messages().last.id]).ignore();
    done(clock);
    pick(row('demo-conv-1'), clock);
    pick(row(id), clock);
    check(messages().map((m) => m.id))
        .containsEqualInOrder([question.id, answer.id]);
    check(messages()).length.equals(3);
  });

  inDemo('a read of it goes through', (clock) {
    bool? read;
    markConversationRead(container, 'demo-conv-1').then((it) => read = it);
    done(clock);
    check(read).equals(true);
  });

  // What lets the demo's chats stay is the demo, not that nobody is signed in.
  for (final demo in [true, false]) {
    test(
      'a chat without an account whose storage is open is '
      '${demo ? 'shown in the demo' : 'closed, and nothing of it shown'}',
      () {
        fakeAsync((clock) {
          final container = ProviderContainer(
            overrides: [
              reviewerModeProvider.overrideWithValue(demo),
              activeServerProvider.overrideWith((ref) async => null),
              appDatabaseProvider.overrideWithValue(null),
              apiServiceProvider.overrideWithValue(null),
            ],
          );
          container.listen(chatMessagesProvider, (_, _) {});
          clock.flushMicrotasks();
          container
              .read(activeConversationProvider.notifier)
              .set(
                Conversation(
                  id: 'chat-1',
                  title: 'Tides',
                  createdAt: DateTime(2026),
                  updatedAt: DateTime(2026),
                  messages: [
                    ChatMessage(
                      id: 'q',
                      role: 'user',
                      content: 'High tide?',
                      timestamp: DateTime(2026),
                    ),
                  ],
                ),
              );
          clock.flushMicrotasks();
          check(container.read(chatMessagesProvider)).length
              .equals(demo ? 1 : 0);
          check(container.read(activeConversationProvider)?.id)
              .equals(demo ? 'chat-1' : null);
          container.dispose();
          clock.flushMicrotasks();
        });
      },
    );
  }
}
