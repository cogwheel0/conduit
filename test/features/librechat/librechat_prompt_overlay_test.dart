import 'package:conduit/features/librechat/widgets/librechat_prompt_overlay.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/room_above_message_box.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show kLibreChatPendingActionKey;
import 'package:conduit_core/features/librechat/models/librechat_tools.dart';
import 'package:conduit_core/features/librechat/models/librechat_transport.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/network/unanswered.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

typedef _Resolved = ({
  Map<String, LibreChatToolDecisionInput>? decisions,
  Map<String, String>? answers,
});

const _approval = LibreChatPendingAction({
  'actionId': 'act-1',
  'conversationId': 'c1',
  'payload': {
    'type': 'tool_approval',
    'action_requests': [
      {
        'tool_call_id': 'call-a',
        'name': 'echo',
        'arguments': {'text': 'hi'},
      },
      {'tool_call_id': 'call-b', 'name': 'delete_file'},
    ],
  },
});

const _questions = LibreChatPendingAction({
  'actionId': 'act-2',
  'payload': {
    'type': 'ask_user_question',
    'questions': [
      {'id': 'q1', 'question': 'Which city?'},
      {
        'id': 'q2',
        'question': 'Which days?',
        'multiSelect': true,
        'options': [
          {'label': 'Mon', 'value': 'monday'},
          'Tue',
        ],
      },
    ],
  },
});

