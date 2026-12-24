import 'package:conduit_core/models/answer_failure.dart';

/// What one of the fixed sentences Apple's models end a run with means for
/// the answer, in the words of `ios/Runner/PccBridge.swift` and of the Mac's
/// `appleFailureMessage`. The bridge sends a sentence, not a reason, so it is
/// matched whole.
///
/// Null for any other: why the model cannot be used here (Apple Intelligence
/// is off, say) and what a request may hold are said as they are.
AnswerErrorCode? appleAnswerErrorCode(String message) {
  for (final (sentence, code) in _sentences) {
    if (sentence.hasMatch(message)) return code;
  }
  return null;
}

const String _name = 'Apple (?:On-Device|Private Cloud Compute)';

final List<(RegExp, AnswerErrorCode)> _sentences = [
  for (final (sentence, code) in const [
    (
      r'This conversation exceeds the NAME context limit\.',
      AnswerErrorCode.chatTooLong,
    ),
    (
      r'NAME (blocked this request for safety reasons|declined this request)\.',
      AnswerErrorCode.declined,
    ),
    (
      r'NAME is (busy|receiving too many requests)\. Retry shortly\.',
      AnswerErrorCode.tooManyRequests,
    ),
    (
      r'The NAME daily usage limit has been reached\.',
      AnswerErrorCode.dailyLimit,
    ),
    (r'NAME timed out\.', AnswerErrorCode.timedOut),
    (
      r'NAME could not be reached\. Check your connection and retry\.',
      AnswerErrorCode.unreachable,
    ),
    (r'NAME is offline and the on-device .*', AnswerErrorCode.unreachable),
    (r'NAME cannot process this request\.', AnswerErrorCode.refused),
    (
      r'NAME returned an invalid response( stream)?\.',
      AnswerErrorCode.unreadable,
    ),
    (
      r'NAME (is temporarily unavailable|request failed|could not start the request)\.',
      AnswerErrorCode.serverProblem,
    ),
  ])
    (RegExp('^${sentence.replaceFirst('NAME', _name)}\$'), code),
];
