import 'dart:convert';
import 'dart:math' show min;

import 'chat_message.dart';
import 'openwebui_elicitation.dart';

import 'package:meta/meta.dart';

enum OpenWebUiComposerPromptKind {
  askUser,
  toolApproval,
  confirmation,

  /// An MCP server asks for input ([OpenWebUiComposerPrompt.elicitation]).
  elicitation,
}

enum OpenWebUiToolCallAction { approve, reject, answer }

@immutable
class OpenWebUiPromptOption {
  const OpenWebUiPromptOption({required this.label, required this.description});

  final String label;
  final String description;
}

@immutable
class OpenWebUiPromptQuestion {
  const OpenWebUiPromptQuestion({
    required this.id,
    required this.header,
    required this.question,
    required this.options,
    required this.allowOther,
  });

  final String id;
  final String header;
  final String question;
  final List<OpenWebUiPromptOption> options;
  final bool allowOther;
}

@immutable
class OpenWebUiComposerPrompt {
  const OpenWebUiComposerPrompt({
    required this.identity,
    required this.kind,
    this.title = '',
    this.message = '',
    this.questions = const <OpenWebUiPromptQuestion>[],
    this.timeout = const Duration(minutes: 2),
    this.elicitation,
  });

  final String identity;
  final OpenWebUiComposerPromptKind kind;
  final String title;
  final String message;
  final List<OpenWebUiPromptQuestion> questions;
  final Duration timeout;

  /// The form, for [OpenWebUiComposerPromptKind.elicitation].
  final OpenWebUiElicitation? elicitation;
}

@immutable
class OpenWebUiPendingToolPrompt {
  const OpenWebUiPendingToolPrompt({
    required this.messageId,
    required this.callId,
    required this.toolName,
    required this.prompt,
  });

  final String messageId;
  final String callId;
  final String toolName;
  final OpenWebUiComposerPrompt prompt;
}

String boundedOpenWebUiString(Object? value, int maxLength) {
  final normalized = value?.toString().trim() ?? '';
  if (normalized.length <= maxLength) return normalized;
  var end = maxLength;
  final last = normalized.codeUnitAt(end - 1);
  if (last >= 0xD800 && last <= 0xDBFF) end--;
  return normalized.substring(0, end);
}

Map<String, dynamic>? _stringMap(Object? value) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  return null;
}

Map<String, dynamic>? _decodeArguments(Object? value) {
  Object? current = value;
  for (var attempt = 0; attempt < 3 && current is String; attempt++) {
    try {
      current = jsonDecode(current);
    } catch (_) {
      return null;
    }
  }
  return _stringMap(current);
}

OpenWebUiComposerPrompt? parseOpenWebUiAskUserPrompt(
  Object? value, {
  required String identity,
}) {
  final data = _stringMap(value);
  final rawQuestions = data?['questions'];
  if (data == null || rawQuestions is! List || rawQuestions.length > 3) {
    return null;
  }
  if (rawQuestions.isEmpty) return null;

  final defaultAllowOther = data['allow_other'] is bool
      ? data['allow_other'] as bool
      : true;
  final seenIds = <String>{};
  final questions = <OpenWebUiPromptQuestion>[];
  for (var index = 0; index < rawQuestions.length; index++) {
    final rawQuestion = _stringMap(rawQuestions[index]);
    final rawOptions = rawQuestion?['options'];
    if (rawQuestion == null ||
        rawOptions is! List ||
        rawOptions.length < 2 ||
        rawOptions.length > 3) {
      return null;
    }

    final id = boundedOpenWebUiString(rawQuestion['id'], 64);
    final question = boundedOpenWebUiString(rawQuestion['question'], 500);
    if (id.isEmpty || question.isEmpty || !seenIds.add(id)) return null;

    final options = <OpenWebUiPromptOption>[];
    for (final rawOption in rawOptions) {
      final option = _stringMap(rawOption);
      final label = boundedOpenWebUiString(option?['label'], 80);
      final description = boundedOpenWebUiString(option?['description'], 240);
      if (option == null || label.isEmpty || description.isEmpty) return null;
      options.add(
        OpenWebUiPromptOption(label: label, description: description),
      );
    }

    questions.add(
      OpenWebUiPromptQuestion(
        id: id,
        header: boundedOpenWebUiString(rawQuestion['header'], 48).isEmpty
            ? 'Question ${index + 1}'
            : boundedOpenWebUiString(rawQuestion['header'], 48),
        question: question,
        options: List<OpenWebUiPromptOption>.unmodifiable(options),
        allowOther: rawQuestion['allow_other'] is bool
            ? rawQuestion['allow_other'] as bool
            : defaultAllowOther,
      ),
    );
  }

  // Open WebUI's own page takes the question away after this time, however
  // short; its server waits 240 seconds at most.
  final timeoutMs = switch (data['timeout_ms']) {
    final int asked when asked > 0 => min(asked, 240000),
    _ => 120000,
  };
  return OpenWebUiComposerPrompt(
    identity: identity,
    kind: OpenWebUiComposerPromptKind.askUser,
    questions: List<OpenWebUiPromptQuestion>.unmodifiable(questions),
    timeout: Duration(milliseconds: timeoutMs),
  );
}

