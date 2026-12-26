import 'package:conduit_core/auth/https_address_offer.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:uuid/uuid.dart';

/// A move to https the user is asked about: from where, and to where.
final class AskedHttpsMove {
  AskedHttpsMove(this.move, this.to);

  final HttpsMove move;
  final String to;
  final String id = const Uuid().v4();
  final DateTime at = DateTime.now();

  /// The questions asked for it: a yes to another one says nothing.
  final asked = <ServerAddressConfirmation>{};

  bool isFor(HttpsMove other, String there) =>
      there == to &&
      switch ((move.from, other.from)) {
        (final from?, final now?) => from.sameAs(now),
        _ => false,
      };
}
