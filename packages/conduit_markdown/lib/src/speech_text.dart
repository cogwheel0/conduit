/// Turning a model's answer into the pieces a voice speaks.
///
/// Mirrors Open WebUI's `getMessageContentParts` family, so an answer is split
/// the same way whether a phone or a desktop reads it aloud, and the cursor
/// logic that lets a streaming answer be spoken while it is still arriving.
library;

import 'fences.dart' show fencedLines;
import 'markdown_preprocessor.dart';
import 'semantic_details.dart';

/// Open WebUI's `TTS_SPLIT_ON` values.
const String speechSplitOnPunctuation = 'punctuation';
const String speechSplitOnParagraphs = 'paragraphs';
const String speechSplitOnNone = 'none';

const int _speechMergeMinWords = 4;
const int _speechMergeMinChars = 50;

/// Mirrors OpenWebUI's `extractSentences`.
List<String> extractSentences(String text) {
  final codeBlocks = <String>[];
  var processed = text;
  var codeBlockIndex = 0;

  final codeBlockRegex = RegExp(r'```[\s\S]*?```', multiLine: true);
  processed = processed.replaceAllMapped(codeBlockRegex, (match) {
    final placeholder = '\u0000$codeBlockIndex\u0000';
    codeBlocks.add(match.group(0)!);
    codeBlockIndex++;
    return placeholder;
  });

  final sentences = processed.split(RegExp(r'(?<=[.!?])\s+|\n+')).toList();

  return sentences
      .map((sentence) {
        return sentence.replaceAllMapped(RegExp(r'\u0000(\d+)\u0000'), (m) {
          final idx = int.parse(m.group(1)!);
          return idx < codeBlocks.length ? codeBlocks[idx] : '';
        });
      })
      .map(ConduitMarkdownPreprocessor.cleanText)
      .where((s) => s.isNotEmpty)
      .toList();
}

/// Mirrors OpenWebUI's `extractParagraphsForAudio`.
List<String> extractParagraphsForAudio(String text) {
  final codeBlocks = <String>[];
  var processed = text;
  var codeBlockIndex = 0;

  final codeBlockRegex = RegExp(r'```[\s\S]*?```', multiLine: true);
  processed = processed.replaceAllMapped(codeBlockRegex, (match) {
    final placeholder = '\u0000$codeBlockIndex\u0000';
    codeBlocks.add(match.group(0)!);
    codeBlockIndex++;
    return placeholder;
  });

  final paragraphs = processed
      .split(RegExp(r'\n+'))
      .map((paragraph) {
        return paragraph.replaceAllMapped(RegExp(r'\u0000(\d+)\u0000'), (m) {
          final idx = int.parse(m.group(1)!);
          return idx < codeBlocks.length ? codeBlocks[idx] : '';
        });
      })
      .map(ConduitMarkdownPreprocessor.cleanText)
      .where((s) => s.isNotEmpty)
      .toList();

  return paragraphs;
}

/// Mirrors OpenWebUI's `extractSentencesForAudio`.
List<String> extractSentencesForAudio(String text) {
  final sentences = extractSentences(text);

  final mergedChunks = <String>[];
  for (final sentence in sentences) {
    if (mergedChunks.isEmpty) {
      mergedChunks.add(sentence);
    } else {
      final lastIndex = mergedChunks.length - 1;
      final previousText = mergedChunks[lastIndex];
      final wordCount = previousText.split(RegExp(r'\s+')).length;
      final charCount = previousText.length;

      if (wordCount < _speechMergeMinWords ||
          charCount < _speechMergeMinChars) {
        mergedChunks[lastIndex] = '$previousText $sentence';
      } else {
        mergedChunks.add(sentence);
      }
    }
  }

  return mergedChunks;
}

/// Mirrors OpenWebUI's `getMessageContentParts`.
List<String> getMessageContentParts(
  String content, {
  String splitOn = speechSplitOnPunctuation,
}) {
  return _splitSpeech(stripDetailsForSpeech(content), splitOn);
}

List<String> _splitSpeech(String sanitizedContent, String splitOn) {
  switch (splitOn) {
    case speechSplitOnParagraphs:
      return extractParagraphsForAudio(sanitizedContent);
    case speechSplitOnNone:
      final cleaned = ConduitMarkdownPreprocessor.cleanText(
        sanitizedContent.replaceAll(_blankLinePadding, ''),
      );
      return cleaned.isEmpty ? const [] : [cleaned];
    case speechSplitOnPunctuation:
    default:
      return extractSentencesForAudio(sanitizedContent);
  }
}

