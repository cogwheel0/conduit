/// After an answer's last word nothing on the page moves by itself: what a
/// server still sends (ids, suggestions, the chat's own id) leaves every line
/// where it was.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/chat/widgets/answer_words.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/chat/widgets/chat_comparison_widgets.dart';
import 'package:conduit/features/chat/widgets/chat_draft_queue_sheet.dart';
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/features/chat/widgets/transcript_time_line.dart';
import 'package:conduit/features/chat/widgets/user_message_bubble.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/shared/widgets/markdown/markdown_compile_service.dart';
import 'package:conduit/shared/widgets/page_touches.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/utils/openwebui_tasks.dart'
    show kOpenWebUiTasksMetadataKey;
import 'package:conduit_core/features/chat/services/chat_message_actions.dart'
    show resendEditedUserMessage;
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart'
    show regenerateHistoricalMessageById;
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_thoughts_shown.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show kHermesRowIdMeta;
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart'
    show hermesMessagesToChatMessages, restoreHermesDesktopRunningMessage;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/answer_copies.dart'
    show storedAnswerShows;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:conduit/shared/widgets/markdown/renderer/formula_picture.dart';
import 'package:conduit/shared/widgets/markdown/renderer/fading_words.dart';
import 'package:conduit/shared/widgets/markdown/renderer/latex_rendering_server.dart';
import 'package:conduit/shared/widgets/markdown/streaming_markdown_widget.dart';
import 'package:flutter_tex/flutter_tex.dart' show MathInputType;
import 'package:flutter_tex/src/tex_server/tex_rendering_cache.dart';
import 'package:flutter_tex/src/tex_server/tex_rendering_queue.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../../support/native_database.dart';
import '../../../support/temporary_folder.dart';

part 'chat_page_edit_cases.dart';
part 'chat_page_formula_cases.dart';
part 'chat_page_hermes_begun_cases.dart';
part 'chat_page_reread_spacing_cases.dart';
part 'chat_page_steps_cases.dart';
part 'chat_page_rest_cases.dart';
part 'chat_page_version_cases.dart';

class _Active extends ActiveConversationNotifier {
  _Active(this.initial);
  final Conversation? initial;
  @override
  Conversation? build() => initial;
}

class _Messages extends ChatMessagesNotifier {
  _Messages(this.initial);
  final List<ChatMessage> initial;
  @override
  List<ChatMessage> build() => initial;
}

class _Storage extends Fake implements OptimizedStorageService {
  @override
  Future<Model?> getLocalDefaultModel() async => null;
  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}
}

class _Pers extends PersonalizationSettings {
  @override
  Future<ServerUserSettings> build() async => const ServerUserSettings();
}

class _NoProfiles extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => const [];
}

class _Engine extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();
  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
  @override
  Future<void> drainOutbox() async {}
}

class _Api extends ApiService {
  _Api({String id = 'p', String url = 'https://page.example.test'})
    : super(
        serverConfig: ServerConfig(id: id, name: id, url: url),
        workerManager: WorkerManager(),
      );
  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const {};
}

class _Conversations extends Conversations {
  @override
  Future<List<Conversation>> build() async => const [];
}

class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'alpha', name: 'Alpha'),
  ];
}

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const [];
}

class _Tools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}

class _Selected extends SelectedModel {
  _Selected(this.model);

  final Model model;

  @override
  Model? build() => model;
}

Conversation _chat(String id) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'A chat',
    createdAt: DateTime.utc(2026, 7, 13),
    updatedAt: DateTime.utc(2026, 7, 13),
  ),
  ChatStorageKind.openWebUi,
);

/// More blocks than a finished answer builds in one frame.
String _answer(int parts) => [
  for (var i = 0; i < parts; i++) ...[
    '## Part ${i + 1}',
    'mark${i}x the tide comes in slowly over the **flat sand** and turns.',
    '- one\n- two\n- three',
    '```dart\nfinal tide = $i;\n```',
  ],
].join('\n\n');

