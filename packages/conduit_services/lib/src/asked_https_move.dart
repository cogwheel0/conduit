import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:uuid/uuid.dart';

/// The daemon's own Open WebUI answers, which arrive through the active
/// account's address: whether one is being written, and stopping them once
/// the user has agreed to change that address anyway.
abstract interface class AddressReplies {
  bool get addressAnswering;

  /// Those answers, and the app's own in a chat shown here, each by its run:
  /// the same from its send to its end, and another one when it is continued.
  Set<Object> get addressAnswers;
  Future<void> stopAddressAnswers();
}

/// The replies that ran as the user was asked about stopping them: a yes counts
/// for those, and for none that began since or belongs to another account.
final class AskedReplies {
  Set<Object>? _running;

  void ask(Set<Object> running) => _running = running;

  bool cover(Set<Object> running) => _running?.containsAll(running) ?? false;
}

/// A move to https the user is asked about: from where, and to where.
final class AskedHttpsMove {
  AskedHttpsMove(this.move, this.to);

  final HttpsMove move;
  final String to;
  final String id = const Uuid().v4();
  final DateTime at = DateTime.now();

  /// The questions asked for it: a yes to another one says nothing.
  final asked = <ServerAddressConfirmation>{};
  final replies = AskedReplies();

  bool isFor(HttpsMove other, String there) =>
      there == to &&
      switch ((move.from, other.from)) {
        (final from?, final now?) => from.sameAs(now),
        _ => false,
      };
}
