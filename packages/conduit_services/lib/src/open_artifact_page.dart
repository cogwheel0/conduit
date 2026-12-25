import 'dart:async';

import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/artifacts/artifact_saving.dart';
import 'package:conduit_core/network/external_link.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

/// An artifact's page open in a window: its saves, over a wire where only the
/// window asks. The reply to the message that needs the user's word carries the
/// question, and the reply to the answer what became of that message.
///
/// Without [saving] it only leads somewhere: the page has no way to save, and
/// what claims to be from it is not taken.
final class OpenArtifactPage {
  OpenArtifactPage(
    this._page,
    ArtifactSaving Function(ArtifactPage, ConfirmArtifactSaving)? saving,
  ) {
    _saving = saving?.call(_page, _ask);
  }

  final ArtifactPage _page;

  late final ArtifactSaving? _saving;

  /// The replies not given yet, the oldest message first.
  final List<Completer<ArtifactPageAnswer>> _open = [];
  final _allowed = Completer<bool>();
  bool _asking = false;

  /// What became of the message whose reply was the question.
  final _asked = Completer<ArtifactPageAnswer>();

  Future<ArtifactPageAnswer> message(String payload) async {
    final saving = _saving;
    if (saving == null) return const ArtifactPageAnswer();
    final reply = Completer<ArtifactPageAnswer>();
    _open.add(reply);
    unawaited(
      saving.receive(payload).then((deliver) {
        final answer = ArtifactPageAnswer(deliver: deliver);
        if (_open.remove(reply)) {
          reply.complete(answer);
        } else if (!_asked.isCompleted) {
          _asked.complete(answer);
        }
      }),
    );
    return reply.future;
  }

  Future<bool> _ask(String title) {
    // Saves go one after the other, so the oldest is the one that asks.
    _asking = true;
    _open.removeAt(0).complete(ArtifactPageAnswer(ask: title));
    return _allowed.future;
  }

  Future<ArtifactPageAnswer> answered(bool allow) async {
    if (!_asking || _allowed.isCompleted) return const ArtifactPageAnswer();
    _allowed.complete(allow);
    return _asked.future;
  }

  ArtifactPageAnswer link(String address) {
    final link = parseAllowedExternalLink(address);
    return ArtifactPageAnswer(
      link: link == null ? null : '${_page.linkToOpen(link)}',
    );
  }

  /// What waits is told now, not once a server has answered.
  void close() {
    const gone = ArtifactPageAnswer(closed: true);
    _saving?.close();
    if (!_allowed.isCompleted) _allowed.complete(false);
    if (!_asked.isCompleted) _asked.complete(gone);
    for (final reply in _open) {
      reply.complete(gone);
    }
    _open.clear();
  }
}
