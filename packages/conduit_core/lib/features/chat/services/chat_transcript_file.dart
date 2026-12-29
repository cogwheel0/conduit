import 'package:conduit_markdown/conduit_markdown.dart'
    show
        AnswerPart,
        AnswerPartKind,
        answerParts,
        picturesByName,
        readableThinking,
        semanticDetailsAt;

import '../../../models/chat_comparison.dart';
import '../../../models/chat_message.dart';
import '../../../services/semantic_message_builder.dart'
    show unescapeRenderedAnswerText;
import '../../../utils/undisguised_name.dart';
import '../../librechat/services/librechat_answer_errors.dart'
    show isLibreChatReplyError;

/// The name an answer shows for its [model], which stored [storedName]; null
/// when there is none a person would know.
typedef TranscriptModelName = String? Function(
  String? model,
  String? storedName,
);

final _mention = RegExp(r'<@[A-Z]:[^|>]+\|([^>]+)>');
final _skillMention = RegExp(r'<\$[^|>]+\|([^>]+)>');
final _blankLinesFirst = RegExp(r'^(?:[ \t]*\n)+');
final _backticks = RegExp('`+');

/// The conversation as a person reads it, as Markdown: each question and
/// answer in turn, with the model that answered, and files and pictures by
/// name. For a chat no Open WebUI server keeps. With [thinking], what a model
/// wrote before its answer stands above it as a quote.
///
/// [libreChat] says that a LibreChat server keeps it.
///
/// In a comparison every column's current answer is there, in order, and the
/// merged one. Ids, addresses, a tool's arguments and results, and why an
/// answer failed are left out.
String writeChatTranscript({
  required String title,
  required List<ChatMessage> messages,
  required bool thinking,
  required TranscriptModelName modelName,
  bool libreChat = false,
}) {
  final heading = title.replaceAll(RegExp(r'\s+'), ' ').trim();
  final sections = <String>['# ${heading.isEmpty ? 'Chat' : heading}'];
  void add(String speaker, List<String> blocks) => sections.addAll([
    '## $speaker',
    ...blocks.where((block) => block.isNotEmpty),
  ]);

  for (final message in messages) {
    if (message.role == 'user') {
      add('User', [
        _question(message.content),
        _fileNames(message.files, answer: false),
      ]);
    } else if (message.role == 'assistant') {
      final group = ChatComparisonGroup.fromMessage(message);
      for (final slot in group.slots) {
        final answer = slot.current;
        final version = answer.versionIndex;
        final files = version == null
            ? message.files
            : message.versions[version].files;
        final name = modelName(answer.model, answer.modelName)?.trim() ?? '';
        add(name.isEmpty ? 'Assistant' : 'Assistant (${_oneLine(name)})', [
          if (!_isWhyItFailed(
            answer.content,
            answer.error,
            libreChat: libreChat,
          ))
            ..._answer(answer.content, thinking: thinking),
          _fileNames(files, answer: true),
          if (answer.error != null) '*This answer failed.*',
        ]);
      }
      final merged = [for (final slot in group.slots) ?slot.current.merged]
          .firstOrNull;
      if (merged != null) {
        add('Assistant (merged)', _answer(merged.content, thinking: thinking));
      }
    }
  }
  return '${sections.join('\n\n')}\n';
}

String _oneLine(String text) =>
    undisguisedName(text.replaceAll(RegExp(r'\s+'), ' ').trim());

String _question(String text) => picturesByName(
  text
      .replaceAllMapped(_mention, (match) => '@${match[1]}')
      .replaceAllMapped(_skillMention, (match) => '\$${match[1]}'),
).trim();

/// Whether [content], a failed answer's text, is no answer but why it failed.
/// LibreChat keeps that there, in words of its own ([libreChat]).
bool _isWhyItFailed(
  String content,
  ChatMessageError? error, {
  required bool libreChat,
}) {
  final text = content.trim();
  return error != null &&
      text.isNotEmpty &&
      (text == error.content?.trim() ||
          text == error.failure?.words?.trim() ||
          libreChat && isLibreChatReplyError(text, error));
}