Future<List<_Resolved>> _pump(
  WidgetTester tester,
  LibreChatPendingAction action, {
  Object? failWith,
  Object? thenFailWith,
  ProviderContainer? app,
}) async {
  final resolved = <_Resolved>[];
  final container = app ?? _app();
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SingleChildScrollView(
            child: LibreChatComposerPromptOverlay(
              action: action,
              onResolve: ({decisions, answers}) async {
                resolved.add((decisions: decisions, answers: answers));
                final failure = resolved.length > 1
                    ? thenFailWith ?? failWith
                    : failWith;
                if (failure != null) throw failure;
              },
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return resolved;
}

ProviderContainer _app() {
  final app = ProviderContainer(
    overrides: [libreChatSessionHandleProvider.overrideWithValue(null)],
  );
  addTearDown(app.dispose);
  return app;
}

void main() {
  test('the pending reply is found by its paused action', () {
    final paused = ChatMessage(
      id: 'a1',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: {
        'transport': kLibreChatTransport,
        kLibreChatPendingActionKey: _approval.raw,
      },
    );
    final other = ChatMessage(
      id: 'a2',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      metadata: {kLibreChatPendingActionKey: _approval.raw},
    );
    expect(findPendingLibreChatComposerPrompt([paused, other]), paused);
    expect(findPendingLibreChatComposerPrompt([other]), isNull);
  });

  testWidgets('what is filled in for a pause is there again once its chat was '
      'left, and gone once it was sent', (tester) async {
    final app = _app();
    String typed() => tester
        .widget<EditableText>(find.byType(EditableText))
        .controller
        .text;
    Future<List<_Resolved>> back(LibreChatPendingAction action) async {
      await tester.pumpWidget(const SizedBox.shrink());
      return _pump(tester, action, app: app);
    }

    await back(_questions);
    await tester.enterText(find.byType(EditableText), 'Lis');
    await back(_questions);
    expect(typed(), 'Lis');
    await tester.enterText(find.byType(EditableText), 'Lisbon');
    await tester.pump();
    await tester.tap(find.text('Send Response'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Which days?'), findsOneWidget);
    await tester.tap(find.text('Mon'));
    await tester.pump();

    // The one answered, and the choice made since.
    final resolved = await back(_questions);
    expect(find.textContaining('Which days?'), findsOneWidget);
    await tester.tap(find.text('Send Response'));
    await tester.pumpAndSettle();
    expect(resolved.single.answers?['q1'], 'Lisbon');
    expect(resolved.single.answers?['q2'], contains('monday'));
    await back(_questions);
    expect(find.textContaining('Which city?'), findsOneWidget);
    expect(typed(), isEmpty);

    await back(_approval);
    await tester.tap(find.text('Edit'));
    await tester.pump();
    await tester.enterText(find.byType(EditableText), '{"text": "h');
    await back(_approval);
    expect(typed(), '{"text": "h');
  });

  testWidgets('each tool call is decided, a second tap deciding nothing, '
      'then all are sent together', (tester) async {
    final resolved = await _pump(tester, _approval);

    expect(find.textContaining('Allow echo to run?'), findsOneWidget);
    expect(find.textContaining('"text": "hi"'), findsOneWidget);
    // Both taps land on the first card before the next one is shown: the
    // second decides nothing it did not show.
    await tester.tap(find.text('Approve'));
    await tester.tap(find.text('Approve'));
    await tester.pumpAndSettle();
    expect(resolved, isEmpty);

    expect(find.textContaining('Allow delete_file to run?'), findsOneWidget);
    await tester.tap(find.text('Deny'));
    await tester.pumpAndSettle();

    final decisions = resolved.single.decisions!;
    expect(decisions.keys, ['call-a', 'call-b']);
    expect(decisions['call-a']!.decision, LibreChatToolDecision.approve);
    expect(decisions['call-b']!.decision, LibreChatToolDecision.reject);
    expect(resolved.single.answers, isNull);
  });

  testWidgets('a call that may only be answered offers just Respond, and '
      'sends the text', (tester) async {
    final resolved = await _pump(
      tester,
      const LibreChatPendingAction({
        'actionId': 'act-4',
        'payload': {
          'type': 'tool_approval',
          'action_requests': [
            {'tool_call_id': 'call-r', 'name': 'lookup'},
          ],
          'review_configs': [
            {
              'tool_call_id': 'call-r',
              'allowed_decisions': ['respond'],
            },
          ],
        },
      }),
    );

    expect(find.text('Approve'), findsNothing);
    expect(find.text('Deny'), findsNothing);
    await tester.tap(find.text('Respond'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '  Sample result  ');
    await tester.pump();
    await tester.tap(find.text('Send Response'));
    await tester.pumpAndSettle();

    final decision = resolved.single.decisions!['call-r']!;
    expect(decision.decision, LibreChatToolDecision.respond);
    expect(decision.responseText, 'Sample result');
  });

  testWidgets('an edit runs the call with the arguments typed, once they '
      'are a JSON object', (tester) async {
    final resolved = await _pump(
      tester,
      const LibreChatPendingAction({
        'actionId': 'act-5',
        'payload': {
          'type': 'tool_approval',
          'action_requests': [
            {
              'tool_call_id': 'call-e',
              'name': 'echo',
              'arguments': '{"text":"hi"}',
            },
          ],
          'review_configs': [
            {
              'tool_call_id': 'call-e',
              'allowed_decisions': ['approve', 'reject', 'edit'],
            },
          ],
        },
      }),
    );

    expect(find.text('Approve'), findsOneWidget);
    expect(find.text('Deny'), findsOneWidget);
    expect(find.text('Respond'), findsNothing);
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '{\n  "text": "hi"\n}',
    );

    await tester.enterText(find.byType(TextField), '["not", "an object"]');
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    expect(resolved, isEmpty);
    expect(find.text('Enter a valid JSON object.'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '{"text": "bye"}');
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    final decision = resolved.single.decisions!['call-e']!;
    expect(decision.decision, LibreChatToolDecision.edit);
    expect(decision.editedArguments, {'text': 'bye'});
  });

  testWidgets('a batch of questions is answered in turn', (tester) async {
    final resolved = await _pump(tester, _questions);

    expect(find.text('Question 1 of 2'), findsOneWidget);
    expect(find.text('Which city?'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Paris');
    await tester.tap(find.text('Send Response'));
    await tester.pumpAndSettle();
    expect(resolved, isEmpty);

    expect(find.text('Question 2 of 2'), findsOneWidget);
    await tester.tap(find.text('Mon'));
    await tester.tap(find.text('Tue'));
    await tester.pump();
    await tester.tap(find.text('Send Response'));
    await tester.pumpAndSettle();

    // Each choice is answered with its value, as LibreChat's client does.
    expect(resolved.single.answers, {'q1': 'Paris', 'q2': 'monday, Tue'});
    expect(resolved.single.decisions, isNull);
  });

  testWidgets('a long question scrolls within half the screen', (
    tester,
  ) async {
    final long = LibreChatPendingAction({
      'actionId': 'act-3',
      'payload': {
        'type': 'ask_user_question',
        'question': {
          'question': 'Which file?',
          'description': List.filled(200, 'A line of context.').join('\n'),
        },
        'tool_call_id': 'call_q',
      },
    });
    await _pump(tester, long);

    expect(tester.takeException(), isNull);
    final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
    final card = tester.getSize(
      find
          .descendant(
            of: find.byType(LibreChatComposerPromptOverlay),
            matching: find.byType(SingleChildScrollView),
          )
          .first,
    );
    expect(card.height, lessThanOrEqualTo(screen.height / 2));
    expect(find.text('Send Response'), findsOneWidget);
  });

  testWidgets("a long tool call begins on the screen above the keyboard, its "
      'answers in sight', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(402, 1000)
      ..viewInsets = const FakeViewPadding(bottom: 336);
    addTearDown(tester.view.reset);
    await _pump(
      tester,
      LibreChatPendingAction({
        'actionId': 'act-4',
        'payload': {
          'type': 'tool_approval',
          'action_requests': [
            {
              'tool_call_id': 'call-long',
              'name': 'write_file',
              'arguments': {
                'rows': [for (var i = 0; i < 60; i++) 'row $i'],
              },
            },
          ],
        },
      }),
    );
    final request = find.textContaining('Allow write_file to run?');
    expect(tester.getRect(request).top, isPositive);
    for (final button in ['Approve', 'Deny']) {
      expect(find.text(button).hitTestable(), findsOneWidget);
      expect(tester.getRect(find.text(button)).bottom, lessThan(1000 - 336));
    }

    // The keyboard is up while the arguments are edited, too.
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(find.text('Send').hitTestable(), findsOneWidget);
    expect(tester.getRect(find.text('Send')).bottom, lessThan(1000 - 336));
  });

  // The card stands on the message box: what it is higher goes off the screen.
  double room(WidgetTester tester) {
    final card = find.byType(LibreChatComposerPromptOverlay);
    return roomAboveMessageBox(tester.element(card)) + Spacing.md * 2 + 2;
  }

  double height(WidgetTester tester) =>
      tester.getSize(find.byType(LibreChatComposerPromptOverlay)).height;

  for (final asks in ['tool call', 'question']) {
    testWidgets('a long $asks whose answer did not go out says so within its '
        'room', (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(402, 1000)
        ..viewInsets = const FakeViewPadding(bottom: 336);
      addTearDown(tester.view.reset);
      final long = [for (var i = 0; i < 60; i++) 'row $i'];
      await _pump(
        tester,
        LibreChatPendingAction({
          'actionId': 'act-5',
          'payload': asks == 'question'
              ? {
                  'type': 'ask_user_question',
                  'tool_call_id': 'call-q',
                  'question': {
                    'question': long.join('\n'),
                    'options': ['Yes'],
                  },
                }
              : {
                  'type': 'tool_approval',
                  'action_requests': [
                    {
                      'tool_call_id': 'call-long',
                      'name': 'write_file',
                      'arguments': {'rows': long},
                    },
                  ],
                },
        }),
        failWith: StateError('offline'),
      );
      expect(height(tester), lessThanOrEqualTo(room(tester)));
      if (asks == 'question') {
        await tester.ensureVisible(find.text('Yes'));
        await tester.tap(find.text('Yes'));
        await tester.pump();
        await tester.ensureVisible(find.text('Send Response'));
        await tester.tap(find.text('Send Response'));
      } else {
        await tester.tap(find.text('Approve'));
      }
      await tester.pumpAndSettle();
      expect(
        find.text("Couldn't send your answer. Try again.").hitTestable(),
        findsOneWidget,
      );
      expect(height(tester), lessThanOrEqualTo(room(tester)));
    });
  }

  testWidgets('a folded answer higher than its room scrolls, to its button too', (
    tester,
  ) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(360, 640)
      ..viewInsets = const FakeViewPadding(bottom: 260);
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 3.1;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final resolved = await _pump(
      tester,
      const LibreChatPendingAction({
        'actionId': 'act-6',
        'payload': {
          'type': 'tool_approval',
          'action_requests': [
            {'tool_call_id': 'call-a', 'name': 'echo'},
          ],
        },
      }),
      failWith: const LibreChatApiException(
        message: 'No answer.',
        unanswered: UnansweredRequest.mayHaveArrived,
      ),
    );
    await tester.ensureVisible(find.text('Approve'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Approve'));
    await tester.pumpAndSettle();
    expect(find.textContaining('may or may not'), findsOneWidget);
    expect(height(tester), lessThanOrEqualTo(room(tester)));

    await tester.ensureVisible(find.text('Send Again'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send Again'));
    await tester.pumpAndSettle();
    expect(resolved, hasLength(2));
  });

  testWidgets('a failed answer can be sent again', (tester) async {
    final resolved = await _pump(
      tester,
      const LibreChatPendingAction({
        'actionId': 'act-3',
        'payload': {
          'type': 'ask_user_question',
          'tool_call_id': 'call-q',
          'question': {'question': 'Proceed?'},
        },
      }),
      failWith: StateError('offline'),
    );

    // A single question is its own title.
    expect(find.text('Proceed?'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'yes');
    await tester.tap(find.text('Send Response'));
    await tester.pumpAndSettle();

    expect(resolved.single.answers, {'call-q': 'yes'});
    expect(
      find.text("Couldn't send your answer. Try again."),
      findsOneWidget,
    );
    expect(find.text('Send Response'), findsOneWidget);

    // Sent again, the answer goes out again.
    await tester.enterText(find.byType(TextField), 'yes');
    await tester.tap(find.text('Send Response'));
    await tester.pumpAndSettle();
    expect(resolved, hasLength(2));
    expect(resolved.last.answers, {'call-q': 'yes'});
  });

  testWidgets('a decision of which nothing is known stays folded, and only '
      'the same goes out again', (tester) async {
    final resolved = await _pump(
      tester,
      _approval,
      failWith: const LibreChatApiException(
        message: 'No answer.',
        unanswered: UnansweredRequest.mayHaveArrived,
      ),
      thenFailWith: StateError('offline'),
    );
    await tester.tap(find.text('Approve'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Deny'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Deny'), findsOneWidget);
    expect(find.textContaining('may or may not'), findsOneWidget);
    expect(find.text('Approve'), findsNothing);
    await tester.tap(find.text('Send Again'));
    await tester.pumpAndSettle();
    expect(resolved, hasLength(2));
    expect(
      resolved.map((it) => it.decisions!['call-b']!.decision),
      everyElement(LibreChatToolDecision.reject),
    );
    // That it can't go out again says nothing of the first.
    expect(find.textContaining('may or may not'), findsOneWidget);
    expect(find.text("Couldn't send your answer. Try again."), findsOneWidget);
    expect(find.text('Approve'), findsNothing);
  });

  testWidgets('an answer held back by Tailscale says why, not only that it '
      'failed', (tester) async {
    for (final (always, why) in [
      (true, AppLocalizationsEn().tailscaleAlwaysNotConnected),
      (false, AppLocalizationsEn().libreChatAnswerFailed),
    ]) {
      await tester.pumpWidget(const SizedBox());
      await _pump(
        tester,
        const LibreChatPendingAction({
          'actionId': 'act-4',
          'payload': {
            'type': 'tool_approval',
            'action_requests': [
              {'tool_call_id': 'call-a', 'name': 'echo'},
            ],
          },
        }),
        failWith: TailscaleRouteRefused(
          TailscaleRefusalReason.needsLogin,
          always: always,
        ),
      );
      await tester.tap(find.text('Approve'));
      await tester.pumpAndSettle();
      expect(find.text(why), findsOneWidget);
    }
  });
}