/// Whether [item] holds a coding agent's own request: as `provider_data`
/// from Open WebUI 0.13.4, as `native` from 0.13.1.
bool _carriesAgentRequest(Map<String, dynamic> item) =>
    item['provider_data'] != null || item['native'] != null;

/// Whether the call [callId] in [output] is a request from one of Open WebUI's
/// coding agents (0.13.1 and later).
bool isOpenWebUiAgentRequest(
  List<Map<String, dynamic>>? output,
  String callId,
) {
  final id = callId.trim();
  if (output == null || id.isEmpty) return false;
  return output.any(
    (item) =>
        item['type']?.toString() == 'function_call' &&
        (item['call_id']?.toString().trim() ?? item['id']?.toString().trim()) ==
            id &&
        _carriesAgentRequest(item),
  );
}

/// The questions a coding agent asks (Open WebUI 0.13.1), shown as the web
/// client shows them.
///
/// The agents pass on their own questions, which the built-in `ask_user`
/// would refuse: any number of them, choices without descriptions, none at
/// all for a free answer, and a question's whole text as its id. Each answer
/// is keyed by that id as it came, so the id is never shortened.
OpenWebUiComposerPrompt? _parseAgentQuestions(
  Map<String, dynamic>? arguments, {
  required String identity,
}) {
  final rawQuestions = arguments?['questions'];
  if (rawQuestions is! List || rawQuestions.isEmpty) return null;
  final defaultAllowOther = arguments!['allow_other'] != false;
  final seenIds = <String>{};
  final questions = <OpenWebUiPromptQuestion>[];
  for (var index = 0; index < rawQuestions.length; index++) {
    final rawQuestion = _stringMap(rawQuestions[index]);
    if (rawQuestion == null) return null;
    final id = rawQuestion['id']?.toString() ?? '';
    if (id.isEmpty || !seenIds.add(id)) return null;
    final rawHeader = boundedOpenWebUiString(rawQuestion['header'], 48);
    final header = rawHeader.isEmpty ? 'Question ${index + 1}' : rawHeader;
    final question = boundedOpenWebUiString(rawQuestion['question'], 2000);
    final rawOptions = rawQuestion['options'];
    final options = <OpenWebUiPromptOption>[
      if (rawOptions is List)
        for (final rawOption in rawOptions)
          if (_stringMap(rawOption) case final option?)
            if (boundedOpenWebUiString(option['label'], 200) case final label
                when label.isNotEmpty)
              OpenWebUiPromptOption(
                label: label,
                description: boundedOpenWebUiString(option['description'], 240),
              ),
    ];
    questions.add(
      OpenWebUiPromptQuestion(
        id: id,
        header: header,
        question: question.isEmpty ? header : question,
        options: List<OpenWebUiPromptOption>.unmodifiable(options),
        // With nothing to choose, the answer can only be written.
        allowOther:
            options.isEmpty ||
            (rawQuestion['allow_other'] is bool
                ? rawQuestion['allow_other'] as bool
                : defaultAllowOther),
      ),
    );
  }
  return OpenWebUiComposerPrompt(
    identity: identity,
    kind: OpenWebUiComposerPromptKind.askUser,
    questions: List<OpenWebUiPromptQuestion>.unmodifiable(questions),
  );
}

OpenWebUiPendingToolPrompt? findPendingOpenWebUiToolPrompt(
  List<ChatMessage> messages,
) {
  for (final message in messages.reversed) {
    if (message.role != 'assistant' || message.output == null) continue;
    final resultCallIds = <String>{
      for (final item in message.output!)
        if (item['type']?.toString() == 'function_call_output' &&
            (item['call_id']?.toString().isNotEmpty ?? false))
          item['call_id'].toString().trim(),
    };
    for (final item in message.output!) {
      if (item['type']?.toString() != 'function_call') continue;
      final callId =
          item['call_id']?.toString().trim() ??
          item['id']?.toString().trim() ??
          '';
      final status = item['status']?.toString();
      if (callId.isEmpty ||
          resultCallIds.contains(callId) ||
          (status != 'pending' &&
              status != 'queued' &&
              status != 'requires_approval') ||
          (status == 'queued' && item['approved'] == true) ||
          // An agent's request the server already handed its answer.
          item['agent_resolution'] != null) {
        continue;
      }

      final name = boundedOpenWebUiString(item['name'], 80);
      if (name == 'ask_user') {
        final arguments = _decodeArguments(item['arguments']);
        final identity = 'saved:${message.id}:$callId';
        final prompt = _carriesAgentRequest(item)
            ? _parseAgentQuestions(arguments, identity: identity)
            : parseOpenWebUiAskUserPrompt(arguments, identity: identity);
        if (prompt == null) continue;
        return OpenWebUiPendingToolPrompt(
          messageId: message.id,
          callId: callId,
          toolName: name,
          prompt: prompt,
        );
      }

      final arguments = formatOpenWebUiToolArguments(item['arguments']);
      return OpenWebUiPendingToolPrompt(
        messageId: message.id,
        callId: callId,
        toolName: name.isEmpty ? 'Tool' : name,
        prompt: OpenWebUiComposerPrompt(
          identity: 'saved:${message.id}:$callId',
          kind: OpenWebUiComposerPromptKind.toolApproval,
          title: name.isEmpty ? 'Tool' : name,
          message: arguments,
        ),
      );
    }
  }
  return null;
}

