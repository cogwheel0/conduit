import 'dart:math';

import 'package:conduit_core/features/hermes/providers/hermes_is_here.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart'
    show hermesConnectionIdentity;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show hermesSignedOut;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'hermes_transcripts.dart';

/// The sign-in at Hermes has ended ([hermesSignedOut]): only signing in again
/// helps.
const RpcError hermesSignedOutRefusal = RpcError(
  code: ConduitErrorCodes.unauthorized,
  args: <String, String>{'reason': 'signedOut'},
);

/// Names the Hermes connection in use, for requests and answers bound to
/// it (`HermesChanged.connection`).
///
/// The name changes whenever the core's Hermes service does (another
/// address, other credentials, Hermes turned off), and carries this
/// daemon run's own prefix, so a name never comes back after a restart.
/// A window sends the name it opened something under; [require] refuses it
/// once the connection changed, so nothing asked of one connection is done
/// on the next.
final class HermesConnectionKey {
  HermesConnectionKey(this._container) {
    _last = _container.read(hermesApiServiceProvider);
    _watch = _container.listen<Object?>(hermesApiServiceProvider, (_, _) {
      _sync();
    });
    _savedWatch = _container.listen<Object?>(hermesConnectionsProvider, (_, _) {
      transcripts.connectionsSaved();
    });
  }

  final ProviderContainer _container;
  late final ProviderSubscription<Object?> _watch;
  late final ProviderSubscription<Object?> _savedWatch;
  Object? _last;
  int _number = 1;

  static final String _run = () {
    final random = Random.secure();
    return List<String>.generate(
      4,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }();

  /// The connection in use now.
  String get current {
    _sync();
    return '$_run:$_number';
  }

  /// Read as it is now, not as the last listener heard it: a change the
  /// provider has not announced yet is still a change.
  void _sync() {
    final service = _container.read(hermesApiServiceProvider);
    if (identical(service, _last)) return;
    _last = service;
    _number++;
  }

  /// The gateway in use, whatever client reaches it: a client rebuilt for
  /// the same saved connection (other credentials, a certificate) is the
  /// same gateway. What is kept for a gateway across a wait (a chat a
  /// restore left stale) is keyed by this, so a rebuilt client never
  /// strands it; another gateway is still another.
  String get gateway =>
      hermesConnectionIdentity(_container.read(hermesConfigProvider));

  /// The gateways seen in this run, for [row].
  static final List<String> _gateways = <String>[];

  /// Names [gateway] to a window, for the rows read from it and the changes
  /// asked on them. Not [current]: that is another after each client built
  /// for the same connection (its secrets read after a start, its tokens
  /// renewed elsewhere), and a row on screen would be refused for good. The
  /// same again when its gateway is used again; never its address.
  String get row {
    final gateway = this.gateway;
    var at = _gateways.indexOf(gateway);
    if (at < 0) {
      at = _gateways.length;
      _gateways.add(gateway);
    }
    return '$_run:row:$at';
  }

  /// Refuses a change to a row of [asked] ([row]) once another gateway is in
  /// use, which can have a session of the same id.
  void requireRow(String? asked) {
    if (asked == null) return;
    final now = row;
    if (asked == now) return;
    DebugLogger.warning(
      'row-of-another-gateway',
      scope: 'hermes/sessions',
      data: {'asked': asked, 'now': now},
    );
    throw stale(asked, now);
  }

  /// What a chat of the connection in use carries, for the core to tell whose
  /// it is once another is (`kHermesConnectionIdentityMetadataKey`).
  String? get identity {
    final id = _container.read(hermesConfigProvider).connectionId;
    for (final saved
        in _container.read(hermesConfigProvider.notifier).connections) {
      if (saved.id == id) {
        return HermesConfigController.connectionIdentityFor(saved);
      }
    }
    return null;
  }

  /// Whether [identity], as a chat carries it, is the connection in use's, or
  /// was before its credentials changed.
  bool isInUse(String identity) {
    if (identity == this.identity) return true;
    final config = _container.read(hermesConfigProvider.notifier);
    final owner = config.sessionOwners.ownerOf(identity, config.connections);
    return owner != null &&
        owner.id == _container.read(hermesConfigProvider).connectionId;
  }

  /// The name of the saved connection with [identity], null for the one in
  /// use; null when it is not saved any more.
  String? nameOf(String? identity) {
    final config = _container.read(hermesConfigProvider.notifier);
    if (identity != null) {
      return config.sessionOwners.ownerOf(identity, config.connections)?.name;
    }
    final id = _container.read(hermesConfigProvider).connectionId;
    for (final saved in config.connections) {
      if (saved.id == id) return saved.name;
    }
    return null;
  }

  /// Whether the Hermes of the saved connection with [identity] runs on this
  /// computer; of one that isn't saved any more it isn't known.
  bool isHere(String identity) {
    final config = _container.read(hermesConfigProvider.notifier);
    final owner = config.sessionOwners.ownerOf(identity, config.connections);
    return owner != null &&
        hermesIsHere(owner.baseUrl, onComputer: runsOnComputer);
  }

  /// What is kept here of the sessions' transcripts, by connection.
  late final transcripts = HermesTranscripts(this);

  /// The identity of the connection [sessionId] is on, where that isn't the one in
  /// use, also once nothing of its transcript is kept.
  String? elsewhere(String sessionId) {
    final owner = transcripts.ownerOf(sessionId);
    return owner == null || _isListed(sessionId) ? null : owner;
  }

  /// Whether [sessionId] is another connection's than the one in use, by what
  /// is kept of it and the list of the one in use, as far as that is read:
  /// nothing typed or named in its chat goes to this one.
  bool isElsewhere(String sessionId) =>
      transcripts.elsewhere(sessionId) != null && !_isListed(sessionId);

  bool _isListed(String sessionId) {
    final listed = _container.read(hermesSessionsProvider);
    return !listed.isLoading &&
        (listed.value?.any((session) => session.id == sessionId) ?? false);
  }

  /// Refuses what would name [sessionId] to a connection it isn't on.
  void requireSession(String sessionId) {
    if (isElsewhere(sessionId)) throw otherGateway();
  }

  /// Refuses work kept for another gateway than the one in use; names
  /// neither, as a gateway's identity holds its address.
  static RpcError otherGateway() => const RpcError(
    code: ConduitErrorCodes.sessionExpired,
    debugMessage: 'another Hermes connection is in use',
  );

  /// Refuses [asked] when it names a connection other than the one in use.
  /// A request without one (an older window) is not checked.
  void require(String? asked) {
    if (asked == null) return;
    final now = current;
    if (asked != now) throw stale(asked, now);
  }

  /// Refuses work begun under [began] once the connection is another one:
  /// called after each wait, before anything is changed or kept.
  void stillCurrent(String began) {
    final now = current;
    if (began != now) throw stale(began, now);
  }

  static RpcError stale(String asked, String now) => RpcError(
    code: ConduitErrorCodes.sessionExpired,
    args: <String, String>{'connection': asked},
    debugMessage:
        'the Hermes connection changed (asked under $asked, now $now)',
  );

  void dispose() {
    _watch.close();
    _savedWatch.close();
  }
}
