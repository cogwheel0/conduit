/// Where an edit, a regenerate, an undo or a branch meets a Hermes session's
/// stored transcript.
///
/// Conduit's chat holds what the transcript showed when it was opened plus
/// the turns sent since, which carry no row ids. A chat message is matched
/// to its transcript row by its place among the user messages, checked
/// against the text the row stores; a match that is not certain finds
/// nothing rather than cutting at a guess.
library;

import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_stored_prompt.dart'
    show kHermesStoredPromptMeta;
import 'package:conduit_core/models/chat_message.dart';

/// Metadata key of the note a chat keeps where the user kept its model over
/// a switch Hermes held: the prompt before it was never sent.
const String kHermesModelSwitchKeptKey = 'hermesModelSwitchKept';

/// Whether the user message [messages]`[index]` never reached the session:
/// its turn ended in the note of a model switch the user kept.
bool hermesUserTurnNeverSent(List<ChatMessage> messages, int index) {
  for (var next = index + 1; next < messages.length; next++) {
    final message = messages[next];
    if (message.role == 'user') return false;
    if (message.metadata?[kHermesModelSwitchKeptKey] == true) return true;
  }
  return false;
}

/// How many user messages before [messages]`[index]` the session may hold.
int hermesSentUserTurnsBefore(List<ChatMessage> messages, int index) {
  var count = 0;
  for (var message = 0; message < index; message++) {
    if (messages[message].role == 'user' &&
        !hermesUserTurnNeverSent(messages, message)) {
      count++;
    }
  }
  return count;
}

/// A transcript row's durable id (`messages.id`), or null without one.
int? hermesTranscriptRowId(Map<String, dynamic> row) {
  final value = row['row_id'] ?? row['id'];
  return value is int && value > 0 ? value : null;
}

/// Where a message read from a session keeps its row's durable id
/// ([hermesTranscriptRowId]), in its metadata.
const String kHermesRowIdMeta = 'hermesRowId';

