import '../../../models/chat_message.dart';
import '../../../utils/recency_sections.dart';
import 'transcript_rows.dart';

/// The pause after which the next message has a time above it.
const Duration kTranscriptTimeLineGap = Duration(hours: 1);

/// When [message] was written, or null when nothing says so: a stored message
/// without a time, or one whose server gave none (LibreChat's is then at the
/// epoch, a Hermes session's counts its rows from there).
DateTime? knownMessageTime(ChatMessage message) =>
    message.timeUnknown || message.timestamp.year < 2000
    ? null
    : message.timestamp;

/// The messages of a transcript that have a line with their time above them,
/// by id: the first one, the first of a day, and one that comes more than
/// [kTranscriptTimeLineGap] after the answer before it ended, as in Open
/// WebUI's web client.
///
/// Days are [timelineDays]' at [now]. A message whose time is not known has no
/// line, and is passed over in counting. A line never stands inside an answer:
/// one of several messages, or one the server went on with by itself.
///
/// [followsUnloadedRows] says [messages] continue earlier ones not loaded yet:
/// what stands above the first is not known then, and it has no line.
Map<String, DateTime> transcriptTimeLines(
  List<ChatMessage> messages, {
  required DateTime now,
  bool followsUnloadedRows = false,
}) {
  final starts = <(ChatMessage, DateTime, bool)>[];
  DateTime? ended;
  var inAnswer = false;
  for (final message in messages) {
    if (message.serverWritten != null || transcriptRowIsSkipped(message)) {
      continue;
    }
    final assistant = message.role == 'assistant';
    final continues = assistant && inAnswer;
    inAnswer = assistant;
    final time = knownMessageTime(message);
    if (time == null) continue;
    if (!continues) {
      final paused =
          ended != null && time.difference(ended) > kTranscriptTimeLineGap;
      starts.add((message, time, paused));
    }
    ended = message.answerEndedAt ?? time;
  }
  final days = timelineDays([
    for (final (_, time, _) in starts) time,
  ], now: now);
  return {
    for (final (i, (message, time, paused)) in starts.indexed)
      if (paused || days[i]!.startsDay && (i > 0 || !followsUnloadedRows))
        message.id: time,
  };
}

/// The messages of [messages], by id, whose line is another or gone since
/// those in [older] joined them from above, or that have one only now: the
/// first there was, or one after an answer that the older ones began.
/// [followsUnloadedRows] is about [messages] as they are now.
Set<String> transcriptTimeLinesChanged(
  List<ChatMessage> messages, {
  required Set<String> older,
  required DateTime now,
  required bool followsUnloadedRows,
}) {
  final held = [
    for (final message in messages)
      if (!older.contains(message.id)) message,
  ];
  final before = transcriptTimeLines(held, now: now, followsUnloadedRows: true);
  final after = transcriptTimeLines(
    messages,
    now: now,
    followsUnloadedRows: followsUnloadedRows,
  );
  return {
    for (final message in held)
      if (before[message.id] != after[message.id]) message.id,
  };
}