/// The answer [content] in blocks. Its own words are as the chat shows them:
/// characters stored for the page are themselves again, and code, which is stored
/// as it was written, stays so. The blank lines are the answer's.
List<String> _answer(String content, {required bool thinking}) => [
  for (final block in answerBlocks(
    content,
    words: (text, place) => picturesByName(
      unescapeRenderedAnswerText(
        picturesByName(text, hidesUnused: true, section: place),
        preserveSemanticDetails: true,
      ),
      section: place,
    ),
    section: (part) => _section(part, thinking: thinking),
  ))
    block.replaceFirst(_blankLinesFirst, '').trimRight(),
];

/// An answer as stored, [content], in blocks: its own words and its sections in
/// turn. [words] cleans the words as one text, since a link may have its
/// address behind a section; `place` stands in it for each. [section] writes a
/// section; null leaves it out.
List<String> answerBlocks(
  String content, {
  required String Function(String text, String place) words,
  required String? Function(AnswerPart part) section,
}) {
  var place = '\u0000section\u0000';
  while (content.contains(place)) {
    place = '\u0000$place';
  }
  final text = StringBuffer();
  final sections = <String>[];
  for (final part in answerParts(content)) {
    if (part.kind == AnswerPartKind.text) {
      text.write(part.source);
    } else if (section(part) case final written?) {
      text.write('\n\n$place\n\n');
      sections.add(written);
    }
  }
  var stretches = words('$text', place).split(place);
  if (stretches.length <= sections.length) {
    // A link that was never finished ran across a section, and its place went
    // with it: each stretch is cleaned alone.
    stretches = [
      for (final stretch in '$text'.split(place)) words(stretch, place),
    ];
  }
  return [
    for (final (index, stretch) in stretches.indexed) ...[
      stretch,
      if (index < sections.length) sections[index],
    ],
  ];
}

String _section(
  AnswerPart part, {
  required bool thinking,
}) => switch (part.kind) {
  AnswerPartKind.text => part.source,
  AnswerPartKind.thinking => thinking ? quotedThinking(part) : '',
  AnswerPartKind.tool =>
    part.title.trim().isEmpty
        ? '*Used a tool*'
        : '*Used a tool:* `${_oneLine(part.title.replaceAll(_backticks, "'"))}`',
  AnswerPartKind.code =>
    part.body.isEmpty
        ? ''
        : _quote(
            part.title.isEmpty ? 'Code' : part.title,
            picturesByName(part.body).trim(),
          ),
};

/// A [part] of an answer that is thinking, as a quote under its label; empty
/// when there is nothing to read in it.
String quotedThinking(AnswerPart part) {
  final body = readableThinking(part);
  return body.isEmpty ? '' : _quote(_thinkingLabel(part), body);
}

/// The label a server gave [part], unless it gave none, or left the one of
/// thinking that goes on where it is over.
String _thinkingLabel(AnswerPart part) {
  final title = part.title;
  if (title.isEmpty) return 'Thinking';
  if (title != 'Thinking…' && title != 'Thinking...') return title;
  final goesOn =
      semanticDetailsAt(part.source, 0)?.attributes['done'] == 'false';
  return goesOn ? title : 'Thinking';
}

/// [body], as a quote under its [title].
String _quote(String title, String body) => [
  '**$title**',
  '',
  ...body.split('\n'),
].map((line) => line.trimRight().isEmpty ? '>' : '> $line').join('\n');

/// The names of [files], never their addresses.
String _fileNames(List<Map<String, dynamic>>? files, {required bool answer}) {
  final names = [
    for (final file in files ?? const <Map<String, dynamic>>[])
      switch (file['name'] ?? file['filename']) {
        final String name when _isName(name) => _oneLine(name),
        _ => '${file['type']}'.startsWith('image') ? 'Image' : 'File',
      },
  ];
  if (names.isEmpty) return '';
  return '*${answer ? 'Files' : 'Attached'}: ${names.join(', ')}*';
}

/// A name a file was given, not where it is.
bool _isName(String name) =>
    name.trim().isNotEmpty &&
    !name.startsWith('data:') &&
    !name.contains('://') &&
    !name.startsWith('/');
