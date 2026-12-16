import 'dart:convert';

import '../features/visualizations/visualization_call.dart'
    show kRenderVisualizationToolId;
import '../features/visualizations/visualization_dispatch.dart';
import '../utils/structured_json.dart';
import '../utils/unicode_prefix.dart';

/// Typed representation of Open WebUI structured `output` items.
///
/// These blocks keep protocol parsing separate from UI string rendering. Raw
/// `output` maps can still be stored on messages for round-trip compatibility.
sealed class StructuredOutputBlock {
  const StructuredOutputBlock();
}

final class StructuredOutputTextBlock extends StructuredOutputBlock {
  const StructuredOutputTextBlock({required this.text});

  final String text;
}

final class StructuredOutputReasoningBlock extends StructuredOutputBlock {
  const StructuredOutputReasoningBlock({
    required this.text,
    required this.done,
    this.duration,
  });

  final String text;
  final bool done;
  final String? duration;
}

final class StructuredOutputToolCallBlock extends StructuredOutputBlock {
  const StructuredOutputToolCallBlock({
    required this.id,
    required this.name,
    required this.arguments,
    required this.done,
    this.status,
    this.result,
    this.files,
    this.embeds,
    this.runningLabel,
    this.completedLabel,
    this.toolId,
    this.nameIsTitle = false,
  });

  final String id;
  final String name;
  final Object? arguments;
  final bool done;
  final String? status;
  final Object? result;
  final Object? files;
  final Object? embeds;

  /// What the call is doing, in the user's language, as the model described
  /// it for Open WebUI 0.13.1's tool call labels; null without one.
  final String? runningLabel;

  /// What the call did, likewise; null without one.
  final String? completedLabel;

  /// The server's id for one of its own tools (`builtin:execute_code`), as
  /// Open WebUI writes it for a call it marks `tool_type: builtin`; null for
  /// any other call, whose name a user's tool may share.
  final String? toolId;

  /// [name] is a title the model wrote (a sub-agent's task), to show as
  /// written, not a tool's id to read as words.
  final bool nameIsTitle;
}

/// An image the model made itself, as a Responses API `image_generation_call`
/// carries it: a `data:` URL.
final class StructuredOutputImageBlock extends StructuredOutputBlock {
  const StructuredOutputImageBlock({required this.url, this.description});

  final String url;

  /// The prompt the image was made from (`revised_prompt`), which describes
  /// it for screen readers; null when the call gave none.
  final String? description;
}

final class StructuredOutputCodeInterpreterBlock extends StructuredOutputBlock {
  const StructuredOutputCodeInterpreterBlock({
    required this.code,
    required this.language,
    required this.done,
    this.duration,
    this.output,
  });

  final String code;
  final String language;
  final bool done;
  final String? duration;
  final Object? output;
}

