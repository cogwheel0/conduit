part of 'chat_page_answer_end_test.dart';

/// Where a question stands from the press on Save.
void _edits() {
  // A question asked now has the time above it after a pause of an hour.
  for (final (what, hermes, refused, ago) in [
    ('Open WebUI', false, false, Duration.zero),
    ('Open WebUI, after a pause', false, false, const Duration(minutes: 90)),
    ('Open WebUI, on another day', false, false, const Duration(days: 3)),
    ('Hermes', true, false, Duration.zero),
    ('Hermes, after a pause', true, false, const Duration(minutes: 90)),
    ('Hermes, on another day', true, false, const Duration(days: 3)),
    ('Hermes, which refuses it', true, true, const Duration(days: 3)),
  ]) {
    testWidgets('a question that is edited near the end only goes up: $what', (
      tester,
    ) async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final gateway = hermes ? _HeldGateway() : null;
      final (:app, :close) = await _open(
        tester,
        realCore: true,
        hermes: gateway,
      );
      final chat = app.read(chatMessagesProvider.notifier);
      final server = _WritingServer();
      app.read(_client).dio
        ..httpClientAdapter = server
        ..interceptors.clear();
      final then = DateTime.now().subtract(ago);
      ChatMessage said(String id, String role, String content) => ChatMessage(
        id: id,
        role: role,
        content: content,
        timestamp: then,
        metadata: {if (hermes && role == 'assistant') 'transport': 'hermes'},
      );
      final before = [
        said('q0', 'user', 'And before?'),
        said('a0', 'assistant', _answer(9)),
        said('q', 'user', 'markAskedx tides?'),
        said('a', 'assistant', 'markOldx At noon.'),
        said('q2', 'user', 'And tomorrow?'),
        said('a2', 'assistant', 'markLaterx At one.'),
      ];
      final list = find.byType(ChatTimelineViewport);
      // Of its bubble, under the time line where it has one.
      double top() => tester
          .getTopLeft(
            find.descendant(
              of: find.byWidgetPredicate(
                (it) =>
                    it is UserMessageBubble &&
                    (it.message.id == 'q' ||
                        it.message.content == 'markEditedx and in winter?'),
              ),
              matching: find.byKey(const Key('user-message-bubble-surface')),
            ),
          )
          .dy;
      try {
        final open = _chat('stored').copyWith(messages: before);
        app
            .read(activeConversationProvider.notifier)
            .set(
              hermes
                  ? markNativeHermesConversation(
                      open.copyWith(
                        id: 'local:hermes_session',
                        metadata: const {
                          'backend': 'hermes',
                          'hermesSessionId': 'session',
                        },
                      ),
                    )
                  : open,
            );
        await _settle(tester);
        await tester
            .widget<ConduitContextMenu>(
              find
                  .ancestor(
                    of: find.text('markAskedx tides?'),
                    matching: find.byType(ConduitContextMenu),
                  )
                  .first,
            )
            .actions
            .singleWhere((it) => it.label == AppLocalizationsEn().edit)
            .onSelected();
        await _settle(tester);
        await tester.enterText(
          find.descendant(of: list, matching: find.byType(TextField)),
          'markEditedx and in winter?',
        );
        await tester.pump();
        final pressed = top();
        final tops = [pressed];
        await tester.tap(find.text(AppLocalizationsEn().save));
        Future<void> frames() async {
          for (var i = 0; i < 40; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            tops.add(top());
          }
        }

        await frames();
        for (final (i, now) in tops.indexed.skip(1)) {
          check(because: 'frame $i', now).isLessOrEqual(tops[i - 1] + .5);
        }
        check(top()).isLessThan(pressed - 100);
        check(chat.state.last.isStreaming).isTrue();
        check(find.text('markEditedx and in winter?').evaluate()).isNotEmpty();
        // The first message's isn't built.
        final line = find.byType(TranscriptTimeLine);
        check(line.evaluate().length).equals(ago == Duration.zero ? 0 : 1);
        if (ago != Duration.zero) {
          check(tester.getTopLeft(line).dy).isLessThan(top());
        }

        if (refused) {
          gateway!.read.completeError(StateError('No.'));
          await frames();
          check(
            chat.state.map((it) => it.content),
          ).deepEquals(before.map((it) => it.content));
          check(_lines(tester)).containsKey('markOldx');
          check(line.evaluate()).isEmpty();
          check(
            tester
                .widget<EditableText>(
                  find.descendant(of: list, matching: find.byType(EditableText)),
                )
                .controller
                .text,
          ).equals('markEditedx and in winter?');
        } else {
          final place = top();
          gateway?.read.complete();
          await frames();
          check(chat.state.last.isStreaming).isTrue();
          check(top()).isCloseTo(place, .5);
        }
      } finally {
        server.end();
        await _settle(tester);
        chat.finishStreaming();
        await _settle(tester);
        await close();
      }
    });
  }
}