final _blankLinePadding = RegExp(r'^[ \t]+(?=\r?$)', multiLine: true);
final _sentenceEnd = RegExp(
  r'''[.!?](?:[*_~"'”’»\)\]\}]|&quot;|&#39;)*(?=\s|$)|\n''',
);

int? _lastSentenceEnd(String text) {
  final links = ConduitMarkdownPreprocessor.speechLinks(text).iterator;
  var hasLink = links.moveNext();
  int? end;
  for (final match in _sentenceEnd.allMatches(text)) {
    while (hasLink && links.current.end <= match.start) {
      hasLink = links.moveNext();
    }
    if (!hasLink || match.start < links.current.start) end = match.end;
  }
  return end;
}

String _maskFencedSpeech(String text) {
  if (!text.contains('```') && !text.contains('~~~')) return text;
  final lines = text.split('\n');
  final fenced = fencedLines(lines);
  // Keep source offsets so tool boundaries still index the same locations.
  return [
    for (var i = 0; i < lines.length; i++)
      fenced[i] ? ' ' * lines[i].length : lines[i],
  ].join('\n');
}

/// Splits a growing answer without merging speech across a tool boundary.
/// The final chunk is still buffered unless it ended at such a boundary.
({List<String> chunks, bool trailingComplete}) streamingSpeechParts(
  String content, {
  String splitOn = speechSplitOnPunctuation,
}) {
  final boundaries = <int>[];
  final visible = _maskFencedSpeech(
    stripDetailsForSpeech(content, onToolBoundary: boundaries.add),
  );
  final chunks = <String>[];
  var from = 0;
  for (final boundary in boundaries) {
    final beforeTool = visible.substring(from, boundary);
    final end = _lastSentenceEnd(beforeTool);
    if (end == null) continue;
    chunks.addAll(_splitSpeech(beforeTool.substring(0, end), splitOn));
    from += end;
  }
  final trailing = _splitSpeech(visible.substring(from), splitOn);
  return (
    chunks: [...chunks, ...trailing],
    trailingComplete: boundaries.isNotEmpty && trailing.isEmpty,
  );
}

/// The chunks a streaming feed made speakable, plus the cursor to resume from.
class StreamingChunkAdvance {
  const StreamingChunkAdvance({
    required this.chunks,
    required this.fedChunkCount,
    required this.spokenText,
  });

  /// Newly speakable chunks, trimmed, in playback order.
  final List<String> chunks;

  /// How many chunks of the current split have been consumed.
  final int fedChunkCount;

  /// Everything handed to playback so far, concatenated. The cursor is
  /// re-derived from this after a re-split.
  final String spokenText;
}

/// Advances speech from a growing reply, releasing complete text at tool boundaries.
StreamingChunkAdvance advanceStreamingSpeech({
  required String text,
  required String splitOn,
  required int fedChunkCount,
  required String spokenText,
  required bool finalized,
}) {
  final parts = streamingSpeechParts(text, splitOn: splitOn);
  return advanceStreamingChunks(
    chunks: parts.chunks,
    fedChunkCount: fedChunkCount,
    spokenText: spokenText,
    finalized: finalized || parts.trailingComplete,
  );
}

