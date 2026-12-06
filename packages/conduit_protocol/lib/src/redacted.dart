/// Marks a protocol DTO whose fields hold other people's details or
/// secrets: its Dart `toString` is written by hand, and the generated Rust
/// `Debug` and Swift descriptions print the type's name and nothing else.
const redactedOutsideDart = RedactedOutsideDart._();

/// See [redactedOutsideDart].
final class RedactedOutsideDart {
  const RedactedOutsideDart._();
}