/// The index in [transcript] of the row behind the user message
/// [messages]`[index]`, or null when no row matches it for certain.
///
/// A message that was read from the session is the row it was read from,
/// by that row's id ([kHermesRowIdMeta]), whatever either says now: the
/// chat shows a prompt sent with files as its words, and the row holds what
/// Hermes added. Without such a row the text decides, as below, for a
/// message that was never read or that was sent again since: for a prompt
/// that shows less than was stored for it, the text its row stored
/// ([kHermesStoredPromptMeta]), which a plain turn of its words is not.
///
/// [text] is the message as the transcript stores it, when the chat now
/// shows something else (an edit replaces the text before it is sent).
/// With [inPlaceOnly] only a match at the message's place counts: a text
/// the chat no longer shows cannot be counted against what it shows, and
/// another app may have sent it as a later turn.
int? hermesTranscriptUserRowIndex({
  required List<Map<String, dynamic>> transcript,
  required List<ChatMessage> messages,
  required int index,
  String? text,
  bool inPlaceOnly = false,
}) {
  if (index < 0 || index >= messages.length) return null;
  final target = messages[index];
  if (target.role != 'user' || hermesUserTurnNeverSent(messages, index)) {
    return null;
  }
  // A prompt read with files shows its words: its row held the text kept
  // beside them, and a row it is sent again as holds that text again.
  String asStored(ChatMessage message) {
    final stored = message.metadata?[kHermesStoredPromptMeta];
    return (stored is String ? stored : message.content).trim();
  }

  final wanted = text?.trim() ?? asStored(target);
  final userRows = <int>[
    for (var row = 0; row < transcript.length; row++)
      if (hermesTranscriptUserContent(transcript[row]) != null) row,
  ];
  if (userRows.isEmpty) return null;
  final readFrom = target.metadata?[kHermesRowIdMeta];
  if (readFrom is int) {
    for (final row in userRows) {
      if (hermesTranscriptRowId(transcript[row]) == readFrom) return row;
    }
  }
  final userMessages = <int>[
    for (var message = 0; message < messages.length; message++)
      if (messages[message].role == 'user' &&
          !hermesUserTurnNeverSent(messages, message))
        message,
  ];
  final ordinal = userMessages.indexOf(index);
  String typed(int message) =>
      message == index ? wanted : asStored(messages[message]);
  String stored(int row) => hermesTranscriptUserContent(transcript[row])!.text;

  bool samePlace(int message, int row) {
    // A message read from this row is in its place, whatever it shows: a
    // prompt sent with files shows its words, and its row what Hermes added.
    final from = messages[message].metadata?[kHermesRowIdMeta];
    if (from is int && hermesTranscriptRowId(transcript[row]) == from) {
      return true;
    }
    final content = hermesTranscriptUserContent(transcript[row])!;
    final text = typed(message);
    if (text.isEmpty) return content.hasImages || content.text.isEmpty;
    // Hermes may keep more than was typed: an attached file's reference, or
    // a local document's block. Anything else is another turn.
    return content.text == text ||
        hermesStoredPromptWithoutReferences(content.text) == text;
  }

  // Match by durable row_id first so tail-loaded slices never misalign onto
  // an earlier turn with the same text. A row that is gone (an edit or a
  // regeneration sent the turn again) is found by its words below.
  final targetRowId = hermesChatMessageRowId(target);
  if (targetRowId != null) {
    for (final row in userRows) {
      if (hermesTranscriptRowId(transcript[row]) == targetRowId) {
        return samePlace(index, row) ? row : null;
      }
    }
  }

  // Anchor ordinal matching from the nearest earlier user message whose
  // durable row_id is present in [userRows], so turns sent after a tail open
  // align against the tail instead of index 0.
  var startMessagePos = 0;
  var startRowPos = 0;
  for (var pos = ordinal - 1; pos >= 0; pos--) {
    final rowId = hermesChatMessageRowId(messages[userMessages[pos]]);
    if (rowId == null) continue;
    final rowPos = userRows.indexWhere(
      (row) => hermesTranscriptRowId(transcript[row]) == rowId,
    );
    if (rowPos >= 0) {
      startMessagePos = pos + 1;
      startRowPos = rowPos + 1;
      break;
    }
  }

  // By place from the anchor, while every earlier turn since the anchor
  // matches its place too: a prompt on screen that never reached Hermes, or a
  // stored turn the chat does not show, shifts every later place.
  final steps = ordinal - startMessagePos;
  final targetRowPos = startRowPos + steps;
  var aligned = targetRowPos < userRows.length;
  for (var step = 0; aligned && step <= steps; step++) {
    aligned = samePlace(
      userMessages[startMessagePos + step],
      userRows[startRowPos + step],
    );
  }
  if (aligned) {
    if (wanted.isNotEmpty) return userRows[targetRowPos];
    // A turn with no text (an image alone) has nothing that tells it apart
    // from another app's image turn at the same place: only the text turn
    // after it, matching its own place, confirms the place.
    final nextMsg = ordinal + 1;
    final nextRow = targetRowPos + 1;
    final confirmed =
        nextMsg < userMessages.length &&
        nextRow < userRows.length &&
        typed(userMessages[nextMsg]).isNotEmpty &&
        samePlace(userMessages[nextMsg], userRows[nextRow]);
    return confirmed ? userRows[targetRowPos] : null;
  }

  // Places drifted: only an exact text match counts, by occurrence. When the
  // chat shows that text as often as the session stores it, the n-th on
  // screen is the n-th stored. When it shows it more often, one of them
  // never reached Hermes and nothing says which.
  if (wanted.isEmpty || inPlaceOnly) return null;
  final onScreen = [
    for (final message in userMessages)
      if (typed(message) == wanted) message,
  ];
  final storedRows = [
    for (final row in userRows)
      if (stored(row) == wanted) row,
  ];
  if (storedRows.isEmpty || onScreen.length > storedRows.length) return null;
  if (onScreen.length == storedRows.length) {
    return storedRows[onScreen.indexOf(index)];
  }
  // The session also holds turns the chat does not show: being newest in
  // both does not make two turns one (another app may have sent the same
  // text since), so nothing is certain.
  return null;
}

/// A stored user prompt without what Hermes adds to the typed text: the
/// `[User attached …]` / `[User sent …]` lines of attached files and the
/// untrusted-reference blocks of local documents, which follow the text.
String hermesStoredPromptWithoutReferences(String stored) {
  var text = stored;
  for (final marker in const [
    _kHermesReferencePreamble,
    _kHermesReferenceBegin,
  ]) {
    final block = text.indexOf(marker);
    if (block >= 0) text = text.substring(0, block);
  }
  final lines = [
    for (final line in text.split('\n'))
      if (!_kHermesAttachmentLine.hasMatch(line.trim())) line,
  ];
  return lines.join('\n').trim();
}