final _toLatest = AppLocalizationsEn().scrollToBottom;

final _mark = RegExp(r'mark\w+x');

/// The top of every marked line between the bars.
Map<String, double> _lines(WidgetTester tester) {
  final lines = <String, double>{};
  void visit(RenderObject node) {
    if (node is RenderParagraph && node.hasSize) {
      final mark = _mark.firstMatch(node.text.toPlainText())?[0];
      final top = node.localToGlobal(Offset.zero).dy;
      if (mark != null && top > 90 && top < 700) {
        lines[mark] = (top * 1000).round() / 1000;
      }
    }
    node.visitChildrenForSemantics(visit);
  }

  final list = find.byType(ChatTimelineViewport).evaluate().firstOrNull;
  if (list != null) visit(list.renderObject!);
  return lines;
}

/// [messages] as the server gives them back, the turn on screen under new ids.
List<ChatMessage> _reread(List<ChatMessage> messages) => [
  for (final (i, message) in messages.indexed)
    message.copyWith(
      id: i < messages.length - 2 ? message.id : 'server-${message.id}',
      isStreaming: false,
      // Names the messages by the ids they had.
      metadata: null,
    ),
];

typedef _After = void Function(
  ProviderContainer app,
  ChatMessagesNotifier chat,
);

void main() {
  setUpAll(useTemporaryFolder);

  final after = <String, _After>{
    'suggestions': (_, chat) => chat.setFollowUps(chat.state.last.id, const [
      'When is low tide?',
      'And in winter?',
      'Who measures it?',
    ]),
    'the answer under a new id': (_, chat) =>
        chat.renameMessage(chat.state.last.id, 'server-answer'),
    'the turn read again under new ids': (_, chat) =>
        chat.setMessages(_reread(chat.state)),
    'the chat under a new id': (app, _) => app
        .read(activeConversationProvider.notifier)
        .remapIdInPlace(fromId: 'stored', toId: 'server-chat'),
  };

  for (final atEnd in [false, true]) {
    for (final MapEntry(key: what, value: comes) in after.entries) {
      testWidgets('${atEnd ? 'at the end' : 'pinned'}: $what moves nothing', (
        tester,
      ) async {
        final (:app, :close) = await _open(tester);
        final chat = app.read(chatMessagesProvider.notifier);
        try {
          await tester.enterText(find.byType(TextField), 'markAskedx tides?');
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
          await _settle(tester);
          chat.appendToLastMessage(_answer(20));
          await _settle(tester);
          if (atEnd) {
            await tester.drag(
              find.byType(ChatTimelineViewport),
              const Offset(0, -9000),
            );
            await _settle(tester);
          }
          chat
            ..appendToLastMessage('\n\nmarkEndx The end.')
            ..finishStreaming();
          await _wholeAnswer(tester);

          final before = _lines(tester);
          check(before).containsKey(atEnd ? 'markEndx' : 'markAskedx');
          comes(app, chat);
          for (var frame = 0; frame < 30; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'frame $frame', _lines(tester)).deepEquals(before);
          }
        } finally {
          await close();
        }
      });
    }
  }

  _formulas();
  _edits();
  _editedAtTheTop();
  _askedAgain();

  // A branch has the ids of the chat it came from.
  for (final (name, branch) in [
    ('a new chat keeps its place as it gets its id', false),
    ('a branch opens at its own end', true),
  ]) {
    testWidgets(name, (tester) async {
      final (:app, :close) = await _open(tester, newChat: !branch);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        chat.addMessages([
          for (final (i, role) in ['user', 'assistant'].indexed)
            ChatMessage(
              id: 'm$i',
              role: role,
              content: i == 0 ? 'markAskedx tides?' : _answer(20),
              timestamp: DateTime.utc(2026, 7, 13),
            ),
        ]);
        await _settle(tester);
        await tester.fling(
          find.byType(ChatTimelineViewport),
          const Offset(0, 500),
          2000,
        );
        await _settle(tester);
        final before = _lines(tester);
        check(before).isNotEmpty();
        check(before).not((lines) => lines.containsKey('mark19x'));

        app
            .read(activeConversationProvider.notifier)
            .set(_chat('server-chat').copyWith(messages: chat.state));
        await _settle(tester);
        if (branch) {
          check(_lines(tester)).containsKey('mark19x');
        } else {
          check(_lines(tester)).deepEquals(before);
        }
      } finally {
        await close();
      }
    });
  }

  testWidgets('the page follows a turn on its way, also when the last answer\'s '
      'end is only told then', (tester) async {
    final (:app, :close) = await _open(tester);
    final chat = app.read(chatMessagesProvider.notifier);
    bool ended() => tester
        .widget<ChatTimelineViewport>(find.byType(ChatTimelineViewport))
        .turnEnded;
    try {
      await tester.enterText(find.byType(TextField), 'markAskedx tides?');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await _settle(tester);
      chat
        ..appendToLastMessage('The end.')
        ..finishStreaming();
      await _settle(tester);
      check(ended()).isTrue();

      final turn = showTurnOnItsWay(
        app,
        message: 'And in winter?',
        owner: captureChatSendOwner(app),
        files: const [],
      )!;
      await tester.pump();
      check(ended()).isFalse();
      List<String> offered(String text) => [
        for (final action
            in tester
                .widget<ConduitContextMenu>(
                  find
                      .ancestor(
                        of: find.text(text),
                        matching: find.byType(ConduitContextMenu),
                      )
                      .first,
                )
                .actions)
          action.label,
      ];
      final l10n = AppLocalizationsEn();
      check(offered('markAskedx tides?')).contains(l10n.edit);
      check(offered('markAskedx tides?')).contains(l10n.delete);
      // It isn't in the chat yet.
      check(offered('And in winter?')).deepEquals([l10n.copy]);
      final asked = tester.element(find.text('And in winter?'));
      AnswerWholeNotification(asked).dispatch(asked);
      await tester.pump();
      check(ended()).isFalse();
      turn.over();
      await _settle(tester);
    } finally {
      await close();
    }
  });

  _restsOrGoesAlong();
  _hermesBegins();
  _readAgainMovesNothing();
  _stepsOfAnAnswer();
  _otherVersions();

  // The way down ends at the buttons, whenever the suggestions come.
  for (final when in [
    'before the end',
    'on the way down',
    'with the end, the stream still open',
  ]) {
    testWidgets('suggestions $when do not take the page along', (tester) async {
      final ends = <Map<String, double>>[];
      for (final suggested in [false, true]) {
        final (:app, :close) = await _open(tester);
        final chat = app.read(chatMessagesProvider.notifier);
        void suggest() {
          if (!suggested) return;
          chat.setFollowUps(chat.state.last.id, const ['Why?', 'And then?']);
        }

        try {
          await tester.enterText(find.byType(TextField), 'markAskedx tides?');
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
          await _settle(tester);
          chat.appendToLastMessage(_answer(20));
          await _settle(tester);
          await tester.tap(find.bySemanticsLabel(_toLatest));
          if (when == 'before the end') {
            await _settle(tester);
            suggest();
          } else {
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 48));
          }
          if (when.endsWith('open')) {
            // Open WebUI says "done" first, and closes the stream later.
            chat.updateMessageById(
              chat.state.last.id,
              (message) => message.copyWith(
                metadata: {...?message.metadata, 'responseDone': true},
              ),
            );
            suggest();
            for (var frame = 0; frame < 20; frame++) {
              await tester.pump(const Duration(milliseconds: 16));
            }
          }
          chat.finishStreaming();
          await tester.pump(const Duration(milliseconds: 16));
          if (when == 'on the way down') suggest();
          for (var frame = 0; frame < 30; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
          }
          await _settle(tester);
          check(find.text('Why?').evaluate())
              .has((found) => found.length, 'suggestions')
              .equals(suggested ? 1 : 0);
          ends.add(_lines(tester));
        } finally {
          await close();
        }
      }
      check(ends.first).isNotEmpty();
      check(ends.last).deepEquals(ends.first);
    });
  }

  // The last piece of an answer often comes with its end, and it can take
  // more than a frame: a long text is prepared aside, many blocks are laid out
  // in steps.
  final short = [for (var i = 0; i < 400; i++) 'Tide $i.'].join('\n\n');
  final long = List.filled(
    9,
    'The tide comes in slowly over the flat sand. ' * 60,
  ).join('\n\n');
  for (final (size, rest, aside) in [
    ('some words', 'A few more.', false),
    ('400 short paragraphs', short, false),
    ('over 20,000 characters', long, true),
    (
      'over 20,000 characters and 400 short paragraphs',
      '$long\n\n$short',
      true,
    ),
  ]) {
    for (final atOnce in [false, true]) {
      testWidgets('$size ${atOnce ? 'in one piece' : 'more'} with the end: the '
          'buttons come with the last of them, and the page follows', (
        tester,
      ) async {
        final compiler = _HeldCompiler();
        final (:app, :close) = await _open(tester, compiler: compiler);
        final chat = app.read(chatMessagesProvider.notifier);
        final buttons = find.byKey(const ValueKey('actions'));
        try {
          chat.addMessages([
            for (final role in ['user', 'assistant'])
              ChatMessage(
                id: role,
                role: role,
                content: role == 'user' ? 'markAskedx tides?' : '',
                timestamp: DateTime.utc(2026, 7, 13),
                isStreaming: role == 'assistant',
              ),
          ]);
          await _settle(tester);
          if (!atOnce) {
            chat.appendToLastMessage(_answer(20));
            await _settle(tester);
            check(_lines(tester)).containsKey('mark19x');
          }
          check(buttons.evaluate()).isEmpty();

          compiler.hold = aside;
          chat
            ..appendToLastMessage('\n\n$rest\n\nWords markLastx')
            ..finishStreaming();
          await tester.pump();
          // A first mount is prepared at once in tests: see
          // streaming_markdown_whole_answer_test.dart.
          if (aside && atOnce) {
            compiler.open();
          } else if (aside) {
            await tester.pump(const Duration(milliseconds: 16));
            check(buttons.evaluate()).isEmpty();
            compiler.open();
          }
          for (var frame = 0; frame < 40; frame++) {
            if (buttons.evaluate().isNotEmpty) break;
            check(_lines(tester)).not((it) => it.containsKey('markLastx'));
            await tester.pump(const Duration(milliseconds: 16));
          }
          check(buttons.evaluate()).isNotEmpty();
          final after = _lines(tester);
          check(after).containsKey('markLastx');

          await tester.pump(const Duration(milliseconds: 16));
          chat.setFollowUps(chat.state.last.id, const ['When is low tide?']);
          for (var frame = 0; frame < 10; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'frame $frame', _lines(tester)).deepEquals(after);
          }
        } finally {
          await close();
        }
      });
    }
  }

  // Right after its end the server can still hold an answer as it was half
  // written.
  group('a half-written copy after the end shortens nothing:', () {
    const start = 'markStartx the moon pulls the sea.';
    const rest =
        'markRestx the sea follows, twice a day.\n\nmarkTailx the end.';
    String thought({required bool done}) =>
        '<details type="reasoning" done="$done"${done ? ' duration="4"' : ''}>\n'
        '<summary>${done ? 'Thought for 4 seconds' : 'Thinking…'}</summary>\n'
        '> Orbits first.\n</details>';
    String tool({required bool done}) =>
        '<details type="tool_calls" done="$done" id="c1" name="gauge" '
        'arguments="{}">\n<summary>${done ? 'Tool Executed' : 'Executing...'}'
        '</summary>\n${done ? '3 metres' : ''}\n</details>';
    Map<String, dynamic> message(String text) => {
      'type': 'message',
      'role': 'assistant',
      'content': [
        {'type': 'output_text', 'text': text},
      ],
    };
    const orbits = {
      'type': 'reasoning',
      'status': 'completed',
      'summary': <Object>[],
      'content': [
        {'type': 'output_text', 'text': 'Orbits first.'},
      ],
    };
    const call = {
      'type': 'function_call',
      'id': 'c1',
      'call_id': 'c1',
      'name': 'gauge',
      'arguments': '{}',
      'status': 'completed',
    };
    const result = {
      'type': 'function_call_output',
      'call_id': 'c1',
      'output': [
        {'type': 'input_text', 'text': '3 metres'},
      ],
    };
    String shows(List<Map<String, dynamic>> output) =>
        storedAnswerShows('', output);

    final cases = <String, (String, String, List<Map<String, dynamic>>?)>{
      'words alone': ('$start\n\n$rest', start, null),
      'a thought': (
        '${thought(done: true)}\n$start\n\n$rest',
        '${thought(done: false)}\n$start',
        null,
      ),
      'a thought, the words with other gaps': (
        '$start\n${thought(done: true)}\n$rest',
        '$start\n\n${thought(done: true)}\n\nmarkRestx the sea',
        null,
      ),
      'a tool': (
        '$start\n${tool(done: true)}\n$rest',
        '$start\n${tool(done: false)}',
        null,
      ),
      'a tool, the words with other gaps': (
        '$start\n${tool(done: true)}\n$rest',
        '$start\n\n\n${tool(done: true)}\n\n\nmarkRestx the sea',
        null,
      ),
      'a thought as an output item': (
        shows([orbits, message('$start\n\n$rest')]),
        shows([orbits, message(start)]),
        [orbits, message(start)],
      ),
      'a tool as output items': (
        shows([message(start), call, result, message(rest)]),
        shows([message(start), call]),
        [message(start), call],
      ),
      'a tool as output items, streamed as text': (
        '$start\n${tool(done: true)}\n$rest',
        shows([message(start), call, result, message('markRestx the sea')]),
        [message(start), call, result, message('markRestx the sea')],
      ),
    };
    for (final MapEntry(key: what, value: (whole, half, output))
        in cases.entries) {
      testWidgets(what, (tester) async {
        final (:app, :close) = await _open(tester, realCore: true);
        final chat = app.read(chatMessagesProvider.notifier);
        try {
          await tester.enterText(find.byType(TextField), 'markAskedx tides?');
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
          await _settle(tester);
          chat
            ..appendToLastMessage(whole)
            // As the server's "done" marks it.
            ..updateMessageById(
              chat.state.last.id,
              (message) => message.copyWith(
                metadata: {...?message.metadata, 'responseDone': true},
              ),
            )
            ..finishStreaming();
          await _settle(tester);
          final before = _lines(tester);
          check(before).containsKey('markTailx');

          final open = app.read(activeConversationProvider)!;
          app
              .read(activeConversationProvider.notifier)
              .set(
                open.copyWith(
                  messages: [
                    ...chat.state.take(chat.state.length - 1),
                    chat.state.last.copyWith(
                      content: half,
                      output: output,
                      metadata: null,
                    ),
                  ],
                ),
              );
          for (var frame = 0; frame < 10; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'frame $frame', _lines(tester)).deepEquals(before);
          }

          // The same way, the finished copy is taken.
          app
              .read(activeConversationProvider.notifier)
              .set(
                open.copyWith(
                  messages: [
                    ...chat.state.take(chat.state.length - 1),
                    chat.state.last.copyWith(
                      content: '$whole\n\nmarkStoredx and more.',
                      metadata: null,
                    ),
                  ],
                ),
              );
          await _settle(tester);
          check(chat.state.last.content).endsWith('markStoredx and more.');
        } finally {
          await close();
        }
      });
    }
  });

  // The client is made anew when the server is reached another way, too.
  group('a new client', () {
    const user = User(
      id: 'me',
      username: 'me',
      email: 'me@example.test',
      role: 'user',
    );
    final changes = <String, (bool, void Function(ProviderContainer))>{
      'for the same account leaves the page as it is': (
        true,
        (app) =>
            app.read(_client.notifier).set(_Api(url: 'https://other.test')),
      ),
      'for another server shows none of the messages': (
        false,
        (app) => app.read(_client.notifier).set(_Api(id: 'q')),
      ),
      'for another user shows none of the messages': (
        false,
        (app) => app.read(_signedIn.notifier).set(user.copyWith(id: 'another')),
      ),
      'with nobody signed in shows none of the messages': (
        false,
        (app) => app.read(_signedIn.notifier).set(null),
      ),
    };
    for (final MapEntry(key: what, value: (stays, change)) in changes.entries) {
      testWidgets(what, (tester) async {
        final (:app, :close) = await _open(tester, realCore: true);
        final chat = app.read(chatMessagesProvider.notifier);
        try {
          await tester.enterText(find.byType(TextField), 'markAskedx tides?');
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
          await _settle(tester);
          chat
            ..appendToLastMessage(_answer(20))
            ..finishStreaming();
          await _settle(tester);
          final before = _lines(tester);
          check(before).containsKey('markAskedx');

          change(app);
          for (var frame = 0; frame < 20; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(
              because: 'frame $frame',
              _lines(tester),
            ).deepEquals(stays ? before : const {});
          }
          if (!stays) check(chat.state).isEmpty();
        } finally {
          await close();
        }
      });
    }

    final [same, server, person, _] = changes.values.toList();
    for (final (what, (stays, change), leaves) in [
      ('for the same account keeps the place in another chat', same, false),
      ('for another server keeps no place', server, false),
      ('for another user keeps no place', person, false),
      ('for another user keeps no place as a chat is left', person, true),
    ]) {
      testWidgets(what, (tester) async {
        final (:app, :close) = await _open(tester, realCore: true);
        final active = app.read(activeConversationProvider.notifier);
        Conversation chat(String id, String answer) => _chat(id).copyWith(
          messages: [
            for (final (role, content) in [
              ('user', 'markAskedx tides?'),
              ('assistant', answer),
            ])
              ChatMessage(
                id: '$id-$role',
                role: role,
                content: content,
                timestamp: DateTime.utc(2026, 7, 13),
              ),
          ],
        );
        final read = chat('stored', '${_answer(20)}\n\nmarkEndx The end.');
        try {
          active.set(read);
          await _settle(tester);
          final atEnd = _lines(tester);
          check(atEnd).containsKey('markEndx');
          await tester.fling(
            find.byType(ChatTimelineViewport),
            const Offset(0, 400),
            2000,
          );
          await _settle(tester);
          final place = _lines(tester);
          check(place)
            ..isNotEmpty()
            ..not((it) => it.containsKey('markEndx'));

          active.set(chat('next', 'markNextx At noon.'));
          await _settle(tester);
          change(app);
          // The place in the chat left is kept before the page hears of it.
          if (leaves) active.set(chat('last', 'markLastx At six.'));
          await _settle(tester);
          active.set(read);
          // A kept place is found over some frames.
          for (var frame = 0; frame < 30; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
          }

          check(_lines(tester)).deepEquals(stays ? place : atEnd);
        } finally {
          await close();
        }
      });
    }
  });
}

