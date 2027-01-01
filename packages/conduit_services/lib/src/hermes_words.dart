import 'dart:async';

import 'package:conduit_core/features/chat/composer/sent_messages.dart'
    show SentMessage;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesConfigProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'hermes_connection.dart';

/// The Hermes connection in use as something goes out to it. A change of it cuts what is
/// on its way, which fails then like any other cut, sooner than the change is done.
final class HermesConnectionThen {
  HermesConnectionThen(this._container, this._connection)
    : _name = _connection.current,
      _admission = _container
          .read(hermesConfigProvider.notifier)
          .captureSessionActionAdmission();

  final ProviderContainer _container;
  final HermesConnectionKey _connection;
  final String _name;
  final int? _admission;

  /// Whether that connection is left, or being left.
  bool get isLeft {
    final admission = _admission;
    return admission == null ||
        !_container
            .read(hermesConfigProvider.notifier)
            .sessionActionAdmissionIsCurrent(admission) ||
        _connection.current != _name;
  }

  /// Says to the window that the words are not its to give back.
  RpcError get refusal =>
      HermesConnectionKey.stale(_name, _connection.current);
}

/// Words kept as they went out of a chat's draft, where they stood in it.
typedef KeptWords = ({SentMessage sent, bool fromDraft});

/// Runs [send], which asks the Hermes of a chat something with words of the user's that
/// [keeping] keeps (`DraftsService.keepWords`). Not [took], they are the window's to give
/// back, unless the connection was left meanwhile: then they go into the stored draft of
/// their chat, which a sign-out has deleted with its words, and this fails with
/// [HermesConnectionThen.refusal].
Future<T> sendHermesWords<T>(
  HermesConnectionThen asked,
  Future<KeptWords?>? keeping,
  Future<T> Function() send, {
  required bool Function(T result) took,
}) async {
  Future<void> notTaken() async {
    final kept = await keeping;
    if (kept == null) return;
    final (:sent, :fromDraft) = kept;
    final isLeft = asked.isLeft;
    fromDraft || isLeft ? await sent.putBack() : sent.refused();
    if (isLeft) throw asked.refusal;
  }

  final T result;
  try {
    result = await send();
  } on Object {
    await notTaken();
    rethrow;
  }
  took(result) ? (await keeping)?.sent.safe().ignore() : await notTaken();
  return result;
}
