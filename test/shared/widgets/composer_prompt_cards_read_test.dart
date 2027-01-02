/// What a screen reader is given of the cards that ask something above the
/// message box, for the backends that share [ComposerPromptSurface]. Hermes's
/// cards have their own tests.
library;

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/openwebui_prompt_overlay.dart';
import 'package:conduit/features/direct_connections/widgets/direct_mcp_message_interactions.dart';
import 'package:conduit/features/librechat/widgets/librechat_prompt_overlay.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart';
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit_core/features/librechat/models/librechat_tools.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Each element in the order it is read: what it is, whether it is said as it
/// appears (`!`), and its words.
List<String> _read(WidgetTester tester) => [
  for (final node in tester.semantics.simulatedAccessibilityTraversal())
    if (node.getSemanticsData() case final data)
      [
        if (data.flagsCollection.isHeader) 'heading',
        if (data.flagsCollection.isButton) 'button',
        if (data.flagsCollection.isTextField) 'field',
        if (data.flagsCollection.isInMutuallyExclusiveGroup) 'choice',
        if (data.flagsCollection.isLiveRegion) '!',
        [node.label, node.value].join().replaceAll(RegExp(r'\s+'), ' '),
      ].join(' '),
];

Widget _openWebUi(OpenWebUiComposerPrompt prompt) => OpenWebUiPromptOverlay(
  prompt: prompt,
  onAnswer: (_) {},
  onDecision: (_) {},
  onElicit: (_) {},
);

Widget _directMcp() {
  final registry = DirectRunRegistry();
  final handle = registry.requestMcpApproval(
    registry.reserve((
      ownerConversationId: 'direct-local:chat',
      assistantMessageId: 'assistant',
    ), 'profile'),
    callId: 'call-1',
    definition: DirectToolDefinition(
      name: 'mcp_deadbeef_lookup',
      serverId: 'harbour',
      serverName: 'Harbour',
      remoteName: 'lookup',
      displayName: 'Lookup',
      description: '',
      approvalFingerprint: 'a' * 64,
      inputSchema: const {'type': 'object'},
    ),
    arguments: const {'query': 'tides'},
    expectedServer: DirectMcpServer(
      id: 'harbour',
      name: 'Harbour',
      endpoint: 'https://harbour.example/mcp',
    ),
  );
  return ProviderScope(
    overrides: [directRunRegistryProvider.overrideWithValue(registry)],
    child: DirectMcpComposerPromptOverlay(
      message: ChatMessage(
        id: 'assistant',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026),
        metadata: {
          kDirectMcpApprovalMetadataKey: handle.request.toMetadata('pending'),
        },
      ),
    ),
  );
}

Future<void> _pump(WidgetTester tester, Widget card) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: conduitLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: SingleChildScrollView(child: card)),
    ),
  );
  await tester.pumpAndSettle();
}

const _berths = OpenWebUiComposerPrompt(
  identity: 'berths',
  kind: OpenWebUiComposerPromptKind.askUser,
  questions: [
    OpenWebUiPromptQuestion(
      id: 'berth',
      header: 'Berth',
      question: 'Which berth?',
      options: [OpenWebUiPromptOption(label: 'North', description: 'By day')],
      allowOther: false,
    ),
  ],
);