List<StructuredOutputBlock> parseOpenWebUIStructuredOutput(
  List<dynamic> output,
) {
  if (output.isEmpty) return const [];

  final toolOutputs = <String, Map<String, dynamic>>{};
  for (final item in output) {
    if (item is Map &&
        (item['type']?.toString() == 'function_call_output' ||
            item['type']?.toString() == 'custom_tool_call_output')) {
      final callId = item['call_id']?.toString() ?? item['id']?.toString();
      if (callId != null && callId.isNotEmpty) {
        toolOutputs[callId] = _coerceJsonMap(item);
      }
    }
  }

  final blocks = <StructuredOutputBlock>[];
  for (var index = 0; index < output.length; index++) {
    final rawItem = output[index];
    if (rawItem is! Map) continue;

    final item = _coerceJsonMap(rawItem);
    final itemType = item['type']?.toString() ?? '';
    switch (itemType) {
      case 'message':
        final text = _messageTextFromOutputItem(item);
        if (text.trim().isNotEmpty) {
          blocks.add(StructuredOutputTextBlock(text: text));
        }
      case 'reasoning':
        final text = _reasoningTextFromOutputItem(item);
        final done = _isReasoningDone(item, index, output.length);
        // Keep the same detail item through completion, even when a provider
        // only exposes the duration and never releases its reasoning text.
        blocks.add(
          StructuredOutputReasoningBlock(
            text: text,
            done: done,
            duration: item['duration']?.toString(),
          ),
        );
      case 'function_call':
      case 'custom_tool_call':
        if (itemType == 'function_call') {
          for (final preview in dispatchedVisualizations(item)) {
            blocks.add(
              StructuredOutputToolCallBlock(
                id: preview.id,
                name: preview.name,
                arguments: preview.arguments,
                status: preview.status ?? '',
                done: _isDoneStatus(preview.status, includeCompleted: false),
                toolId: kRenderVisualizationToolId,
              ),
            );
          }
        }
        if (itemType == 'function_call' &&
            item['name'] == 'ask_user' &&
            (item['status'] == 'pending' || item['status'] == 'in_progress')) {
          continue;
        }
        if (itemType == 'function_call' && _isHiddenToolCall(item)) continue;
        final callId =
            item['call_id']?.toString() ?? item['id']?.toString() ?? '';
        final resultItem = toolOutputs[callId];
        final labels = item['display_labels'];
        blocks.add(
          StructuredOutputToolCallBlock(
            id: callId,
            name: _toolName(item, itemType),
            nameIsTitle: _isSubAgentCall(item, itemType),
            arguments: _shownToolArguments(
              item['arguments'] ?? item['input'] ?? '',
            ),
            runningLabel: _label(labels is Map ? labels['running'] : null),
            completedLabel:
                _label(labels is Map ? labels['completed'] : null) ??
                _label(item['display_label']),
            status: itemType == 'function_call'
                ? item['status']?.toString() ?? ''
                : null,
            done:
                resultItem != null ||
                _isDoneStatus(item['status'], includeCompleted: false),
            result: resultItem?['output'] ?? resultItem?['content'],
            files: resultItem?['files'],
            embeds: resultItem?['embeds'],
            toolId: item['tool_type'] == 'builtin' && item['tool_id'] is String
                ? item['tool_id'] as String
                : null,
          ),
        );
      case 'function_call_output':
      case 'custom_tool_call_output':
        continue;
      case 'web_search_call':
      case 'file_search_call':
      case 'computer_call':
        blocks.add(
          StructuredOutputToolCallBlock(
            id: item['id']?.toString() ?? '',
            name: _openAiToolName(itemType),
            arguments: '',
            done: _isOpenAiToolDone(item, index, output.length),
            result: _openAiToolSummary(item),
          ),
        );
      case 'image_generation_call':
        final result = item['result'];
        if (result is String && result.isNotEmpty) {
          final format = item['output_format']?.toString();
          final revisedPrompt = item['revised_prompt'];
          blocks.add(
            StructuredOutputImageBlock(
              url: result.startsWith('data:')
                  ? result
                  : 'data:image/${format == null || format.isEmpty ? 'png' : format};base64,$result',
              description: revisedPrompt is String && revisedPrompt.isNotEmpty
                  ? revisedPrompt
                  : null,
            ),
          );
        }
      case 'code_interpreter':
      case 'open_webui:code_interpreter':
        blocks.add(
          StructuredOutputCodeInterpreterBlock(
            code: item['code']?.toString() ?? '',
            language:
                (item['lang'] ?? item['language'])?.toString() ?? 'python',
            done: _isCodeInterpreterDone(item, index, output.length),
            duration: item['duration']?.toString(),
            output: item['output'],
          ),
        );
      default:
        final text = _messageTextFromOutputItem(item);
        if (text.trim().isNotEmpty) {
          blocks.add(StructuredOutputTextBlock(text: text));
        }
    }
  }

  return List<StructuredOutputBlock>.unmodifiable(blocks);
}

/// Where a compaction Open WebUI's server ran for an answer stands.
enum OutputCompactionStage { running, failed, done }

