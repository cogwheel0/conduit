/// After an answer's last word nothing on the page moves by itself: what a
/// server still sends (ids, suggestions, the chat's own id) leaves every line
/// where it was.
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/views/chat_page.dart';
import 'package:conduit/features/chat/widgets/answer_words.dart'
    show AnswerWholeNotification;
import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit/shared/widgets/markdown/markdown_compile_service.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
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
import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:conduit/shared/widgets/markdown/renderer/formula_picture.dart';
import 'package:conduit/shared/widgets/markdown/renderer/latex_rendering_server.dart';
import 'package:flutter_tex/flutter_tex.dart' show MathInputType;
import 'package:flutter_tex/src/tex_server/tex_rendering_cache.dart';
import 'package:flutter_tex/src/tex_server/tex_rendering_queue.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/native_database.dart';
import '../../../support/temporary_folder.dart';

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
  @override
  Model? build() => const Model(id: 'alpha', name: 'Alpha');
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
      if (mark != null && top > 90 && top < 700) lines[mark] = top;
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
          await tester.pump();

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

  group('a formula', () {
    // As the app's engine draws a fraction, three lines tall.
    const svg =
        '<svg xmlns="http://www.w3.org/2000/svg" width="9ex" height="12ex" '
        'viewBox="0 0 900 1200"><path d="M0 0h900v1200H0z"/></svg>';

    setUp(LatexRenderingServer.debugReset);
    tearDown(LatexRenderingServer.debugReset);

    /// Has the engine answer [tex] once the test completes what it gives.
    Completer<String> held(String tex) {
      final answer = Completer<String>();
      TexRenderingCache.render(
        math: tex,
        mathInputType: MathInputType.teX,
        onMissing: () =>
            TexRenderingRequest(future: answer.future, cancel: () {}),
      ).future.ignore();
      return answer;
    }

    Future<void> endWith(
      WidgetTester tester,
      ChatMessagesNotifier chat,
      String tex,
    ) async {
      await tester.enterText(find.byType(TextField), 'markAskedx tides?');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await _settle(tester);
      chat.appendToLastMessage('markBeforex\n\n\$\$$tex\$\$\n\nmarkAfterx');
      await tester.pump(const Duration(milliseconds: 400));
      chat.finishStreaming();
      await tester.pump(const Duration(milliseconds: 16));
    }

    final buttons = find.byKey(const ValueKey('actions'));
    final drawn = find.descendant(
      of: find.byType(FormulaPicture),
      matching: find.byType(CustomPaint),
    );

    /// The engine's answer has arrived; its picture is decoded now.
    Future<void> decoded(WidgetTester tester) async {
      await tester.pump(const Duration(milliseconds: 16));
      await tester.runAsync(() => FormulaPicture.settled);
    }

    for (final (name, started) in [
      ('when the engine starts late', false),
      ('when the engine draws late', true),
    ]) {
      testWidgets('is drawn without a touch, with its answer\'s others and '
          'nothing above it moved, $name', (tester) async {
        final start = Completer<void>();
        LatexRenderingServer.debugStartOverride = () => start.future;
        if (started) start.complete();
        final (:app, :close) = await _open(tester);
        try {
          final first = held('\\frac{a}{${started ? 1 : 2}}');
          final second = held('\\frac{c}{${started ? 1 : 2}}');
          await endWith(
            tester,
            app.read(chatMessagesProvider.notifier),
            '\\frac{a}{${started ? 1 : 2}}\$\$\n\nmarkBetweenx\n\n'
            '\$\$\\frac{c}{${started ? 1 : 2}}',
          );
          final pictures = drawn.evaluate().length;
          for (var i = 0; i < 70; i++) {
            await tester.pump(const Duration(milliseconds: 16));
          }
          check(buttons.evaluate()).isNotEmpty();
          final before = _lines(tester);
          check(before.keys).deepEquals([
            'markAskedx',
            'markBeforex',
            'markBetweenx',
            'markAfterx',
          ]);

          if (!started) start.complete();
          first.complete(svg);
          await decoded(tester);
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'one of two', _lines(tester)).deepEquals(before);
          }
          final finger = await tester.startGesture(const Offset(200, 600));
          second.complete(svg);
          await decoded(tester);
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'under a finger', _lines(tester)).deepEquals(before);
          }
          await finger.up();
          final places = <String>{};
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            places.add('${_lines(tester)}');
          }
          final after = _lines(tester);
          check(
            because: 'at most two pictures of the page',
            places.length,
          ).isLessOrEqual(2);
          check(drawn.evaluate().length).equals(pictures + 2);
          check(after['markBeforex']).equals(before['markBeforex']);
          check(after['markBetweenx']!)
              .isGreaterThan(before['markBetweenx']! + 20);
        } finally {
          await close();
        }
      });
    }

    testWidgets('above the page as it is drawn moves nothing on it', (
      tester,
    ) async {
      final start = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => start.future;
      final (:app, :close) = await _open(tester);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        final answer = held(r'\frac{d}{1}');
        await endWith(
          tester,
          chat,
          '\\frac{d}{1}\$\$\n\n${_answer(6)}\n\n\$\$\\frac{d}{1}',
        );
        await _settle(tester);
        await tester.fling(
          find.byType(ChatTimelineViewport),
          const Offset(0, -500),
          1500,
        );
        await _settle(tester);
        final before = _lines(tester);
        check(before).isNotEmpty();
        check(before).not((it) => it.containsKey('markBeforex'));
        check(before).not((it) => it.containsKey('markAfterx'));

        start.complete();
        answer.complete(svg);
        await decoded(tester);
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'frame $i', _lines(tester)).deepEquals(before);
        }
        check(drawn.evaluate()).isNotEmpty();
      } finally {
        await close();
      }
    });

    testWidgets('of a chat that is opened is drawn without a touch, and the '
        'chat stays at its end', (tester) async {
      final start = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => start.future;
      final (:app, :close) = await _open(tester);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        final answer = held(r'\frac{e}{1}');
        chat.addMessages([
          for (final role in ['user', 'assistant'])
            ChatMessage(
              id: role,
              role: role,
              content: role == 'user'
                  ? 'markAskedx tides?'
                  : '${_answer(6)}\n\n\$\$\\frac{e}{1}\$\$\n\nmarkAfterx',
              timestamp: DateTime.utc(2026, 7, 13),
            ),
        ]);
        await _settle(tester);
        check(LatexRenderingServer.debugStartInvocationCount).equals(1);
        check(buttons.evaluate()).isNotEmpty();
        final pictures = drawn.evaluate().length;
        final at = _lines(tester)['markAfterx'];
        check(at).isNotNull();

        start.complete();
        answer.complete(svg);
        await decoded(tester);
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'frame $i', _lines(tester)['markAfterx']).equals(at);
        }
        check(drawn.evaluate().length).equals(pictures + 1);
      } finally {
        await close();
      }
    });

    testWidgets('comes with the buttons when the engine runs', (tester) async {
      LatexRenderingServer.debugStartOverride = () async {};
      await LatexRenderingServer.ensureStarted();
      final (:app, :close) = await _open(tester);
      try {
        final answer = held(r'\frac{b}{3}');
        await endWith(
          tester,
          app.read(chatMessagesProvider.notifier),
          r'\frac{b}{3}',
        );
        await tester.pump(const Duration(milliseconds: 100));
        check(buttons.evaluate()).isEmpty();
        answer.complete(svg);
        await decoded(tester);
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 16));
        check(buttons.evaluate()).isNotEmpty();
        final before = _lines(tester);
        check(before).containsKey('markAfterx');
        for (var frame = 0; frame < 30; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'frame $frame', _lines(tester)).deepEquals(before);
        }
      } finally {
        await close();
      }
    });

    testWidgets('one of two is drawn at once while the answer runs, and with '
        'the other and the buttons once it has ended', (tester) async {
      LatexRenderingServer.debugStartOverride = () async {};
      await LatexRenderingServer.ensureStarted();
      final (:app, :close) = await _open(tester);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        final [early, first, second] = [
          for (final n in [1, 2, 3]) held('\\frac{h}{$n}'),
        ];
        await tester.enterText(find.byType(TextField), 'markAskedx tides?');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
        await _settle(tester);
        final none = drawn.evaluate().length;
        chat.appendToLastMessage(
          'markBeforex\n\n\$\$\\frac{h}{1}\$\$\n\nmarkBetweenx\n\n'
          '\$\$\\frac{h}{2}\$\$\n\nmarkUnderx\n\n'
          '\$\$\\frac{h}{3}\$\$\n\nmarkAfterx',
        );
        await tester.pump(const Duration(milliseconds: 400));
        early.complete(svg);
        await decoded(tester);
        await tester.pump(const Duration(milliseconds: 16));
        check(because: 'it runs', drawn.evaluate().length).equals(none + 1);

        chat.finishStreaming();
        await tester.pump(const Duration(milliseconds: 16));
        final before = _lines(tester);
        check(before).containsKey('markAfterx');
        first.complete(svg);
        await decoded(tester);
        for (var ms = 0; ms < 200; ms += 16) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'one, $ms ms', _lines(tester)).deepEquals(before);
          check(because: 'one, $ms ms', buttons.evaluate()).isEmpty();
        }
        second.complete(svg);
        await decoded(tester);
        final frames = <(int, bool)>{};
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          frames.add((
            drawn.evaluate().length - none,
            buttons.evaluate().isNotEmpty,
          ));
        }
        check(frames.difference({(1, false)})).deepEquals({(3, true)});
        check(_lines(tester)['markBeforex']).equals(before['markBeforex']);
      } finally {
        await close();
      }
    });

    testWidgets('of an answer being written waits for the finger, not for the '
        'answer\'s others', (tester) async {
      LatexRenderingServer.debugStartOverride = () async {};
      await LatexRenderingServer.ensureStarted();
      final (:app, :close) = await _open(tester);
      final chat = app.read(chatMessagesProvider.notifier);
      try {
        final first = held(r'\frac{n}{1}');
        held(r'\frac{n}{2}');
        await tester.enterText(find.byType(TextField), 'markAskedx tides?');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
        await _settle(tester);
        final none = drawn.evaluate().length;
        chat.appendToLastMessage(
          'markBeforex\n\n\$\$\\frac{n}{1}\$\$\n\nmarkBetweenx\n\n'
          '\$\$\\frac{n}{2}\$\$\n\nmarkAfterx',
        );
        await _settle(tester);
        final before = _lines(tester);
        check(before).containsKey('markBetweenx');

        final finger = await tester.startGesture(const Offset(200, 600));
        first.complete(svg);
        await decoded(tester);
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'under a finger', _lines(tester)).deepEquals(before);
        }
        await finger.up();
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 16));
        check(drawn.evaluate().length).equals(none + 1);
        check(_lines(tester)['markBeforex']).equals(before['markBeforex']);
      } finally {
        await close();
      }
    });

    for (final upperFirst in [true, false]) {
      testWidgets('in each of two answers in view: nothing above the upper one '
          'moves, the ${upperFirst ? 'upper' : 'lower'} ready first', (
        tester,
      ) async {
        final start = Completer<void>();
        LatexRenderingServer.debugStartOverride = () => start.future;
        final (:app, :close) = await _open(tester);
        try {
          final n = upperFirst ? 1 : 2;
          final upper = held('\\frac{k}{$n}');
          final lower = held('\\frac{m}{$n}');
          app.read(chatMessagesProvider.notifier).addMessages([
            for (final (id, role, content) in [
              ('q1', 'user', 'markAskedx tides?'),
              ('a1', 'assistant', 'markBeforex\n\n\$\$\\frac{k}{$n}\$\$'),
              ('q2', 'user', 'markAgainx and then?'),
              (
                'a2',
                'assistant',
                'markSecondx\n\n\$\$\\frac{m}{$n}\$\$\n\n${_answer(8)}',
              ),
            ])
              ChatMessage(
                id: id,
                role: role,
                content: content,
                timestamp: DateTime.utc(2026, 7, 13),
              ),
          ]);
          await _settle(tester);
          for (var i = 0; i < 6; i++) {
            await tester.fling(
              find.byType(ChatTimelineViewport),
              const Offset(0, 500),
              4000,
            );
            await _settle(tester);
          }
          final before = _lines(tester);
          check(before)
            ..containsKey('markBeforex')
            ..containsKey('markSecondx');
          final pictures = drawn.evaluate().length;

          final finger = await tester.startGesture(const Offset(200, 600));
          start.complete();
          for (final answer in upperFirst ? [upper, lower] : [lower, upper]) {
            answer.complete(svg);
            await decoded(tester);
            await tester.pump(const Duration(milliseconds: 16));
          }
          check(_lines(tester)).deepEquals(before);
          await finger.up();
          await _settle(tester);

          check(drawn.evaluate().length).equals(pictures + 2);
          final after = _lines(tester);
          check(after['markBeforex']).equals(before['markBeforex']);
          check(after['markSecondx']!).isGreaterThan(before['markSecondx']!);
        } finally {
          await close();
        }
      });
    }

    for (final (where, pinned) in [
      ('a pinned question', true),
      ('the place a finger left', false),
    ]) {
      testWidgets('in each of two answers above the page moves nothing under '
          '$where', (tester) async {
        final start = Completer<void>();
        LatexRenderingServer.debugStartOverride = () => start.future;
        final (:app, :close) = await _open(tester);
        final chat = app.read(chatMessagesProvider.notifier);
        try {
          final n = pinned ? 1 : 2;
          final answers = [held('\\frac{u}{$n}'), held('\\frac{v}{$n}')];
          chat.addMessages([
            for (final (i, letter) in ['u', 'v'].indexed) ...[
              ChatMessage(
                id: 'q$i',
                role: 'user',
                content: 'And then?',
                timestamp: DateTime.utc(2026, 7, 13),
              ),
              ChatMessage(
                id: 'a$i',
                role: 'assistant',
                content: 'So.\n\n\$\$\\frac{$letter}{$n}\$\$\n\nThere.',
                timestamp: DateTime.utc(2026, 7, 13),
              ),
            ],
          ]);
          await _settle(tester);
          await tester.enterText(find.byType(TextField), 'markAskedx tides?');
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
          await _settle(tester);
          chat
            ..appendToLastMessage(_answer(20))
            ..finishStreaming();
          await _settle(tester);
          if (!pinned) {
            await tester.timedDragFrom(
              const Offset(200, 400),
              const Offset(0, -90),
              const Duration(milliseconds: 160),
            );
            await _settle(tester);
          }
          final before = _lines(tester);
          check(before).isNotEmpty();
          final pictures = drawn.evaluate().length;

          start.complete();
          for (final answer in answers) {
            answer.complete(svg);
          }
          await decoded(tester);
          for (var frame = 0; frame < 30; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'frame $frame', _lines(tester)).deepEquals(before);
          }
          for (final letter in ['u', 'v']) {
            check(
              find.text('\\frac{$letter}{$n}', skipOffstage: false).evaluate(),
            ).isEmpty();
          }
          check(
            find
                .descendant(
                  of: find.byType(FormulaPicture, skipOffstage: false),
                  matching: find.byType(CustomPaint, skipOffstage: false),
                  skipOffstage: false,
                )
                .evaluate(),
          ).length.equals(2);
          check(pictures).equals(0);
        } finally {
          await close();
        }
      });
    }

    testWidgets('within a line that stood on the next one as its source moves '
        'nothing above it', (tester) async {
      final start = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => start.future;
      final (:app, :close) = await _open(tester);
      try {
        const tex = r'\frac{wwwwwwwwww}{wwwwwwwwww}';
        final answer = held(tex);
        app.read(chatMessagesProvider.notifier).addMessages([
          for (final (id, role, content) in [
            ('q1', 'user', 'markAskedx tides?'),
            (
              'a1',
              'assistant',
              '${_answer(9)}\n\nmarkBeforex\n\nmarkIx tide '
                  '\$$tex\$ turns.\n\nmarkAfterx\n\n${_answer(9)}',
            ),
          ])
            ChatMessage(
              id: id,
              role: role,
              content: content,
              timestamp: DateTime.utc(2026, 7, 13),
            ),
        ]);
        await _settle(tester);
        for (var i = 0; i < 40; i++) {
          final at = _lines(tester)['markIx'];
          if (at != null && at > 250) break;
          await tester.timedDragFrom(
            const Offset(200, 300),
            const Offset(0, 200),
            const Duration(milliseconds: 160),
          );
          await _settle(tester);
        }
        final before = _lines(tester);
        check(before)
          ..containsKey('markBeforex')
          ..containsKey('markIx')
          ..containsKey('markAfterx');
        double left(Finder of) => tester.getTopLeft(of).dx;
        // The source is too wide to stand beside the words.
        check(left(find.text(tex))).isLessThan(40);

        start.complete();
        answer.complete(svg);
        await decoded(tester);
        for (var frame = 0; frame < 10; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          final now = _lines(tester);
          check(
            because: 'frame $frame',
            {for (final line in ['markBeforex', 'markIx']) line: now[line]},
          ).deepEquals({
            for (final line in ['markBeforex', 'markIx'])
              line: before[line],
          });
        }
        await _settle(tester);
        check(find.text(tex).evaluate()).isEmpty();
        check(left(drawn.last)).isGreaterThan(60);
      } finally {
        await close();
      }
    });

    testWidgets('once drawn stays drawn, whatever builds it anew', (
      tester,
    ) async {
      final start = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => start.future;
      final (:app, :close) = await _open(tester);
      try {
        final answer = held(r'\frac{f}{1}');
        await endWith(
          tester,
          app.read(chatMessagesProvider.notifier),
          '\\frac{f}{1}\$\$\n\n${_answer(12)}\n\n\$\$\\frac{f}{1}',
        );
        await _settle(tester);
        start.complete();
        await tester.pump(const Duration(milliseconds: 16));
        answer.complete(svg);
        await decoded(tester);
        await _settle(tester);
        final source = find.text(r'\frac{f}{1}');
        final pictures = drawn.evaluate().length;
        check(pictures).isGreaterThan(0);
        check(source.evaluate()).isEmpty();

        void stays(String because) {
          check(because: because, source.evaluate()).isEmpty();
          check(because: because, drawn.evaluate().length).equals(pictures);
        }

        // Rests on words: a selection starts, and the text is built again.
        for (final at in [
          tester.getCenter(find.textContaining('markBeforex')),
          const Offset(200, 600),
        ]) {
          final finger = await tester.startGesture(at);
          for (var i = 0; i < 70; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            stays('a finger is down at $at, frame $i');
          }
          await finger.up();
          await _settle(tester);
          stays('the finger is up');
        }

        tester.platformDispatcher.textScaleFactorTestValue = 1.1;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await tester.pump(const Duration(milliseconds: 16));
        stays('the text has another size');

        app.read(_client.notifier).set(_Api(url: 'https://other.test'));
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          stays('the server is reached another way, frame $i');
        }

        final list = find.byType(ChatTimelineViewport);
        for (final way in [-3000.0, 6000.0]) {
          await tester.fling(list, Offset(0, way.sign * 500), way.abs());
          for (var i = 0; i < 120; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            check(because: 'scrolling, frame $i', source.evaluate()).isEmpty();
          }
        }
        stays('scrolled out and in');
      } finally {
        await close();
      }
    });

    testWidgets('takes the place of its source in one frame', (tester) async {
      final start = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => start.future;
      final (:app, :close) = await _open(tester);
      try {
        final answer = held(r'\frac{g}{1}');
        await endWith(
          tester,
          app.read(chatMessagesProvider.notifier),
          r'\frac{g}{1}',
        );
        await _settle(tester);
        final source = find.text(r'\frac{g}{1}');
        final pictures = drawn.evaluate().length;
        start.complete();
        await tester.pump(const Duration(milliseconds: 16));
        // One not decoded by an earlier test.
        answer.complete(
          svg.replaceFirst('900v', '899v').replaceFirst('h900', 'h899'),
        );
        var both = 0;
        Future<void> frames() async {
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            final isDrawn = drawn.evaluate().length > pictures;
            check(
              because: 'one of the two',
              source.evaluate().isEmpty,
            ).equals(isDrawn);
            if (isDrawn) both++;
          }
        }

        await frames();
        await tester.runAsync(() => FormulaPicture.settled);
        await frames();
        check(both).isGreaterThan(5);
      } finally {
        await close();
      }
    });
  });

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
      const AnswerWholeNotification().dispatch(
        tester.element(find.text('And in winter?')),
      );
      await tester.pump();
      check(ended()).isFalse();
      turn.over();
      await _settle(tester);
    } finally {
      await close();
    }
  });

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
            ..appendToLastMessage('\n\n$rest\n\nmarkLastx words.')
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
          for (var frame = 0; frame < 20; frame++) {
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

    for (final MapEntry(key: what, value: (stays, change)) in {
      'for the same account keeps the place in another chat': changes.values
          .elementAt(0),
      'for another server keeps no place': changes.values.elementAt(1),
      'for another user keeps no place': changes.values.elementAt(2),
    }.entries) {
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

/// Frames for the page's own work, which waits on nothing but the test's clock.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 400));
  }
}

Future<({ProviderContainer app, Future<void> Function() close})> _open(
  WidgetTester tester, {
  bool newChat = false,
  bool realCore = false,
  MarkdownCompileService? compiler,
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
      selectedModelProvider.overrideWith(_Selected.new),
      activeConversationProvider.overrideWith(
        () => _Active(newChat ? null : _chat('stored')),
      ),
      if (!realCore)
        chatMessagesProvider.overrideWith(() => _Messages(const [])),
      optimizedStorageServiceProvider.overrideWithValue(_Storage()),
      isOnlineProvider.overrideWithValue(true),
      conversationsProvider.overrideWith(_Conversations.new),
      modelsProvider.overrideWith(_Models.new),
      foldersProvider.overrideWith(_Folders.new),
      toolsListProvider.overrideWith(_Tools.new),
      personalizationSettingsProvider.overrideWith(_Pers.new),
      directConnectionProfilesProvider.overrideWith(_NoProfiles.new),
      currentUserProvider2.overrideWith((ref) => ref.watch(_signedIn)),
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
