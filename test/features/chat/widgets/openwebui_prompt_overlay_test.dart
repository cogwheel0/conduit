import 'dart:async';

import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';
import 'package:conduit/features/chat/widgets/openwebui_elicitation_card.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/chat/widgets/openwebui_prompt_overlay.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('collects multiple questions and a free-form answer', (
    tester,
  ) async {
    Map<String, dynamic>? submitted;
    await _pump(
      tester,
      OpenWebUiPromptOverlay(
        prompt: _askPrompt,
        onAnswer: (answers) => submitted = answers,
        onDecision: (_) {},
      ),
    );

    await tester.tap(find.byKey(const ValueKey('openwebui-option-scope-0')));
    await tester.pump();
    await tester.tap(find.text('Next'));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('openwebui-other-detail')),
      'Only files',
    );
    await tester.pump();
    await tester.tap(find.text('Submit'));
    await tester.pump();

    expect(submitted, {
      'scope': {
        'type': 'option',
        'option_index': 0,
        'label': 'This chat',
        'description': 'Use this chat only',
      },
      'detail': {'type': 'other', 'text': 'Only files'},
    });
  });

  group('an MCP server\'s form', () {
    testWidgets('sends the core\'s answer for each kind of field', (
      tester,
    ) async {
      final sent = <Map<String, dynamic>>[];
      await _pump(
        tester,
        OpenWebUiPromptOverlay(prompt: _berthForm, onElicit: sent.add),
      );

      await tester.enterText(
        find.byKey(const ValueKey('openwebui-elicitation-vessel-input')),
        'Kite',
      );
      await tester.enterText(
        find.byKey(const ValueKey('openwebui-elicitation-crew-input')),
        '3',
      );
      for (final row in ['pilot-0', 'berth-0', 'services-0', 'services-2']) {
        await tester.ensureVisible(
          find.byKey(ValueKey('openwebui-elicitation-$row')),
        );
        await tester.tap(find.byKey(ValueKey('openwebui-elicitation-$row')));
        await tester.pump();
      }
      await tester.tap(find.text('Submit'));
      await tester.pump();

      expect(sent, [
        {
          'action': 'accept',
          'content': {
            'vessel': 'Kite',
            'crew': 3,
            'pilot': true,
            'berth': 'n',
            'services': ['water', 'power'],
          },
        },
      ]);
    });

    testWidgets('its choices are radio and check rows a screen reader can '
        'activate', (tester) async {
      final handle = tester.ensureSemantics();
      final sent = <Map<String, dynamic>>[];
      await _pump(
        tester,
        OpenWebUiPromptOverlay(prompt: _berthForm, onElicit: sent.add),
      );

      await tester.enterText(
        find.byKey(const ValueKey('openwebui-elicitation-vessel-input')),
        'Kite',
      );
      for (final label in ['Yes', 'North Mole', 'Fresh water', 'Shore power']) {
        final row = find.semantics.byLabel(label);
        await tester.ensureVisible(find.text(label));
        tester.semantics.tap(row);
        await tester.pump();
      }
      expect(
        tester.getSemantics(find.text('North Mole')),
        matchesSemantics(
          label: 'North Mole',
          hasCheckedState: true,
          isChecked: true,
          isInMutuallyExclusiveGroup: true,
          hasTapAction: true,
          hasEnabledState: true,
          isEnabled: true,
        ),
      );
      expect(
        tester.getSemantics(find.text('Fuel')),
        matchesSemantics(
          label: 'Fuel',
          hasCheckedState: true,
          hasTapAction: true,
          hasEnabledState: true,
          isEnabled: true,
        ),
      );
      // The fields and the buttons a screen reader reaches.
      expect(
        find.semantics.byLabel('Crew').evaluate(),
        contains(isSemantics(label: 'Crew', isTextField: true)),
      );
      for (final button in ['Cancel', 'Decline', 'Submit']) {
        expect(
          find.semantics.byLabel(button).evaluate().single,
          isSemantics(isButton: true, hasTapAction: true),
        );
      }
      await tester.tap(find.text('Submit'));
      await tester.pump();

      expect(sent, [
        {
          'action': 'accept',
          'content': {
            'vessel': 'Kite',
            'pilot': true,
            'berth': 'n',
            'services': ['water', 'power'],
          },
        },
      ]);
      handle.dispose();
    });

    testWidgets('waiting for its connection, it answers nothing and keeps '
        'what was typed until the form is back', (tester) async {
      final sent = <Map<String, dynamic>>[];
      Widget card({required bool reconnecting}) => OpenWebUiPromptOverlay(
        prompt: _berthForm,
        reconnecting: reconnecting,
        onElicit: sent.add,
      );
      await _pump(tester, card(reconnecting: false));
      await tester.enterText(
        find.byKey(const ValueKey('openwebui-elicitation-vessel-input')),
        'Kite',
      );

      await _pump(tester, card(reconnecting: true));
      expect(find.text('Reconnecting…'), findsOneWidget);
      for (final button in ['Submit', 'Decline', 'Cancel']) {
        await tester.tap(find.text(button), warnIfMissed: false);
        await tester.pump();
      }
      expect(sent, isEmpty);

      await _pump(tester, card(reconnecting: false));
      expect(find.text('Reconnecting…'), findsNothing);
      await tester.tap(find.text('Submit'));
      await tester.pump();
      expect(sent, [
        {
          'action': 'accept',
          'content': {'vessel': 'Kite'},
        },
      ]);
    });

    testWidgets('names the first field that fails, and sends nothing', (
      tester,
    ) async {
      final sent = <Map<String, dynamic>>[];
      await _pump(
        tester,
        OpenWebUiPromptOverlay(prompt: _berthForm, onElicit: sent.add),
      );

      await tester.enterText(
        find.byKey(const ValueKey('openwebui-elicitation-vessel-input')),
        'Kite',
      );
      await tester.enterText(
        find.byKey(const ValueKey('openwebui-elicitation-crew-input')),
        '40',
      );
      await tester.tap(find.text('Submit'));
      await tester.pump();

      expect(find.text('Crew: Invalid value'), findsOneWidget);
      expect(sent, isEmpty);
    });

    testWidgets('a low card at the largest text scrolls to each of its buttons', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = 3.1;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await _pump(
        tester,
        Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 120),
            child: OpenWebUiPromptOverlay(prompt: _berthForm, onElicit: (_) {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final button in ['Cancel', 'Decline', 'Submit']) {
        await tester.ensureVisible(find.text(button));
        await tester.pump();
        expect(find.text(button).hitTestable(), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('a form it can\'t show offers only Decline and Cancel', (
      tester,
    ) async {
      final unsupported = _form(<String, dynamic>{
        'mode': 'form',
        'requestedSchema': <String, dynamic>{
          'type': 'object',
          'properties': <String, dynamic>{
            'mooring': {'type': 'object'},
          },
        },
      });
      for (final (button, action) in [
        ('Decline', 'decline'),
        ('Cancel', 'cancel'),
      ]) {
        final sent = <Map<String, dynamic>>[];
        await _pump(
          tester,
          OpenWebUiPromptOverlay(prompt: unsupported, onElicit: sent.add),
        );
        expect(
          find.byKey(const ValueKey('openwebui-elicitation-unsupported')),
          findsOneWidget,
        );
        expect(find.text('Submit'), findsNothing);

        await tester.tap(find.text(button));
        await tester.pump();

        expect(sent, [
          {'action': action},
        ]);
      }
    });

    testWidgets('a second tap while the browser is opening starts nothing', (
      tester,
    ) async {
      const url = 'https://desk.example.test/berth-agreement';
      final sent = <Map<String, dynamic>>[];
      final launches = <Completer<bool>>[];
      await _pump(
        tester,
        OpenWebUiElicitationCard(
          prompt: _form(<String, dynamic>{'mode': 'url', 'url': url}),
          onRespond: sent.add,
          openLink: (_) {
            final launch = Completer<bool>();
            launches.add(launch);
            return launch.future;
          },
        ),
      );

      await tester.tap(find.text('Open in Browser'));
      await tester.pump();
      await tester.tap(find.text('Open in Browser'), warnIfMissed: false);
      await tester.pump();
      expect(launches, hasLength(1));

      launches.single.complete(true);
      await tester.pump();
      expect(sent, [
        {'action': 'accept'},
      ]);
    });

    testWidgets('opens a link only on the tap, and tells the server only once '
        'it opened', (tester) async {
      const url = 'https://desk.example.test/berth-agreement';
      final link = _form(<String, dynamic>{'mode': 'url', 'url': url});
      final sent = <Map<String, dynamic>>[];
      final opened = <String>[];
      var opens = false;
      await _pump(
        tester,
        OpenWebUiElicitationCard(
          prompt: link,
          onRespond: sent.add,
          openLink: (address) async {
            opened.add(address);
            return opens;
          },
        ),
      );
      expect(find.text(url), findsOneWidget);
      expect(opened, isEmpty);

      await tester.tap(find.text('Open in Browser'));
      await tester.pump();
      expect(opened, [url]);
      expect(sent, isEmpty);
      expect(
        find.byKey(const ValueKey('openwebui-elicitation-error')),
        findsOneWidget,
      );

      opens = true;
      await tester.tap(find.text('Open in Browser'));
      await tester.pump();
      expect(sent, [
        {'action': 'accept'},
      ]);
    });
  });

  testWidgets('keeps a failed approval visible with an inline error', (
    tester,
  ) async {
    await _pump(
      tester,
      OpenWebUiPromptOverlay(
        prompt: const OpenWebUiComposerPrompt(
          identity: 'tool:1',
          kind: OpenWebUiComposerPromptKind.toolApproval,
          title: 'filesystem',
          message: '<script>alert(1)</script>',
        ),
        onDecision: (_) => throw StateError('server rejected request'),
      ),
    );

    expect(find.text('<script>alert(1)</script>'), findsOneWidget);
    await tester.tap(find.text('Approve'));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('openwebui-prompt-overlay')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('openwebui-prompt-error')),
      findsOneWidget,
    );
  });

  testWidgets('a decision folds at once, and where nobody knows whether it '
      'arrived only the same goes out again', (tester) async {
    final decided = <bool>[];
    var answer = Completer<void>();
    await _pump(
      tester,
      OpenWebUiPromptOverlay(
        prompt: const OpenWebUiComposerPrompt(
          identity: 'tool:1',
          kind: OpenWebUiComposerPromptKind.toolApproval,
          title: 'filesystem',
          message: 'rm -r shed/old',
        ),
        onDecision: (approved) {
          decided.add(approved);
          return answer.future;
        },
      ),
    );
    await tester.tap(find.text('Approve'));
    await tester.pump();
    expect(find.text('Sending your answer…'), findsOneWidget);
    expect(find.text('Deny'), findsNothing);

    answer.completeError(
      DioException(
        requestOptions: RequestOptions(path: '/resolve'),
        type: DioExceptionType.receiveTimeout,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('may or may not'), findsOneWidget);
    expect(find.text('Deny'), findsNothing);
    answer = Completer<void>();
    await tester.tap(find.text('Send Again'));
    await tester.pump();
    expect(find.text('Sending your answer…'), findsOneWidget);
    expect(decided, [true, true]);

    // It never went out: nothing more is known of the first.
    answer.completeError(
      DioException(
        requestOptions: RequestOptions(path: '/resolve'),
        type: DioExceptionType.connectionTimeout,
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('may or may not'), findsOneWidget);
    expect(find.text("Couldn't send your answer. Try again."), findsOneWidget);
    expect(find.text('Deny'), findsNothing);
  });

  testWidgets('attached overlay renders above the composer shell', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          selectedModelProvider.overrideWithValue(hermesSyntheticModel()),
          isChatStreamingProvider.overrideWithValue(false),
          hermesCapabilitiesProvider.overrideWith(
            (_) => Future.value(const HermesCapabilities()),
          ),
          apiServiceProvider.overrideWithValue(null),
          webSearchAvailableProvider.overrideWithValue(false),
          imageGenerationAvailableProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: ModernChatInput(
              onSendMessage: (_) {},
              attachedOverlay: const Text(
                'Attached approval',
                key: ValueKey('attached-approval'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final overlayTop = tester
        .getTopLeft(find.byKey(const ValueKey('attached-approval')))
        .dy;
    final composerTop = tester
        .getTopLeft(find.byKey(const ValueKey('composer-native-shell')))
        .dy;
    expect(overlayTop, lessThan(composerTop));
  });

  testWidgets('remains usable with large accessibility text', (tester) async {
    await _pump(
      tester,
      OpenWebUiPromptOverlay(
        prompt: _askPrompt,
        onAnswer: (_) {},
        onDecision: (_) {},
      ),
      textScaler: const TextScaler.linear(2.5),
    );

    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('openwebui-prompt-overlay')),
      findsOneWidget,
    );
  });

  testWidgets('renders interactive controls in a Cupertino tree', (
    tester,
  ) async {
    await tester.pumpWidget(
      CupertinoApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Theme(
          data: AppTheme.light(TweakcnThemes.t3Chat),
          child: OpenWebUiPromptOverlay(
            prompt: _askPrompt,
            onAnswer: (_) {},
            onDecision: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('openwebui-option-scope-0')));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}

/// An MCP server's form as the core holds it, from what Open WebUI sends.
OpenWebUiComposerPrompt _form(Map<String, dynamic> data) {
  final form = parseOpenWebUiElicitation(<String, dynamic>{
    'server_name': 'Harbour Desk',
    'message': 'Which berth tonight?',
    ...data,
  })!;
  return OpenWebUiComposerPrompt(
    identity: 'live:form',
    kind: OpenWebUiComposerPromptKind.elicitation,
    title: form.serverName,
    message: form.message,
    elicitation: form,
  );
}

final _berthForm = _form(<String, dynamic>{
  'mode': 'form',
  'requestedSchema': <String, dynamic>{
    'type': 'object',
    'properties': <String, dynamic>{
      'vessel': {'type': 'string', 'title': 'Vessel'},
      'crew': {'type': 'integer', 'title': 'Crew', 'minimum': 1, 'maximum': 12},
      'pilot': {'type': 'boolean', 'title': 'Pilot'},
      'berth': {
        'type': 'string',
        'title': 'Berth',
        'enum': ['n', 's'],
        'enumNames': ['North Mole', 'South Quay'],
      },
      'services': {
        'type': 'array',
        'title': 'Services',
        'items': {
          'anyOf': [
            {'const': 'water', 'title': 'Fresh water'},
            {'const': 'fuel', 'title': 'Fuel'},
            {'const': 'power', 'title': 'Shore power'},
          ],
        },
      },
    },
    'required': ['vessel'],
  },
});

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  TextScaler textScaler = TextScaler.noScaling,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: conduitLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: textScaler),
        child: child!,
      ),
      home: Scaffold(
        body: Center(child: SizedBox(width: 420, child: child)),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

const _askPrompt = OpenWebUiComposerPrompt(
  identity: 'ask:1',
  kind: OpenWebUiComposerPromptKind.askUser,
  questions: [
    OpenWebUiPromptQuestion(
      id: 'scope',
      header: 'Scope',
      question: 'Which scope?',
      options: [
        OpenWebUiPromptOption(
          label: 'This chat',
          description: 'Use this chat only',
        ),
        OpenWebUiPromptOption(
          label: 'All chats',
          description: 'Use every chat',
        ),
      ],
      allowOther: false,
    ),
    OpenWebUiPromptQuestion(
      id: 'detail',
      header: 'Details',
      question: 'What should be included?',
      options: [
        OpenWebUiPromptOption(label: 'Files', description: 'Include files'),
        OpenWebUiPromptOption(label: 'Notes', description: 'Include notes'),
      ],
      allowOther: true,
    ),
  ],
);
