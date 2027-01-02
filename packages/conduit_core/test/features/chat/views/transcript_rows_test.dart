import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/queued_card.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show TailscaleRefusalReason;
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart'
    show hermesThoughtsOf;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/model.dart';
import 'package:test/test.dart';

/// Runs the shared cases in `test/fixtures/transcript/`, which a Swift
/// transcript is held to as well.
void main() {
  group('row layout', () {
    for (final testCase in _cases('row_layout.json')) {
      test(testCase['name'] as String, () {
        final raw = (testCase['messages'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        final layouts = transcriptRowLayouts(
          [for (var i = 0; i < raw.length; i++) _message(raw[i], id: 'm$i')],
          displayModelNames: [
            for (final message in raw) message['displayModelName'] as String?,
          ],
          followsUnloadedRows:
              testCase['followsUnloadedRows'] as bool? ?? false,
        );
        check([
          for (final row in layouts)
            {
              'header': row.showModelHeader,
              'bar': row.showActionBar,
              'group': row.groupIndices,
              'followUps': row.showFollowUps,
              'archived': row.isArchivedVariant,
              'replacesArchived': row.replacesArchivedAssistant,
              'from': row.writtenAgainFrom,
            },
        ]).deepEquals(testCase['expected'] as List<dynamic>);
      });
    }
  });

  group('Hermes tool statuses', () {
    final file = _file('hermes_tool_statuses.json');
    for (final testCase in _list(file['cases'])) {
      test(testCase['name'] as String, () {
        final histories = _statusRows(testCase['histories']);
        final grouped = groupHermesToolStatuses(histories);
        check(grouped).deepEquals(_statusRows(testCase['expected']));
        check(identical(grouped, histories))
            .equals(testCase['unchanged'] as bool);
      });
    }
    test('what was thought in a step without words stands with what was thought before '
        'the next ones', () {
      ChatMessage part(String id, String words, [String? thought]) => ChatMessage(
        id: id,
        role: 'assistant',
        content: words,
        timestamp: DateTime.utc(2026),
        metadata: {
          'step': id,
          if (thought != null)
            'hermesThoughts': [
              {'at': 0, 'text': thought},
            ],
        },
      );
      List<(String, String)> shown(List<ChatMessage> parts) => [
        for (final part in answerPartsAsShown(parts))
          (
            part.metadata?['step'] as String,
            [for (final it in hermesThoughtsOf(part.metadata)) '${it.at} ${it.text}'].join('|'),
          ),
      ];
      check(
        shown([
          part('1', 'Words.', 'One.'),
          part('2', '', 'Two.'),
          part('3', ''),
          part('4', '', 'Four.'),
          part('5', 'Words.'),
          part('6', '', 'Six.'),
          part('7', '', 'Seven.'),
        ]),
      ).deepEquals([
        ('1', '0 One.'),
        ('2', ''),
        ('3', ''),
        ('4', ''),
        ('5', '0 Two.\n\nFour.'),
        ('6', ''),
        ('7', '0 Six.\n\nSeven.'),
      ]);
      final still = [part('1', 'Words.', 'One.'), part('2', 'Words.', 'Two.')];
      check(answerPartsAsShown(still)).deepEquals(still);
    });
    test('what stands under an answer takes the tools of all its messages, and '
        'stands under the last', () {
      ChatMessage row(String id, String role, [Map<String, dynamic>? marks]) =>
          ChatMessage(
            id: id,
            role: role,
            content: '',
            timestamp: DateTime.utc(2026),
            model: id.startsWith('other') ? 'Gull' : 'Heron',
            metadata: marks,
            statusHistory: [
              if (role == 'assistant') ChatStatusUpdate(action: 'tool $id'),
            ],
          );
      final rows = [
        row('q1', 'user'),
        row('a1', 'assistant'),
        row('a2', 'assistant'),
        row('q2', 'user'),
        // Written again: the earlier one isn't drawn.
        row('old', 'assistant', {'archivedVariant': true}),
        row('b1', 'assistant'),
        row('b2', 'assistant'),
        row('card', 'assistant', {'restoredDesktopDecision': true}),
        row('q3', 'user'),
        row('c1', 'assistant'),
        // Another model's answer is one of its own.
        row('other', 'assistant'),
        row('q4', 'user'),
        row('d1', 'assistant'),
        // Written by the server: no question of the person's, and no part.
        ChatMessage(
          id: 'report',
          role: 'user',
          content: '',
          timestamp: DateTime.utc(2026),
          serverWritten: 'subagent',
          statusHistory: const [ChatStatusUpdate(action: 'tool report')],
        ),
        row('d2', 'assistant'),
      ];
      check({
        for (final MapEntry(key: id, value: tools) in {
          for (final id in [
            'a1', 'a2', 'b1', 'b2', 'c1', 'other', 'd1', 'report', 'd2', 'gone', //
          ])
            id: toolsOfAnswerEndingAt(
              rows,
              id,
              displayModelName: (message) => message.model,
            ),
        }.entries)
          id: tools?.map((tool) => tool.action).join(', '),
      }).deepEquals({
        'a1': '',
        'a2': 'tool a1, tool a2',
        'b1': '',
        'b2': 'tool b1, tool b2',
        'c1': 'tool c1',
        'other': 'tool other',
        'd1': '',
        'report': '',
        'd2': 'tool d1, tool d2',
        'gone': null,
      });
    });
    for (final testCase in _list(file['collapse'])) {
      test('collapse: ${testCase['name']}', () {
        check(
          canCollapseGroupedAssistantRow(
            _message(testCase['message'] as Map<String, dynamic>),
            showModelHeader: testCase['showModelHeader'] as bool,
            showActionBar: testCase['showActionBar'] as bool,
          ),
        ).equals(testCase['expected'] as bool);
      });
    }
    for (final (what, holds, more) in <(String, bool, Map<String, dynamic>)>[
      ('nothing', false, {}),
      ('words', true, {'content': 'Low at six.'}),
      (
        'a picture',
        true,
        {
          'files': [
            {'type': 'image', 'url': 'tide.png'},
          ],
        },
      ),
      (
        'a tool call',
        true,
        {
          'output': [
            {'type': 'function_call', 'name': 'tides'},
          ],
        },
      ),
      (
        "a tool of Hermes'",
        true,
        {
          'statusHistory': [
            {'action': 'hermes_tool_tides', 'description': 'tides'},
          ],
        },
      ),
      (
        'a notice',
        false,
        {
          'statusHistory': [
            {'action': 'hermes_run_notice', 'description': 'Not switched.'},
          ],
        },
      ),
    ]) {
      test('an answer of $what ${holds ? 'is one' : 'is none'}', () {
        check(
          holdsAnswer(
            ChatMessage.fromJson({
              'id': 'a1',
              'role': 'assistant',
              'content': '',
              'timestamp': '2026-01-01T00:00:00.000Z',
              ...more,
            }),
          ),
        ).equals(holds);
      });
    }
  });

  group('follow-ups', () {
    for (final testCase in _cases('follow_ups.json')) {
      test(testCase['name'] as String, () {
        final input = testCase['input'] as Map<String, dynamic>;
        final view = assistantFollowUpsView(
          rowShowsFollowUps: input['rowShowsFollowUps'] as bool,
          footerShown: input['footerShown'] as bool,
          responseCompleted: input['responseCompleted'] as bool,
          readOnly: input['readOnly'] as bool,
          followUps: (input['followUps'] as List<dynamic>).cast<String>(),
        );
        check({'shown': view.shown, 'offered': view.offered})
            .deepEquals(testCase['expected'] as Map<String, dynamic>);
      });
    }
  });

  group('model names', () {
    final file = _file('model_names.json');
    final registry = DirectModelRegistry();
    final direct = <Model>[
      for (final profile in _list(file['directProfiles']))
        ...registry.replaceProfileModels(
          DirectConnectionProfile(
            id: profile['id'] as String,
            name: profile['id'] as String,
            adapterKey: profile['adapterKey'] as String,
            baseUrl: 'http://localhost:1',
            modelIdPrefix: profile['modelIdPrefix'] as String?,
          ),
          [
            for (final model in _list(profile['models']))
              DirectRemoteModel(
                id: model['id'] as String,
                name: model['name'] as String,
              ),
          ],
          source: DirectModelSource.values.byName(profile['source'] as String),
          openWebUiUrlIndex: profile['urlIndex'] as int?,
        ),
    ];
    final models = [
      ...direct,
      for (final model in _list(file['models']))
        Model(id: model['id'] as String, name: model['name'] as String),
    ];
    for (final testCase in _list(file['cases'])) {
      test(testCase['name'] as String, () {
        final loaded = testCase['modelsLoaded'] as bool? ?? true;
        final shown = loaded ? models : null;
        final presentation = transcriptRowModelPresentation(
          _message(testCase['message'] as Map<String, dynamic>),
          models: shown,
          modelLookup: chatModelLookup(shown, directModelRegistry: registry),
          botTitle: testCase['botTitle'] as String?,
        );
        check({
          'displayName': presentation.displayName,
          'matchedModelId': presentation.matchedModel?.id,
        }).deepEquals(testCase['expected'] as Map<String, dynamic>);
      });
    }
  });

  group('error wording', () {
    final file = _file('error_wording.json');
    for (final testCase in _list(file['cases'])) {
      test(testCase['name'] as String, () {
        check(
          assistantErrorWording(
            _error(testCase['error'] as Map<String, dynamic>),
          ).name,
        ).equals(testCase['expected'] as String);
      });
    }
    // A sentence no case holds is one a UI may lack words for.
    final failures = _list(file['failures']);
    test('has a case for each code an answer can store', () {
      const elsewhere = {
        // Said with the sentences above.
        AnswerErrorCode.toolsUnsupported,
        AnswerErrorCode.tooManyImages,
      };
      check([for (final failure in failures) failure['code']]).deepEquals([
        for (final code in AnswerErrorCode.values)
          if (!elsewhere.contains(code)) code.name,
      ]);
    });
    for (final testCase in failures) {
      test('failure: ${testCase['code']}', () {
        final code = AnswerErrorCode.parse(testCase['code'])!;
        check(code.showsWords).equals(testCase.containsKey('words'));
        check(
          assistantErrorWording(
            ChatMessageError(content: 'Stored.', failure: AnswerFailure(code)),
          ),
        ).equals(AssistantErrorWording.failure);
      });
    }
    test('a code of a newer version shows its content', () {
      final newer = file['unknownFailure'] as Map<String, dynamic>;
      final failure = AnswerFailure.fromJson({'code': newer['code']});
      check(
        assistantErrorWording(
          ChatMessageError(
            content: newer['content'] as String,
            failure: failure,
          ),
        ),
      ).equals(AssistantErrorWording.serverText);
    });
    for (final testCase in [
      ..._list(file['looksLikeError']),
      ..._list(file['looksLikeErrorBesideTools']),
    ]) {
      test('looks like an error: ${testCase['name']}', () {
        check(assistantContentLooksLikeError(testCase['content'] as String))
            .equals(testCase['expected'] as bool);
      });
    }
  });

  group('queued card', () {
    for (final testCase in [
      ..._cases('queued_card.json'),
      ..._list(_file('queued_card.json')['httpsOnlyCases']),
      ..._list(_file('queued_card.json')['notAllowedCases']),
    ]) {
      test(testCase['name'] as String, () {
        final waits = testCase['waits'] as Map<String, dynamic>;
        final card = queuedCard(
          failed: waits['failed'] == true,
          parentGone: waits['parentGone'] == true,
          offline: waits['offline'] == true,
          settingsUnread: waits['settingsUnread'] == true,
          httpsOnly: waits['httpsOnly'] == true,
          notAllowed: waits['notAllowed'] == true,
          proxyAsks: waits['proxyAsks'] == true,
          alwaysRefused: switch (waits['alwaysRefused']) {
            final String reason => TailscaleRefusalReason.values.byName(reason),
            _ => null,
          },
        );
        check({
          'title': card.title.name,
          'line': card.line.name,
          'button': card.button.name,
        }).deepEquals({
          'button': waits['parentGone'] == true ? 'none' : 'retry',
          ...testCase['expected'] as Map<String, dynamic>,
        });
      });
    }
  });

  group('version pager', () {
    for (final testCase in _cases('version_pager.json')) {
      test(testCase['name'] as String, () {
        final active = testCase['activeVersionIndex'] as int;
        final indices = assistantVersionPagerIndices(
          _message(testCase['message'] as Map<String, dynamic>),
          activeVersionIndex: active,
        );
        check({
          'indices': indices,
          'position': assistantVersionPagerPosition(indices, active),
        }).deepEquals(testCase['expected'] as Map<String, dynamic>);
      });
    }
  });

  group('Thinking label', () {
    for (final testCase in _cases('thinking_label.json')) {
      test(testCase['name'] as String, () {
        check(
          assistantShowsThinkingLabel(
            message: _message(testCase['message'] as Map<String, dynamic>)
                .copyWith(isStreaming: true),
            hasStreamedContent: testCase['hasStreamedContent'] as bool,
          ),
        ).equals(testCase['expected'] as bool);
      });
    }
  });
}

Map<String, dynamic> _file(String name) =>
    jsonDecode(File('test/fixtures/transcript/$name').readAsStringSync())
        as Map<String, dynamic>;

List<Map<String, dynamic>> _list(Object? raw) =>
    (raw as List<dynamic>? ?? const []).cast<Map<String, dynamic>>();

List<Map<String, dynamic>> _cases(String name) => _list(_file(name)['cases']);

List<T> _filled<T>(Object? count, T value) =>
    List<T>.filled(count as int? ?? 0, value);

ChatMessage _message(Map<String, dynamic> json, {String id = 'm'}) {
  final metadata = <String, dynamic>{
    ...?json['metadata'] as Map<String, dynamic>?,
    if (json['archivedVariant'] == true) 'archivedVariant': true,
    if (json['restoredDecision'] == true) 'restoredDesktopDecision': true,
    if (json['modelIdx'] != null) 'modelIdx': json['modelIdx'],
  };
  final versions = [
    for (final version in _list(json['versions']))
      ChatMessageVersion(
        id: version['id'] as String,
        content: '',
        timestamp: DateTime.utc(2026),
        modelIdx: version['modelIdx'] as int?,
      ),
    ..._filled(
      json['versionCount'],
      ChatMessageVersion(
        id: 'version',
        content: '',
        timestamp: DateTime.utc(2026),
      ),
    ),
  ];
  return ChatMessage(
    id: json['id'] as String? ?? id,
    role: json['role'] as String? ?? 'assistant',
    content: json['content'] as String? ?? '',
    timestamp: DateTime.utc(2026),
    model: json['model'] as String?,
    metadata: metadata.isEmpty ? null : metadata,
    serverWritten: json['serverWritten'] as String?,
    versions: versions,
    statusHistory: [
      for (final status in _list(json['statusHistory']))
        ChatStatusUpdate(action: 'status', hidden: status['hidden'] as bool?),
      ..._filled(json['statusCount'], const ChatStatusUpdate(action: 'status')),
    ],
    files: json['fileCount'] == null
        ? null
        : _filled(json['fileCount'], const {'type': 'image'}),
    attachmentIds: json['attachmentIdCount'] == null
        ? null
        : _filled(json['attachmentIdCount'], 'file'),
    output: json['outputCount'] == null
        ? null
        : _filled(json['outputCount'], const {'type': 'message'}),
    embeds: json['embedCount'] == null
        ? null
        : _filled(json['embedCount'], const {'type': 'html'}),
    followUps: _filled(json['followUpCount'], 'Next?'),
    codeExecutions: _filled(
      json['codeExecutionCount'],
      const ChatCodeExecution(id: 'run'),
    ),
    sources: _filled(json['sourceCount'], const ChatSourceReference(id: 's')),
    error: json.containsKey('errorContent')
        ? ChatMessageError(content: json['errorContent'] as String?)
        : null,
  );
}

/// Status lines given by action alone, or as the whole line.
List<List<ChatStatusUpdate>> _statusRows(Object? raw) => [
  for (final row in raw as List<dynamic>)
    [
      for (final line in row as List<dynamic>)
        line is String
            ? ChatStatusUpdate(action: line)
            : ChatStatusUpdate.fromJson(line as Map<String, dynamic>),
    ],
];

ChatMessageError _error(Map<String, dynamic> json) => ChatMessageError(
  content: json['content'] as String?,
  relay: tetherRelayFailureFromJson(json['relay']),
);
