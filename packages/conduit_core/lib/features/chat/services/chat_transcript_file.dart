import 'package:conduit_markdown/conduit_markdown.dart'
    show AnswerPart, AnswerPartKind, ConduitMarkdownPreprocessor, answerParts;

import '../../../models/chat_comparison.dart';
import '../../../models/chat_message.dart';
import '../../../utils/undisguised_name.dart';

/// The name an answer shows for its [model], which stored [storedName]; null
/// when there is none a person would know.
typedef TranscriptModelName = String? Function(
  String? model,
  String? storedName,
);

final _mention = RegExp(r'<@[A-Z]:[^|>]+\|([^>]+)>');
final _skillMention = RegExp(r'<\$[^|>]+\|([^>]+)>');
final _dataPicture = RegExp(r'!\[([^\]]*)\]\(data:[^)]*\)');
final _backticks = RegExp('`+');

/// The conversation as a person reads it, as Markdown: each question and
/// answer in turn, with the model that answered, and files by name. For a
/// chat no Open WebUI server keeps. With [thinking], what a model wrote
/// before its answer stands above it as a quote.
///
/// In a comparison every column's current answer is there, in order, and the
/// merged one. Ids, addresses, a tool's arguments and results, and why an
/// answer failed are left out.
String writeChatTranscript({
  required String title,
  required List<ChatMessage> messages,
  required bool thinking,
  required TranscriptModelName modelName,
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
          for (final part in answerParts(answer.content))
            _answerPart(part, thinking: thinking),
          _fileNames(files, answer: true),
          if (answer.error != null) '*This answer failed.*',
        ]);
      }
      final merged = [for (final slot in group.slots) ?slot.current.merged]
          .firstOrNull;
      if (merged != null) {
        add('Assistant (merged)', [
          for (final part in answerParts(merged.content))
            _answerPart(part, thinking: thinking),
        ]);
      }
    }
  }
  return '${sections.join('\n\n')}\n';
}

String _oneLine(String text) =>
    undisguisedName(text.replaceAll(RegExp(r'\s+'), ' ').trim());

String _question(String text) => text
    .replaceAllMapped(_mention, (match) => '@${match[1]}')
    .replaceAllMapped(_skillMention, (match) => '\$${match[1]}')
    .trim();

String _answerPart(
  AnswerPart part, {
  required bool thinking,
}) => switch (part.kind) {
  AnswerPartKind.text =>
    ConduitMarkdownPreprocessor.sanitizeForClipboard(part.source)
        .replaceAllMapped(
          _dataPicture,
          (match) => '*${match[1]!.trim().isEmpty ? 'Image' : match[1]}*',
        ),
  AnswerPartKind.thinking =>
    thinking && part.body.isNotEmpty
        ? _quote(part.title.isEmpty ? 'Thinking' : part.title, part.body)
        : '',
  AnswerPartKind.tool =>
    part.title.trim().isEmpty
        ? '*Used a tool*'
        : '*Used a tool:* `${_oneLine(part.title.replaceAll(_backticks, "'"))}`',
  AnswerPartKind.code =>
    part.body.isEmpty
        ? ''
        : _quote(part.title.isEmpty ? 'Code' : part.title, part.body),
};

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
