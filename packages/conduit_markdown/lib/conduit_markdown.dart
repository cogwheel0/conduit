/// Markdown preprocessing and the parsers that turn a model's output into a
/// block model.
///
/// Pure Dart with no Flutter and no `dart:io`, so the desktop renderer can
/// import it: parsing happens once, here, and each front-end only turns the
/// resulting blocks into its own widgets or DOM.
library;

export 'src/answer_parts.dart';
export 'src/artifacts.dart';
export 'src/citation_parser.dart';
export 'src/closed_markup.dart';
export 'src/code_interpreter_runs.dart' show stripTerminalEscapes;
export 'src/code_language.dart';
export 'src/code_tags.dart';
export 'src/details_block_syntax.dart';
export 'src/embed_utils.dart';
export 'src/escaped_text.dart';
export 'src/fence_repairs.dart'
    show
        FenceReader,
        FencedLine,
        FencedText,
        farthestFence,
        fenceBehindWords,
        readFences;
export 'src/fences.dart' show FenceRole, FenceScanner;
export 'src/hermes_lines.dart';
export 'src/linear_inline_syntaxes.dart';
export 'src/markdown_alerts.dart';
export 'src/markdown_code_regions.dart'
    show fencedCodeBlocks, fencedCodeLines, verbatimInline;
export 'src/markdown_preprocessor.dart';
export 'src/math_spans.dart'
    show MathDelimiter, MathSpan, MathTokenizer, tokenizeMathOutsideDetailsTags;
export 'src/markup_blocks.dart';
export 'src/mention_inline_syntax.dart';
export 'src/message_blocks.dart';
export 'src/message_segmenter.dart'
    show
        assistantContentPieces,
        drawnSectionCount,
        prepareAssistantMarkdown,
        segmentAssistantMessage,
        stripTrailingIncompleteToolCallDetails;
export 'src/message_segments.dart';
export 'src/next_in_text.dart';
export 'src/pictures_by_name.dart';
export 'src/plain_markdown.dart';
export 'src/plugin_drawings.dart';
export 'src/reasoning_parser.dart';
export 'src/reference_definitions.dart' show continuesParagraph;
export 'src/section_groups.dart';
export 'src/semantic_details.dart';
export 'src/speech_text.dart';
export 'src/step_definitions.dart' show StepDefinitions;
export 'src/streaming_markdown_completion.dart';
export 'src/tool_calls_parser.dart';
export 'src/tool_results.dart' show toolResultText;
export 'src/typesetting.dart';
export 'src/words_begin.dart';