final class _Value<T> extends Notifier<T> {
  _Value(this._first);
  final T Function() _first;

  @override
  T build() => _first();
  void set(T value) => state = value;
}

final _client = NotifierProvider<_Value<ApiService>, ApiService>(
  () => _Value(_Api.new),
);
final _signedIn = NotifierProvider<_Value<User?>, User?>(
  () => _Value(
    () => const User(
      id: 'me',
      username: 'me',
      email: 'me@example.test',
      role: 'user',
    ),
  ),
);

/// Prepares text at once, or once [_gate] opens while [hold] is on.
class _HeldCompiler extends MarkdownCompileService {
  _HeldCompiler() : super(workerManager: WorkerManager());

  bool hold = false;
  final _gate = Completer<void>();
  void open() => _gate.complete();

  @override
  bool shouldPrepareSynchronously(String content, {bool widgetTest = false}) =>
      !hold;

  @override
  Future<String> prepareContent(
    String content, {
    required bool streaming,
    bool allowSynchronous = false,
    bool widgetTest = false,
  }) async {
    if (hold) await _gate.future;
    return prepareMarkdownContent(content, streaming: streaming);
  }
}

/// Frames for the page's own work, which waits on nothing but the test's clock,
/// and for the words of an answer to be out.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 48; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// Frames in which the last word of an answer that has ended is out, and its
/// buttons with it.
Future<void> _wholeAnswer(WidgetTester tester) async {
  for (var i = 0; i < 40; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
  check(find.byKey(const ValueKey('actions')).evaluate()).isNotEmpty();
}

Future<({ProviderContainer app, Future<void> Function() close})> _open(
  WidgetTester tester, {
  bool newChat = false,
  bool realCore = false,
  MarkdownCompileService? compiler,
  HermesBackendService? hermes,
  Model model = const Model(id: 'alpha', name: 'Alpha'),
  List<Override> more = const [],
}) async {
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final errorBuilder = ErrorWidget.builder;
  final onError = FlutterError.onError;
  final db = AppDatabase(
    DatabaseConnection(
      NativeDatabase.memory(),
      closeStreamsSynchronously: true,
    ),
  );
  await pumpDatabaseOperation(
    tester,
    () => db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'stored',
            title: 'A chat',
            createdAt: 1,
            updatedAt: 1,
          ),
        ),
  );
  final container = ProviderContainer(
    overrides: [
      if (compiler != null)
        markdownCompileServiceProvider.overrideWithValue(compiler),
      apiServiceProvider.overrideWith((ref) => ref.watch(_client)),
      if (realCore)
        ...openWebUiStorageOpenOverrides(database: db)
      else
        appDatabaseProvider.overrideWith((ref) => db),
      syncEngineProvider.overrideWith(_Engine.new),
      isAuthenticatedProvider2.overrideWithValue(true),
      reviewerModeProvider.overrideWithValue(false),
      selectedModelProvider.overrideWith(
        hermes == null ? () => _Selected(model) : _HermesModel.new,
      ),
      if (hermes != null) ...[
        hermesConfigProvider.overrideWith(_Hermes.new),
        hermesApiServiceProvider.overrideWithValue(hermes),
      ],
      activeConversationProvider.overrideWith(
        () => _Active(newChat ? null : _chat('stored')),
      ),
      if (!realCore)
        chatMessagesProvider.overrideWith(() => _Messages(const [])),
      optimizedStorageServiceProvider.overrideWithValue(_Storage()),
      isOnlineProvider.overrideWithValue(true),
      conversationsProvider.overrideWith(_Conversations.new),
      modelsProvider.overrideWith(
        hermes == null ? _Models.new : _HermesModels.new,
      ),
      foldersProvider.overrideWith(_Folders.new),
      toolsListProvider.overrideWith(_Tools.new),
      personalizationSettingsProvider.overrideWith(_Pers.new),
      directConnectionProfilesProvider.overrideWith(_NoProfiles.new),
      currentUserProvider2.overrideWith((ref) => ref.watch(_signedIn)),
      ...more,
    ],
  );
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const ChatPage(),
      ),
    ),
  );
  await _settle(tester);
  return (
    app: container,
    close: () async {
      container.read(chatMessagesProvider.notifier)
        ..clearMessages()
        ..finishStreaming();
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await _settle(tester);
      await pumpDatabaseOperation(tester, db.close);
      ErrorWidget.builder = errorBuilder;
      FlutterError.onError = onError;
    },
  );
}