/// A question that stands at the top already, and is edited there.
void _editedAtTheTop() {
  testWidgets('a question that was sent, and is edited more than an hour later '
      'where it stands, never goes down', (tester) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final answer = StreamController<HermesRunEvent>();
    final gateway = _HeldGateway()
      ..read.complete()
      ..answers = answer.stream
      ..stored = [
        {'id': 1, 'role': 'user', 'content': 'And before?'},
        {'id': 2, 'role': 'assistant', 'content': _answer(9)},
        {'id': 3, 'role': 'user', 'content': 'markSentx tides?'},
        {'id': 4, 'role': 'assistant', 'content': 'markAnsweredx At six.'},
      ];
    final (:app, :close) = await _open(
      tester,
      realCore: true,
      hermes: gateway,
    );
    final chat = app.read(chatMessagesProvider.notifier);
    double top() => tester
        .getTopLeft(find.byKey(const Key('user-message-bubble-surface')).last)
        .dy;
    try {
      app
          .read(activeConversationProvider.notifier)
          .set(
            markNativeHermesConversation(
              _chat('stored').copyWith(
                id: 'local:hermes_session',
                metadata: const {
                  'backend': 'hermes',
                  'hermesSessionId': 'session',
                },
                messages: [
                  for (final (id, content) in [
                    ('q0', 'And before?'),
                    ('a0', _answer(9)),
                  ])
                    ChatMessage(
                      id: id,
                      role: id.startsWith('q') ? 'user' : 'assistant',
                      content: content,
                      timestamp: DateTime.now(),
                    ),
                ],
              ),
            ),
          );
      await _settle(tester);
      await tester.enterText(find.byType(TextField), 'markSentx tides?');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await _settle(tester);
      answer
        ..add(const HermesTokenDelta('markAnsweredx At six.'))
        ..add(const HermesRunDone())
        ..close().ignore();
      await _settle(tester);
      check(chat.state.last.content).equals('markAnsweredx At six.');
      final sent = top();
      check(sent).isLessThan(150);

      final then = DateTime.now().subtract(const Duration(minutes: 90));
      chat.setMessages([
        for (final message in chat.state) message.copyWith(timestamp: then),
      ]);
      await _settle(tester);
      check(top()).equals(sent);

      await tester
          .widget<ConduitContextMenu>(
            find
                .ancestor(
                  of: find.text('markSentx tides?'),
                  matching: find.byType(ConduitContextMenu),
                )
                .first,
          )
          .actions
          .singleWhere((it) => it.label == AppLocalizationsEn().edit)
          .onSelected();
      await _settle(tester);
      await tester.enterText(
        find.descendant(
          of: find.byType(ChatTimelineViewport),
          matching: find.byType(TextField),
        ),
        'markEditedx and in winter?',
      );
      await tester.pump();
      gateway.answers = null;
      var last = top();
      await tester.tap(find.text(AppLocalizationsEn().save));
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        check(because: 'frame $i', top()).isLessOrEqual(last + .5);
        last = top();
      }
      check(find.text('markEditedx and in winter?').evaluate()).isNotEmpty();
      check(chat.state.last.isStreaming).isTrue();
      check(find.byType(TranscriptTimeLine).evaluate()).isNotEmpty();
      check(last).isCloseTo(sent, .5);
    } finally {
      chat.finishStreaming();
      await _settle(tester);
      await close();
    }
  });
}

class _HermesModel extends SelectedModel {
  @override
  Model? build() => hermesSyntheticModel();
}

class _HermesModels extends Models {
  @override
  Future<List<Model>> build() async => [hermesSyntheticModel()];
}

const _hermesConfig = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example.test',
  apiKey: 'key',
);

class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => _hermesConfig;

  @override
  Future<void> waitForSecretsHydration() async {}

  @override
  Future<String> ensureSessionKey() async => 'memory';

  @override
  String documentTrustPrincipalId() => 'principal';
}

/// Hermes over its Desktop Gateway, whose history is there once [read]
/// completes. It never takes a turn.
class _HeldGateway extends HermesApiService
    implements HermesDesktopTurnService {
  _HeldGateway() : super(config: _hermesConfig);

  final read = Completer<void>();

  /// What it answers a turn with, if it takes one.
  Stream<HermesRunEvent>? answers;

  /// What it stores, where that is another chat.
  List<Map<String, dynamic>>? stored;

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async {
    await read.future;
    if (stored case final rows?) return rows;
    return [
      {'id': 1, 'role': 'user', 'content': 'And before?'},
      {'id': 2, 'role': 'assistant', 'content': _answer(9)},
      {'id': 3, 'role': 'user', 'content': 'markAskedx tides?'},
      {'id': 4, 'role': 'assistant', 'content': 'markOldx At noon.'},
      {'id': 5, 'role': 'user', 'content': 'And tomorrow?'},
      {'id': 6, 'role': 'assistant', 'content': 'markLaterx At one.'},
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(String id) =>
      getSessionMessages(id);

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) => throw StateError('The edit stays in its session.');

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) => switch (answers) {
    final answer? => Future.value(
      HermesResponseStream(events: answer, sessionId: sessionId),
    ),
    null => Completer<HermesResponseStream>().future,
  };
}
