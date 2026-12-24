/// A server's answer to the request for its models that holds none that can
/// be read, such as a sign-in proxy's page. It is an answer: asking again at
/// once brings the same one, so it is not retried.
final class ModelListUnreadable extends FormatException {
  const ModelListUnreadable(super.message);
}