/// Whether Open WebUI's stop of [chat], asked with no task running, would
/// reject a tool call an answer waits on, as the chat takes one
/// ([findPendingOpenWebUiToolPrompt]). [chat] is the chat as
/// `GET /api/v1/chats/{id}` answers it. The stop finishes each answer of
/// [userId]'s that its whole stored history holds as not done, on every
/// branch: by the message's `user_id`, or the chat owner's when it names
/// none, an empty id naming no one (`main.py`,
/// `stop_tasks_by_chat_id_endpoint`, `message.get('user_id') or
/// chat.user_id`). With no [userId], every answer counts.
bool openWebUiChatStopRejectsPrompt(
  Map<String, dynamic>? chat, {
  String? userId,
}) {
  final blob = chat?['chat'];
  final history = blob is Map ? blob['history'] : null;
  final messages = history is Map ? history['messages'] : null;
  if (messages is! Map) return false;
  for (final message in messages.values) {
    if (message is! Map ||
        message['role'] != 'assistant' ||
        message['done'] != false) {
      continue;
    }
    final named = message['user_id'];
    final author = named is String && named.isNotEmpty
        ? named
        : chat?['user_id'];
    if (userId != null && author != userId) continue;
    final output = message['output'];
    final waits = findPendingOpenWebUiToolPrompt([
      ChatMessage(
        id: '${message['id']}',
        role: 'assistant',
        content: '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(0),
        output: output is List
            ? <Map<String, dynamic>>[
                for (final item in output)
                  if (item is Map) Map<String, dynamic>.from(item),
              ]
            : null,
      ),
    ]);
    if (waits != null) return true;
  }
  return false;
}

/// The title and message a socket `confirmation` request shows.
///
/// A tool call awaiting approval in a chat that is not saved (tool approval
/// "ask") carries only `tool_call: {id, name, arguments}` and no text, so it
/// is shown as a saved approval is: the tool's name over its arguments.
({String title, String message}) openWebUiConfirmationText(
  Map<String, dynamic> data,
) {
  final toolCall = _stringMap(data['tool_call']);
  if (toolCall != null) {
    final name = boundedOpenWebUiString(toolCall['name'], 80);
    return (
      title: name.isEmpty ? 'Tool' : name,
      message: formatOpenWebUiToolArguments(toolCall['arguments']),
    );
  }
  return (
    title: boundedOpenWebUiString(data['title'], 120),
    message: boundedOpenWebUiString(data['message'], 2000),
  );
}

String formatOpenWebUiToolArguments(Object? value) {
  Object? normalized = value;
  if (value is String) {
    try {
      normalized = jsonDecode(value);
    } catch (_) {}
  }
  String text;
  try {
    text = normalized is Map || normalized is List
        ? const JsonEncoder.withIndent('  ').convert(normalized)
        : normalized?.toString() ?? '';
  } catch (_) {
    text = normalized.toString();
  }
  return boundedOpenWebUiString(text, 2000);
}

List<Map<String, dynamic>> applyOpenWebUiToolCallResolution({
  required List<Map<String, dynamic>> output,
  required String callId,
  required String action,
  Map<String, dynamic>? answers,
}) {
  final normalizedCallId = callId.trim();
  if (normalizedCallId.isEmpty) return output;
  final next = output
      .map((item) => Map<String, dynamic>.from(item))
      .toList(growable: true);
  final callIndex = next.indexWhere(
    (item) =>
        item['type']?.toString() == 'function_call' &&
        (item['call_id']?.toString().trim() ?? item['id']?.toString().trim()) ==
            normalizedCallId,
  );
  if (callIndex == -1) return output;

  final call = next[callIndex];
  switch (action) {
    case 'approve':
      call['status'] = 'queued';
      call['approved'] = true;
      break;
    case 'reject':
      call['status'] = 'rejected';
      next.add({
        'type': 'function_call_output',
        'id': 'fco_$callId',
        'call_id': callId,
        'output': const [
          {'type': 'input_text', 'text': 'Error: tool call rejected by user.'},
        ],
        'status': 'rejected',
      });
      break;
    case 'answer':
      call['status'] = 'completed';
      next.add({
        'type': 'function_call_output',
        'id': 'fco_$callId',
        'call_id': callId,
        'output': [
          {
            'type': 'input_text',
            'text': jsonEncode({
              'status': 'answered',
              'answers': answers ?? const <String, dynamic>{},
            }),
          },
        ],
        'status': 'completed',
      });
      break;
  }
  return List<Map<String, dynamic>>.unmodifiable(next);
}
