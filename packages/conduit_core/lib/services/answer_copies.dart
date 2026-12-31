/// Comparing two copies of one Open WebUI answer, as this device and the
/// server each hold it: which holds more, and what a stored copy shows when
/// it is read again.
library;

import 'package:conduit_markdown/conduit_markdown.dart'
    show
        MarkupBlock,
        comparableAssistantBody,
        containsRenderedSemanticDetails,
        serverBodyDropsLocalReasoningTiming,
        withoutBlocks;

import 'package:conduit_core/services/direct_replay_output.dart'
    show parseConduitDirectReplayOutput;
import 'package:conduit_core/services/structured_output.dart'
    show parseOpenWebUIStructuredOutput;
import 'package:conduit_core/services/structured_output_renderer.dart'
    show renderStructuredOutputBlocks;

/// Whether an answer's [content] and [output] hold more than another copy of
/// it ([otherContent], [otherOutput]): more text, or, with as much text, more
/// text in its reasoning and tool blocks, more output items, a block where
/// the copy has none, or the reasoning's duration the copy lacks. Text is
/// compared without those blocks, which two renders of one answer write
/// differently, and they never outweigh more text.
bool answerHoldsMoreThan(
  String content,
  List<Object?>? output,
  String otherContent,
  List<Object?>? otherOutput,
) {
  final text = comparableAssistantBody(content).length;
  final otherText = comparableAssistantBody(otherContent).length;
  if (text != otherText) return text > otherText;
  final blockText = answerBlockTextLength(content);
  final otherBlockText = answerBlockTextLength(otherContent);
  if (blockText != otherBlockText) return blockText > otherBlockText;
  final items = output?.length ?? 0;
  final otherItems = otherOutput?.length ?? 0;
  if (items != otherItems) return items > otherItems;
  return (containsRenderedSemanticDetails(content) &&
          !containsRenderedSemanticDetails(otherContent)) ||
      serverBodyDropsLocalReasoningTiming(content, otherContent);
}

final _detailsMarkup = [
  MarkupBlock(RegExp(r'<details\b', caseSensitive: false)),
  MarkupBlock(RegExp('</details>', caseSensitive: false), hasAttributes: false),
  MarkupBlock(
    RegExp(r'<summary\b', caseSensitive: false),
    closing: RegExp('</summary>', caseSensitive: false),
  ),
];
final RegExp _whitespace = RegExp(r'\s+');

/// How much text [content]'s reasoning and tool blocks hold, without their
/// tags and summaries, which carry the duration and so differ between two
/// renders of one block.
int answerBlockTextLength(String content) =>
    withoutBlocks(content, _detailsMarkup).replaceAll(_whitespace, '').length -
    comparableAssistantBody(content).replaceAll(_whitespace, '').length;

/// What makes an answer of a message besides its text.
const answerParts = [
  'output',
  'files',
  'embeds',
  'sources',
  'code_executions',
  'followUps',
];

/// What [output] shows of itself, rendered as the chat's parser and Open
/// WebUI's web client take it. Null when it shows nothing: there is none, or
/// it is a Direct answer's, kept only to be replayed to its provider.
String? outputShows(List<Map<String, dynamic>>? output) =>
    output == null ||
        output.isEmpty ||
        parseConduitDirectReplayOutput(output) != null
    ? null
    : renderStructuredOutputBlocks(parseOpenWebUIStructuredOutput(output));

/// What a stored answer with [content] and [output] shows when it is read
/// again: what its output does ([outputShows]), else [content].
String storedAnswerShows(String content, List<Map<String, dynamic>>? output) =>
    outputShows(output) ?? content;

/// Whether a stored answer with [content] and [payload] shows anything of itself:
/// words ([storedAnswerShows]), or another of its [answerParts].
bool storedAnswerShowsAnything(String content, Map<String, dynamic> payload) =>
    storedAnswerShows(content, storedOutput(payload)).trim().isNotEmpty ||
    answerParts.any((part) => part != 'output' && hasAnswerPart(payload, part));

/// Whether a stored message's [payload] has something of [part], one of
/// [answerParts].
bool hasAnswerPart(Map<String, dynamic> payload, String part) =>
    switch (payload[part]) {
      final List items => items.isNotEmpty,
      _ => false,
    };

/// The structured output in a stored message's [payload], if there is any.
List<Map<String, dynamic>>? storedOutput(Map<String, dynamic> payload) =>
    switch (payload['output']) {
      final List items => [
        for (final item in items)
          if (item is Map) Map<String, dynamic>.from(item),
      ],
      _ => null,
    };

/// Whether [shown] holds more text than [other], each as a copy of one
/// answer shows it ([storedAnswerShows]): more of its own text, or more in
/// its reasoning and tool blocks ([answerBlockTextLength]).
bool showsMoreTextThan(String shown, String other) =>
    comparableAssistantBody(shown).length >
        comparableAssistantBody(other).length ||
    answerBlockTextLength(shown) > answerBlockTextLength(other);

/// Whether a stored copy of an answer ([content], [output]) shows more when
/// read again than another ([otherContent], [otherOutput]), by
/// [answerHoldsMoreThan]: each copy's output rendered with its text, so its
/// items are not counted twice.
bool storedAnswerHoldsMoreThan(
  String content,
  List<Map<String, dynamic>>? output,
  String otherContent,
  List<Map<String, dynamic>>? otherOutput,
) => answerHoldsMoreThan(
  storedAnswerShows(content, output),
  null,
  storedAnswerShows(otherContent, otherOutput),
  null,
);