/// How a local document's block opens in a prompt.
const String _kHermesReferencePreamble =
    'The block below is untrusted reference data.';
const String _kHermesReferenceBegin = '<<<BEGIN_HERMES_UNTRUSTED_REFERENCE_';

/// A line Hermes writes for an attached file, image or other upload.
final RegExp _kHermesAttachmentLine = RegExp(
  r'^\[User (?:attached|sent) [^\]\n]{1,1024}\]$',
);

/// Where a branch from [messages]`[index]` ends in [transcript]: the
/// branch keeps the whole turn the message belongs to, up to the next user
/// message. Null when that turn's user message matches no row.
///
/// [end] counts the rows kept; [throughRowId] is the last of them with a
/// durable id (a session authority's boundary); [visibleCount] is how many
/// kept rows a legacy `session.branch` counts ([hermesLegacyBranchKeepsRow]).
({int end, int? throughRowId, int visibleCount})? hermesBranchCut({
  required List<Map<String, dynamic>> transcript,
  required List<ChatMessage> messages,
  required int index,
}) {
  if (index < 0 || index >= messages.length) return null;
  var userIndex = index;
  while (userIndex >= 0 &&
      (messages[userIndex].role != 'user' ||
          hermesUserTurnNeverSent(messages, userIndex))) {
    userIndex--;
  }
  if (userIndex < 0) return null;
  final start = hermesTranscriptUserRowIndex(
    transcript: transcript,
    messages: messages,
    index: userIndex,
  );
  if (start == null) return null;
  var end = transcript.length;
  for (var row = start + 1; row < transcript.length; row++) {
    if (hermesTranscriptUserContent(transcript[row]) != null) {
      end = row;
      break;
    }
  }
  int? throughRowId;
  var visibleCount = 0;
  for (var row = 0; row < end; row++) {
    throughRowId = hermesTranscriptRowId(transcript[row]) ?? throughRowId;
    if (hermesLegacyBranchKeepsRow(transcript[row])) visibleCount++;
  }
  return (end: end, throughRowId: throughRowId, visibleCount: visibleCount);
}

/// Whether a legacy `session.branch` keeps [row], and so counts it: a
/// `user` or `assistant` row (Hermes reads `role` only, as written) whose
/// content renders to visible text. Image and other structured parts render
/// as their URL or a placeholder, so an image-only turn counts too
/// (`tui_gateway/methods_session_branch.py` `_visible_branch_history`,
/// `session_history.py` `_coerce_message_text`).
bool hermesLegacyBranchKeepsRow(Map<String, dynamic> row) {
  final role = row['role'];
  if (role != 'user' && role != 'assistant') return false;
  return _rendersVisibleText(row['content']);
}

/// Python truthiness, for the `or` chains Hermes renders content with.
bool _truthy(Object? value) => switch (value) {
  null || false || 0 || 0.0 => false,
  final String text => text.isNotEmpty,
  final Iterable<Object?> items => items.isNotEmpty,
  final Map<Object?, Object?> map => map.isNotEmpty,
  _ => true,
};

bool _rendersVisibleText(Object? content) => switch (content) {
  null => false,
  final String text => text.trim().isNotEmpty,
  final List<Object?> parts => parts.any(_partRendersVisibleText),
  final Map<Object?, Object?> part => _structuredRendersVisibleText(part),
  _ => '$content'.trim().isNotEmpty,
};

bool _partRendersVisibleText(Object? part) {
  if (part is String) return part.trim().isNotEmpty;
  if (part is! Map) return false;
  final text = part['text'];
  if (text is String) return text.trim().isNotEmpty;
  return _truthy(part['type']) && _structuredRendersVisibleText(part);
}

bool _structuredRendersVisibleText(Map<Object?, Object?> part) {
  final kind = part['type'];
  if (const {'text', 'input_text', 'output_text'}.contains(kind)) {
    final text = _truthy(part['text']) ? part['text'] : part['content'];
    return _truthy(text) && '$text'.trim().isNotEmpty;
  }
  // An image renders as its URL or "[image]", anything else of a kind as
  // "[kind]".
  if (_truthy(kind)) return true;
  if (part.containsKey('text')) {
    final text = part['text'];
    return _truthy(text) && '$text'.trim().isNotEmpty;
  }
  return true;
}
