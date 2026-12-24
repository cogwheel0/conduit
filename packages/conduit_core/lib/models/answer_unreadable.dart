/// A server's answer that holds nothing of what was asked for, such as a
/// sign-in proxy's page. It is an answer: asking again at once brings the
/// same one, so it is not retried.
final class AnswerUnreadable extends FormatException {
  const AnswerUnreadable(super.message);
}
