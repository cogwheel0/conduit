/// Decodes a JSON object into a DTO: a `fromJson` factory.
typedef JsonObjectDecoder<T> = T Function(Map<String, dynamic> json);

/// What one RPC method takes and answers with.
///
/// [P] and [R] are the DTOs; `void` means the method takes no params (any
/// `params` it is sent are ignored) or answers with nothing. The daemon
/// registers its handlers from these, and `tool/generate_rust.dart` reads
/// them to type the Rust client, so the two cannot disagree about a method.
final class ConduitMethodSpec<P, R> {
  const ConduitMethodSpec(this.name, {this.params, this.result});

  /// One of [ConduitMethods].
  final String name;

  /// Decodes the params; null when the method takes none.
  final JsonObjectDecoder<P>? params;

  /// Decodes the result; null when the method answers with nothing.
  final JsonObjectDecoder<R>? result;

  /// The params DTO's name, or null for none.
  String? get paramsType => params == null ? null : '$P';

  /// The result DTO's name, or null for none.
  String? get resultType => result == null ? null : '$R';

  @override
  String toString() =>
      'ConduitMethodSpec($name, ${paramsType ?? 'none'} -> '
      '${resultType ?? 'none'})';
}

/// What one event carries.
///
/// [T] is the payload DTO; `void` means the event has no payload (it is
/// sent as `{}`), and the window refetches whatever it names.
final class ConduitEventSpec<T> {
  const ConduitEventSpec(this.name, {this.payload, required this.scoped});

  /// One of [ConduitEvents].
  final String name;

  /// Decodes the payload; null when the event has none.
  final JsonObjectDecoder<T>? payload;

  /// Whether the event is published with an [EventEnvelope.scope]: such an
  /// event reaches only the windows subscribed to that scope. An unscoped
  /// one reaches every window whose event filter lets it through.
  final bool scoped;

  /// The payload DTO's name, or null for none.
  String? get payloadType => payload == null ? null : '$T';

  @override
  String toString() =>
      'ConduitEventSpec($name, ${payloadType ?? 'none'}, '
      '${scoped ? 'scoped' : 'unscoped'})';
}