/// Advances a streaming read-aloud by one feed of the whole answer so far.
///
/// [chunks] is the fresh split of the accumulated text; the result is what is
/// newly speakable and the cursor for the next feed. The last chunk is held
/// back until [finalized], since it is still growing.
StreamingChunkAdvance advanceStreamingChunks({
  required List<String> chunks,
  required int fedChunkCount,
  required String spokenText,
  required bool finalized,
}) {
  // Hold the trailing chunk back until finalization: it is still growing.
  final speakableCount = finalized
      ? chunks.length
      : (chunks.length <= 1 ? 0 : chunks.length - 1);

  final resolved = _resolveStreamingCursor(
    chunks: chunks,
    fedChunkCount: fedChunkCount,
    spokenText: spokenText,
  );
  var cursor = resolved.cursor;
  final spoken = StringBuffer(resolved.spokenText);
  final pending = <String>[];

  // The part of the old response that playback heard past the point the two
  // versions stop agreeing. A rewrite usually touches one sentence and leaves
  // the rest alone, so the sentences after it are still in here and must not be
  // spoken twice.
  final alreadyHeard = spokenText.substring(resolved.spokenText.length);
  var heardCursor = 0;

  while (cursor < speakableCount) {
    final chunk = chunks[cursor];
    cursor++;
    final trimmed = chunk.trim();
    if (trimmed.isEmpty) {
      continue;
    }
    spoken.write(trimmed);
    if (heardCursor < alreadyHeard.length) {
      // Tool tiles can disappear from a snapshot, changing more than one
      // chunk boundary. Consume the matching history a chunk at a time.
      final prefix = _matchSpokenPrefix(trimmed, alreadyHeard, heardCursor);
      if (prefix != null) {
        heardCursor = prefix.heardEnd;
        final suffix = trimmed.substring(prefix.chunkEnd).trimLeft();
        if (suffix.isNotEmpty) pending.add(suffix);
        continue;
      }
      // Scan forward only, so a sentence that repeats later in the answer is
      // still spoken once for each time the old version was heard.
      final at = alreadyHeard.indexOf(trimmed, heardCursor);
      if (at >= 0) {
        heardCursor = at + trimmed.length;
        continue;
      }
    }
    pending.add(trimmed);
  }

  // Whatever is left of the old response playback heard stays on the end. Mid
  // stream the trailing chunk is held back, so a sentence beyond it is heard
  // history the next feed still has to match against; dropping it here would
  // let finalization queue that sentence a second time.
  spoken.write(alreadyHeard.substring(heardCursor));

  return StreamingChunkAdvance(
    chunks: pending,
    fedChunkCount: cursor,
    spokenText: spoken.toString(),
  );
}

final _whitespace = RegExp(r'\s');
final _nonWhitespace = RegExp(r'\S');

({int chunkEnd, int heardEnd})? _matchSpokenPrefix(
  String chunk,
  String heard,
  int heardStart,
) {
  // The cursor stores old chunks without separators, so a newly merged
  // chunk can have whitespace that the already-spoken text lacks.
  final previous = _nonWhitespace.allMatches(heard, heardStart).iterator;
  var chunkEnd = 0;
  var heardEnd = heardStart;
  for (final match in _nonWhitespace.allMatches(chunk)) {
    if (!previous.moveNext()) {
      return chunkEnd > 0 && _whitespace.matchAsPrefix(chunk, chunkEnd) != null
          ? (chunkEnd: chunkEnd, heardEnd: heard.length)
          : null;
    }
    final old = previous.current;
    if (chunk.codeUnitAt(match.start) != heard.codeUnitAt(old.start)) {
      return null;
    }
    chunkEnd = match.end;
    heardEnd = old.end;
  }
  return (chunkEnd: chunkEnd, heardEnd: heardEnd);
}

/// Where the feed cursor sits in a freshly derived split, and the text behind
/// it.
class _StreamingCursor {
  const _StreamingCursor(this.cursor, this.spokenText);

  final int cursor;
  final String spokenText;
}

/// Re-derives the feed cursor by matching the split against the text already
/// handed to playback.
///
/// The split is re-derived from the whole accumulated response on every feed,
/// so a `</details>` arriving late removes that block from the sanitized body
/// and shifts every later chunk left. A bare index would then point past
/// sentences nobody has spoken, typically the answer itself, which is what
/// makes a response go silent after a tool call. Matching on running text
/// instead of on a single chunk keeps the cursor exact even when the same
/// sentence appears more than once, and a server rewrite mid-answer resumes at
/// the point the two versions stop agreeing.
_StreamingCursor _resolveStreamingCursor({
  required List<String> chunks,
  required int fedChunkCount,
  required String spokenText,
}) {
  if (spokenText.isEmpty || fedChunkCount <= 0) {
    return const _StreamingCursor(0, '');
  }

  final replayed = StringBuffer();
  var cursor = 0;
  var matched = '';
  for (final chunk in chunks) {
    replayed.write(chunk.trim());
    final candidate = replayed.toString();
    if (!spokenText.startsWith(candidate)) {
      break;
    }
    cursor++;
    matched = candidate;
    if (candidate.length == spokenText.length) {
      break;
    }
  }
  return _StreamingCursor(cursor, matched);
}