/// A compaction in an answer's `output` (Open WebUI's
/// `open_webui:context_compaction` item): its place among the items, where
/// it stands, and the summary it made (empty without one).
typedef OutputCompaction = ({
  int index,
  OutputCompactionStage stage,
  String summary,
});

/// The compactions in [output], in order, read as the web client's
/// `buildOutputDisplayItems` reads them: `in_progress` and `failed` as they
/// are, any other status as done, a summary only when it is text.
List<OutputCompaction> outputCompactions(List<dynamic>? output) => [
  if (output != null)
    for (var index = 0; index < output.length; index++)
      if (output[index] case final Map item
          when item['type'] == 'open_webui:context_compaction')
        (
          index: index,
          stage: switch (item['status']) {
            'in_progress' => OutputCompactionStage.running,
            'failed' => OutputCompactionStage.failed,
            _ => OutputCompactionStage.done,
          },
          summary: item['summary'] is String ? item['summary'] as String : '',
        ),
];

final RegExp _openWebUiFilePath = RegExp(r'^/api/v1/files/([\w-]+)/content$');

/// The files a model showed in the chat with Open WebUI's `display_file` tool
/// (0.12.5+), in [output] order, each once, as entries of a message's file
/// list. The tool tells the model the user already sees the file, so it must
/// be shown with the reply. A terminal's file opens in the terminal pane
/// instead and is not among them.
List<Map<String, dynamic>> displayedChatFiles(List<dynamic>? output) {
  if (output == null || output.isEmpty) return const [];
  final results = <String, Map<String, dynamic>>{};
  for (final item in output) {
    if (item is Map && item['type'] == 'function_call_output') {
      final callId = item['call_id']?.toString() ?? item['id']?.toString();
      if (callId != null) results[callId] = _coerceJsonMap(item);
    }
  }
  final files = <Map<String, dynamic>>[];
  final seen = <String>{};
  for (final item in output) {
    if (item is! Map || item['type'] != 'function_call') continue;
    final call = _coerceJsonMap(item);
    final callId = call['call_id']?.toString() ?? call['id']?.toString();
    final file = _displayedChatFile(call, results[callId]);
    if (file != null && seen.add(file['id'] as String)) files.add(file);
  }
  return files;
}

/// The file one `display_file` call showed, from its result: an Open WebUI
/// file that exists, as a message file entry. Null for any other call or
/// result.
Map<String, dynamic>? _displayedChatFile(
  Map<String, dynamic> call,
  Map<String, dynamic>? result,
) {
  if (result == null || call['name'] != 'display_file') return null;
  final parsed = _jsonValue(
    _toolResultText(result['output'] ?? result['content']),
  );
  if (parsed is! Map ||
      parsed['type'] != 'file' ||
      parsed['exists'] == false ||
      parsed['source'] != 'open_webui') {
    return null;
  }
  final path = parsed['path'];
  final match = path is String ? _openWebUiFilePath.firstMatch(path) : null;
  if (match == null) return null;
  final id = match.group(1)!;
  final name = parsed['name'];
  final rawType = parsed['content_type'] ?? parsed['mime_type'];
  final contentType = rawType is String ? rawType : null;
  return <String, dynamic>{
    'type': (contentType?.startsWith('image/') ?? false) ? 'image' : 'file',
    'id': id,
    'url': path,
    'name': name is String && name.isNotEmpty ? name : id,
    'content_type': ?contentType,
  };
}

String _toolResultText(Object? output) {
  if (output is String) return output;
  if (output is! List) return '';
  return [
    for (final part in output)
      if (part is Map && part['text'] is String) part['text'] as String,
  ].join();
}

/// [text] decoded as JSON, twice when it holds an encoded string.
Object? _jsonValue(String text) {
  Object? value = text;
  for (var i = 0; i < 2 && value is String; i++) {
    try {
      value = jsonDecode(value);
    } catch (_) {
      return null;
    }
  }
  return value;
}

