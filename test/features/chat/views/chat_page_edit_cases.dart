part of 'chat_page_answer_end_test.dart';

const _stopped = 'Hermes, and stopped before that has it';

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
    (_stopped, true, true, const Duration(days: 3)),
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
          final stops = what == _stopped;
          stops
              ? app.read(stopGenerationSettledProvider)().ignore()
              : gateway!.read.completeError(StateError('No.'));
          await frames();
          // A Stop is no news.
          check(
            find.byType(SnackBar).evaluate().length,
          ).equals(stops ? 0 : 1);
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
  _standsAtTheTop(
    'is edited more than an hour later where it stands, never goes down',
    refused: false,
  );
  _standsAtTheTop(
    'whose answer is asked for again, stays with it once Hermes has gone',
    refused: true,
  );
}

void _standsAtTheTop(String what, {required bool refused}) {
  testWidgets('a question that was sent, and $what', (tester) async {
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

      if (refused) {
        final shown = _lines(tester);
        check(shown.keys).contains('markAnsweredx');
        gateway.isGone = true;
        tester
            .widget<AssistantMessageWidget>(
              find.byType(AssistantMessageWidget).last,
            )
            .onRegenerate!();
        for (var i = 0; i < 60; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          check(because: 'frame $i', top()).equals(sent);
        }
        check(
          find.text(AppLocalizationsEn().channelSendError).evaluate(),
        ).isNotEmpty();
        check(_lines(tester)).deepEquals(shown);
        return;
      }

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

/// What somebody reads further up as an answer below is asked for again.
void _askedAgain() {
  testWidgets('nothing is held for an answer that cannot be asked for again', (
    tester,
  ) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final (:app, :close) = await _open(
      tester,
      realCore: true,
      hermes: _HeldGateway(),
    );
    final chat = app.read(chatMessagesProvider.notifier);
    try {
      final long = 'markOldx At noon.${'\n\nAnd on.' * 12}';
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
                    ('q', 'markAskedx tides?'),
                    ('a', long),
                  ])
                    ChatMessage(
                      id: id,
                      role: id.startsWith('q') ? 'user' : 'assistant',
                      content: content,
                      timestamp: DateTime(2026, 11, 7),
                      // One that nobody here can send again.
                      files: id == 'q'
                          ? const [
                              {'type': 'file', 'source': 'hermes_desktop_file', 'name': 'log.pdf'},
                            ]
                          : null,
                    ),
                ],
              ),
            ),
          );
      await _settle(tester);
      for (var i = 0; (_lines(tester)['markAskedx'] ?? 0) < 400; i++) {
        check(i).isLessThan(40);
        await tester.timedDragFrom(
          tester.getCenter(find.byType(ChatTimelineViewport)),
          const Offset(0, 120),
          const Duration(milliseconds: 160),
        );
        await _settle(tester);
      }
      void answer(String words) => chat.updateMessageById(
        'a',
        (ChatMessage it) => it.copyWith(content: words),
      );
      answer('markOldx At noon.');
      await _settle(tester);
      final without = _lines(tester);
      answer(long);
      await _settle(tester);
      // Further down than the short answer lets it stand.
      await tester.timedDragFrom(
        tester.getCenter(find.byType(ChatTimelineViewport)),
        const Offset(0, -120),
        const Duration(milliseconds: 600),
      );
      await _settle(tester);
      check(_lines(tester)['markAskedx']!).isLessThan(without['markAskedx']! - 40);
      tester
          .widget<AssistantMessageWidget>(
            find.byWidgetPredicate(
              (it) => it is AssistantMessageWidget && it.message.id == 'a',
            ),
          )
          .onRegenerate!();
      await _settle(tester);
      check(chat.state.last.content).equals(long);
      answer('markOldx At noon.');
      await _settle(tester);
      check(_lines(tester)).deepEquals(without);
    } finally {
      await close();
    }
  });

  testWidgets('a refused answer is not told in another chat', (tester) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final gateway = _HeldGateway();
    final (:app, :close) = await _open(tester, realCore: true, hermes: gateway);
    void open(String session) => app
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            _chat(session).copyWith(
              id: 'local:hermes_$session',
              metadata: {'backend': 'hermes', 'hermesSessionId': session},
              messages: [
                for (final id in ['q', 'a'])
                  ChatMessage(
                    id: '$session-$id',
                    role: id == 'q' ? 'user' : 'assistant',
                    content: '$id of $session',
                    timestamp: DateTime(2026, 11, 7),
                  ),
              ],
            ),
          ),
        );
    try {
      open('one');
      await _settle(tester);
      tester
          .widget<AssistantMessageWidget>(find.byType(AssistantMessageWidget).last)
          .onRegenerate!();
      await tester.pump();
      open('two');
      await _settle(tester);
      gateway.read.completeError(StateError('No.'));
      await _settle(tester);
      check(find.text('a of two').evaluate()).isNotEmpty();
      check(
        find.text(AppLocalizationsEn().channelSendError).evaluate(),
      ).isEmpty();
    } finally {
      await close();
    }
  });

  for (final (what, ago, refused) in [
    ('goes on', Duration.zero, false),
    ('goes on, with the time above its question', const Duration(minutes: 90), false),
    ('is refused', const Duration(minutes: 90), true),
  ]) {
    testWidgets('an answer asked for again below what is read moves none of it: '
        'it $what', (tester) async {
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final gateway = _HeldGateway();
      final (:app, :close) = await _open(
        tester,
        realCore: true,
        hermes: gateway,
      );
      final chat = app.read(chatMessagesProvider.notifier);
      final then = DateTime.now().subtract(ago);
      final before = [
        for (final (id, content) in [
          ('q0', 'And before?'),
          ('a0', _answer(9)),
          ('q', 'markAskedx tides?'),
          ('a', 'markOldx At noon.${'\n\nAnd on.' * 12}'),
        ])
          ChatMessage(
            id: id,
            role: id.startsWith('q') ? 'user' : 'assistant',
            content: content,
            timestamp: then,
            metadata: {if (id.startsWith('a')) 'transport': 'hermes'},
          ),
      ];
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
                  messages: before,
                ),
              ),
            );
        await _settle(tester);
        final list = find.byType(ChatTimelineViewport);
        for (var i = 0; (_lines(tester)['markAskedx'] ?? 0) < 400; i++) {
          check(i).isLessThan(40);
          await tester.timedDragFrom(
            tester.getCenter(list),
            const Offset(0, 120),
            const Duration(milliseconds: 160),
          );
          await _settle(tester);
        }
        final shown = _lines(tester);
        final read = {
          for (final MapEntry(:key, :value) in shown.entries)
            if (value < shown['markAskedx']!) key: value,
        };
        check(read).isNotEmpty();
        Future<void> stays(String when) async {
          for (var i = 0; i < 30; i++) {
            await tester.pump(const Duration(milliseconds: 16));
            final now = _lines(tester);
            check(because: '$when, frame $i', {
              for (final line in read.keys) line: now[line],
            }).deepEquals(read);
          }
        }

        tester
            .widget<AssistantMessageWidget>(
              find.byWidgetPredicate(
                (it) => it is AssistantMessageWidget && it.message.id == 'a',
              ),
            )
            .onRegenerate!();
        await stays('asked');
        check(chat.state.last.isStreaming).isTrue();
        check(chat.state.last.content).isEmpty();

        if (refused) {
          gateway.read.completeError(StateError('No.'));
          await stays('refused');
          check(chat.state.last.content).equals(before.last.content);
          check(_lines(tester)).deepEquals(shown);
          check(
            find.text(AppLocalizationsEn().channelSendError).evaluate(),
          ).isNotEmpty();
          return;
        }
        gateway.read.complete();
        await stays('sent');
        check(
          find.byType(TranscriptTimeLine).evaluate().length,
        ).equals(ago == Duration.zero ? 0 : 1);
        chat.appendToLastMessage(_answer(9));
        await stays('answered');
      } finally {
        chat.finishStreaming();
        await _settle(tester);
        await close();
      }
    });
  }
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
  bool isGone = false;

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
    if (isGone) throw StateError('No one is there.');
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