void main() {
  for (final (what, card, read) in [
    (
      'a question of an Open WebUI model',
      () => _openWebUi(
        const OpenWebUiComposerPrompt(
          identity: 'ask',
          kind: OpenWebUiComposerPromptKind.askUser,
          questions: [
            OpenWebUiPromptQuestion(
              id: 'berth',
              header: 'Berth',
              question: 'Which berth?',
              options: [
                OpenWebUiPromptOption(label: 'North', description: 'By day'),
                OpenWebUiPromptOption(label: 'South', description: ''),
              ],
              allowOther: false,
            ),
            OpenWebUiPromptQuestion(
              id: 'day',
              header: 'Day',
              question: 'Which day?',
              options: [
                OpenWebUiPromptOption(label: 'Monday', description: ''),
              ],
              allowOther: false,
            ),
          ],
        ),
      ),
      [
        'heading ! Berth',
        '1/2',
        '! Which berth?',
        'button North. By day',
        'button South',
        'button Cancel',
        'button Next',
        'button Submit',
      ],
    ),
    (
      'a tool of an Open WebUI model to approve',
      () => _openWebUi(
        const OpenWebUiComposerPrompt(
          identity: 'tool',
          kind: OpenWebUiComposerPromptKind.toolApproval,
          message: 'lookup(tides)',
        ),
      ),
      [
        'heading ! Approval Required',
        '! lookup(tides)',
        'button Deny',
        'button Approve',
      ],
    ),
    (
      'a question of an Open WebUI function',
      () => _openWebUi(
        const OpenWebUiComposerPrompt(
          identity: 'confirm',
          kind: OpenWebUiComposerPromptKind.confirmation,
          title: 'Leave the harbour?',
          message: 'The tide turns at six.',
        ),
      ),
      [
        'heading ! Leave the harbour?',
        '! The tide turns at six.',
        'button Cancel',
        'button Confirm',
      ],
    ),
    (
      'the form of an MCP server in Open WebUI',
      () => _openWebUi(
        OpenWebUiComposerPrompt(
          identity: 'form',
          kind: OpenWebUiComposerPromptKind.elicitation,
          title: 'Harbour asks',
          message: 'Your berth, please.',
          elicitation: parseOpenWebUiElicitation(const {
            'mode': 'form',
            'requestedSchema': {
              'type': 'object',
              'properties': {
                'pilot': {'type': 'boolean', 'title': 'Pilot'},
              },
            },
          }),
        ),
      ),
      [
        'heading ! Harbour asks',
        '! Your berth, please.',
        'Pilot',
        'choice Yes',
        'choice No',
        'button Cancel',
        'button Decline',
        'button Submit',
      ],
    ),
    (
      'a tool of a Direct connection\'s MCP server',
      _directMcp,
      [
        'heading ! Tool Approval',
        '! Harbour · Lookup',
        'field {"query":"tides"}',
        'button Allow Once',
        'button Allow for Session',
        'button Always Allow',
        'button Deny',
      ],
    ),
    (
      'a tool of a LibreChat agent',
      () => ProviderScope(
        overrides: [libreChatSessionHandleProvider.overrideWithValue(null)],
        child: LibreChatComposerPromptOverlay(
          action: const LibreChatPendingAction({
            'actionId': 'act-1',
            'payload': {
              'type': 'tool_approval',
              'action_requests': [
                {
                  'tool_call_id': 'call-a',
                  'name': 'lookup',
                  'arguments': {'query': 'tides'},
                },
              ],
            },
          }),
          onResolve: ({decisions, answers}) async {},
        ),
      ),
      [
        'heading ! Approval Required',
        '! Allow lookup to run? { "query": "tides" }',
        'button Approve',
        'button Deny',
        'button Edit',
      ],
    ),
  ]) {
    testWidgets('a screen reader gets the parts of a card one by one: $what', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      try {
        await _pump(tester, card());
        check(_read(tester)).deepEquals(read);
      } finally {
        semantics.dispose();
      }
    });
  }

  testWidgets('a screen reader picks a choice, and hears that the answer '
      'failed', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      await _pump(
        tester,
        OpenWebUiPromptOverlay(
          prompt: _berths,
          onAnswer: (_) => throw StateError('no connection'),
          onDecision: (_) {},
        ),
      );
      final north = find.semantics.byLabel('North. By day');
      tester.semantics.tap(north);
      await tester.pump();
      check(
        north
            .evaluate()
            .single
            .getSemanticsData()
            .flagsCollection
            .isSelected
            .toBoolOrNull(),
      ).equals(true);
      tester.semantics.tap(find.semantics.byLabel('Submit'));
      await tester.pumpAndSettle();
      check(_read(tester))
          .contains('! Something went wrong. Please try again.');
    } finally {
      semantics.dispose();
    }
  });
}