Map<String, dynamic> _coerceJsonMap(Map<dynamic, dynamic> value) {
  return value.map((key, value) => MapEntry(key.toString(), value));
}

String _messageTextFromOutputItem(Map<String, dynamic> item) {
  final content = item['content'];
  if (content is String) {
    return content;
  }
  if (content is! List) {
    return '';
  }

  return _textFromOutputParts(content);
}

String _reasoningTextFromOutputItem(Map<String, dynamic> item) {
  final summary = item['summary'];
  final content = item['content'];
  if (summary is List && summary.isNotEmpty) {
    return _textFromOutputParts(summary);
  }
  if (content is String) {
    return content;
  }
  return content is List ? _textFromOutputParts(content) : '';
}

String _textFromOutputParts(List<dynamic> sourceList) {
  final reasoningParts = <String>[];
  for (final part in sourceList) {
    if (part is! Map) continue;
    final text = part['text']?.toString();
    if (text != null && text.isNotEmpty) {
      reasoningParts.add(text);
    }
  }
  return reasoningParts.join();
}

/// Mirrors upstream `buildReasoningToken`: a reasoning item that is followed
/// by another item is finished even when its status still reads
/// `in_progress`. Per-token `response:completion` streams never send the
/// status flip, so the answer item appearing after it is the only signal.
bool _isReasoningDone(Map<String, dynamic> item, int index, int outputLength) {
  final status = item['status']?.toString();
  final hasDuration = item.containsKey('duration');
  final isLastItem = index == outputLength - 1;
  return _isDoneStatus(status) || hasDuration || !isLastItem;
}

bool _isCodeInterpreterDone(
  Map<String, dynamic> item,
  int index,
  int outputLength,
) {
  final status = item['status']?.toString();
  final hasDuration = item.containsKey('duration');
  final isLastItem = index == outputLength - 1;
  return _isDoneStatus(status) || hasDuration || !isLastItem;
}

bool _isDoneStatus(Object? status, {bool includeCompleted = true}) {
  final normalized = status?.toString();
  return (includeCompleted && normalized == 'completed') ||
      normalized == 'failed' ||
      normalized == 'incomplete';
}

/// Mirrors upstream `isHiddenToolCall`: Open WebUI 0.13.1 keeps internal
/// context (memory recall, the skills list, attached knowledge, skill
/// preloads, Tool Search's dispatchers) as tool calls marked `hidden`, which
/// the web client never shows, nor their results. One that still waits on
/// the user stays visible so it can be answered.
bool _isHiddenToolCall(Map<String, dynamic> item) =>
    item['hidden'] == true &&
    !const {'pending', 'queued', 'requires_approval'}.contains(item['status']);

/// Arguments Open WebUI 0.13.1 adds to every tool for itself when tool call
/// labels or Auto approval are on. The server takes them out of a call before
/// it runs, but they stream with the call until then.
const kServerToolArgumentKeys = {'__labels__', '__approval__'};

/// [arguments] without [kServerToolArgumentKeys], once they are complete
/// JSON. A fragment still streaming is left as it is.
Object? _shownToolArguments(Object? arguments) {
  if (arguments is! String) {
    final shown = arguments is Map ? _visibleArguments(arguments) : arguments;
    return isBoundedJson(shown) ? shown : const <String, dynamic>{};
  }
  if (!kServerToolArgumentKeys.any(arguments.contains)) {
    return arguments;
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(arguments);
  } catch (_) {
    return arguments;
  }
  if (decoded is! Map) return arguments;
  return encodeStructuredJson(_visibleArguments(decoded)) ??
      const <String, dynamic>{};
}

Map<dynamic, dynamic> _visibleArguments(Map<dynamic, dynamic> arguments) {
  if (!arguments.keys.any(kServerToolArgumentKeys.contains)) return arguments;
  return {
    for (final entry in arguments.entries)
      if (!kServerToolArgumentKeys.contains(entry.key)) entry.key: entry.value,
  };
}

