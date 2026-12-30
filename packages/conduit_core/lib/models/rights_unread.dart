/// What the account may do could not be read, and was never known: no refusal,
/// and nothing that the server said of what was asked for.
final class RightsUnread implements Exception {
  const RightsUnread(this.cause);

  /// What ended the read; null while there is no answer yet.
  final Object? cause;

  @override
  String toString() => 'RightsUnread(${cause.runtimeType})';
}