String? _label(Object? value) {
  if (value is! String) return null;
  final label = value.trim();
  return label.isEmpty ? null : label;
}

/// A call's name as Open WebUI 0.13.5's `buildToolCallToken` gives it: a
/// sub-agent's task goes by its title, else its task, else "Sub-agent" (the
/// web's own word, which hosts may say in theirs), cut at 60 characters,
/// never between the halves of one (the web cuts 60 code units).
const String kSubAgentToolName = 'Sub-agent';

/// Whether [item] is named as a sub-agent's task: any `delegate_task` call,
/// as Open WebUI's web client names one, whichever tool it is.
bool _isSubAgentCall(Map<String, dynamic> item, String itemType) =>
    itemType == 'function_call' && item['name'] == 'delegate_task';

String _toolName(Map<String, dynamic> item, String itemType) {
  final name =
      item['name']?.toString() ??
      (itemType == 'custom_tool_call' ? 'Custom Tool' : '');
  if (!_isSubAgentCall(item, itemType)) return name;
  final Object? arguments;
  try {
    final raw = item['arguments'];
    arguments = raw is String ? jsonDecode(raw.isEmpty ? '{}' : raw) : raw;
  } catch (_) {
    return kSubAgentToolName;
  }
  // JavaScript's `args.title || args.task || 'Sub-agent'`.
  String? truthy(Object? value) => switch (value) {
    null || false || '' => null,
    num() when value == 0 || value.isNaN => null,
    _ => value.toString(),
  };
  final named = arguments is Map && isBoundedJson(arguments)
      ? truthy(arguments['title']) ?? truthy(arguments['task'])
      : null;
  return takeUnicodeScalarPrefix(named ?? kSubAgentToolName, 60);
}

String _openAiToolName(String itemType) {
  return switch (itemType) {
    'web_search_call' => 'Web Search',
    'file_search_call' => 'File Search',
    'computer_call' => 'Computer Use',
    _ => itemType,
  };
}

bool _isOpenAiToolDone(Map<String, dynamic> item, int index, int outputLength) {
  final status = item['status']?.toString();
  return _isDoneStatus(status) || index != outputLength - 1;
}

String _openAiToolSummary(Map<String, dynamic> item) {
  final itemType = item['type']?.toString();
  final action = item['action'];
  if (itemType == 'web_search_call' && action is Map) {
    final actionType = action['type']?.toString();
    if (actionType == 'search') {
      final queries = _stringList(action['queries']);
      final query = action['query']?.toString() ?? '';
      return queries.isNotEmpty
          ? 'Search: ${queries.join(', ')}'
          : query.isNotEmpty
          ? 'Search: $query'
          : '';
    }
    if (actionType == 'open_page') {
      final url = action['url']?.toString() ?? '';
      return url.isEmpty ? '' : 'Open page: $url';
    }
    if (actionType == 'find_in_page') {
      final pattern = action['pattern']?.toString() ?? '';
      return pattern.isEmpty ? '' : 'Find in page: $pattern';
    }
  }

  if (itemType == 'file_search_call') {
    final queries = _stringList(item['queries']);
    return queries.isEmpty ? '' : 'Queries: ${queries.join(', ')}';
  }

  if (itemType == 'computer_call') {
    if (action is Map && action['type'] != null) {
      return 'Action: ${action['type']}';
    }
    final actions = item['actions'];
    if (actions is List && actions.isNotEmpty) {
      final actionTypes = actions
          .map((action) {
            if (action is Map && action['type'] != null) {
              return action['type'].toString();
            }
            return '?';
          })
          .toList(growable: false);
      return 'Actions: ${actionTypes.join(', ')}';
    }
  }

  return '';
}

List<String> _stringList(Object? value) {
  if (value is! List) return const [];
  return [
    for (final item in value)
      if (item != null && item.toString().isNotEmpty) item.toString(),
  ];
}
