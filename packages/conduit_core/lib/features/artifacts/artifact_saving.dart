/// What an open artifact's page saves, as Open WebUI's web client does it
/// (`ArtifactFrame.svelte`), but asked for first: the server keeps one state
/// for everybody who can open the artifact, and a model wrote the page.
library;

import 'dart:async';
import 'dart:convert';

import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../l10n/core_strings.dart';
import '../../l10n/core_strings_locale.dart' show coreStringsProvider;
import '../../providers/app_providers.dart';
import '../../services/api_service.dart';
import 'artifact_page.dart';
import 'made_artifact.dart';

/// The longest message of a page that is read. The server has no limit.
const int kArtifactSaveMaxLength = 1024 * 1024;

/// How many of a page's saves wait for the one before them.
const int kArtifactSavesWaiting = 100;

/// Asks the user whether the page of the artifact named [title], which can be
/// empty, may save for everybody who can open it.
typedef ConfirmArtifactSaving = Future<bool> Function(String title);

/// Makes the [ArtifactSaving] of a page that was just opened, for the account
/// it was opened for.
final artifactSavingProvider =
    Provider<ArtifactSaving Function(ArtifactPage, ConfirmArtifactSaving)>(
      (ref) => (page, confirm) {
        final account = ref.read(apiServiceProvider)?.serverConfig.id;
        final session = ref.read(openWebUiAuthSessionEpochProvider);
        return ArtifactSaving(
          page: page,
          api: () {
            final api = ref.read(apiServiceProvider);
            return api?.serverConfig.id == account &&
                    identical(
                      session,
                      ref.read(openWebUiAuthSessionEpochProvider),
                    )
                ? api
                : null;
          },
          confirm: confirm,
          strings: () => ref.read(coreStringsProvider),
        );
      },
    );

/// The saves of one open page: in the order it asked, one after the other, so
/// that its last value stays. One that fails is not tried again: the page is
/// told, and gets what is saved.
///
/// The user is asked at the first, once it is known that the account may write.
/// Their answer, a no as well, holds until the page closes.
final class ArtifactSaving {
  ArtifactSaving({
    required ArtifactPage page,
    required this._api,
    required this._confirm,
    required this._strings,
  }) : _id = page.id,
       _state = page.state;

  final String _id;
  /// The account's client in use, which is another once the server is reached
  /// at another of its addresses; null once the account is gone.
  final ApiService? Function() _api;
  final ConfirmArtifactSaving _confirm;
  final CoreStrings Function() _strings;

  /// Names this page to the server, which tells the other open ones.
  final String _client = const Uuid().v4();

  /// What the server has, as far as is known here.
  Map<String, dynamic> _state;

  /// How often the page was put back to [_state].
  int _reverts = 0;

  Future<void> _last = Future.value();
  int _waiting = 0;
  bool? _allowed;
  bool _mayWrite = true;
  final _closed = Completer<void>();

  /// Takes one message of the host page's (`ArtifactBridge.toHost`), and gives
  /// those to hand to it in turn (`ArtifactBridge.deliverName`). Never fails.
  Future<List<String>> receive(String payload) async {
    final (:id, :key, :value) =
        _read(payload) ?? (id: null, key: '', value: null);
    if (id == null || _closed.isCompleted) return const [];
    final reverts = _reverts;
    if (payload.length > kArtifactSaveMaxLength ||
        _waiting >= kArtifactSavesWaiting) {
      return _refused(id, _strings().artifactSaveFailed);
    }
    _waiting++;
    final saved = _last.then((_) => _save(id, key, value, reverts));
    _last = saved.then<void>((_) {}, onError: (_) {});
    try {
      return await saved;
    } finally {
      _waiting--;
    }
  }

  /// The page is gone: what it still wanted to save is not sent.
  void close() {
    if (!_closed.isCompleted) _closed.complete();
  }

  Future<List<String>> _save(
    Object id,
    String key,
    Object? value,
    int reverts,
  ) async {
    if (_closed.isCompleted) return const [];
    var api = _api();
    final strings = _strings();
    if (api == null) {
      return _refused(id, strings.artifactSaveFailed);
    }
    try {
      if (_mayWrite && _allowed == null) {
        final artifact = await api.getArtifactAccess(_id);
        _mayWrite = artifact.mayWrite;
        if (_closed.isCompleted) return const [];
        if (_mayWrite && _api() != null) {
          _allowed = await Future.any([
            _confirm(artifact.title),
            _closed.future.then((_) => false),
          ]);
        }
      }
      if (_closed.isCompleted) return const [];
      api = _api();
      if (api == null) return _refused(id, strings.artifactSaveFailed);
      if (!_mayWrite) return _refused(id, strings.artifactSaveNotAllowed);
      if (_allowed != true) return _refused(id, strings.artifactSaveDeclined);
      await api.saveArtifactState(_id, key, value, client: _client);
      _state = {..._state, key: value}
        ..removeWhere((_, value) => value == null);
      return [
        // Put back since it asked, the page no longer shows what is saved now.
        if (reverts != _reverts)
          jsonEncode({
            'type': 'change',
            'changes': {key: value},
          }),
        jsonEncode({'type': 'result', 'id': id, 'value': null}),
        jsonEncode({'type': 'saving', 'note': ''}),
      ];
    } on ArtifactRefusedException catch (refused) {
      final api = _api();
      if (api != null &&
          const {
            ArtifactRefusal.notAllowed,
            ArtifactRefusal.failed,
          }.contains(refused.reason)) {
        try {
          _state = await api.getArtifactState(_id);
        } on ArtifactRefusedException {
          // What is known stays.
        }
      }
      return _refused(id, switch (refused.reason) {
        ArtifactRefusal.offline => strings.artifactSaveOffline,
        ArtifactRefusal.notAllowed => strings.artifactSaveNotAllowed,
        ArtifactRefusal.gone => strings.artifactGone,
        _ => strings.artifactSaveFailed,
      });
    }
  }

  /// The page shows a value before it is saved, so it gets back what is.
  List<String> _refused(Object id, String words) {
    if (_closed.isCompleted) return const [];
    _reverts++;
    return [
      jsonEncode({'type': 'state', 'state': _state}),
      jsonEncode({'type': 'result', 'id': id, 'error': words}),
      jsonEncode({'type': 'saving', 'note': words}),
    ];
  }

  static ({Object id, String key, Object? value})? _read(String payload) {
    try {
      final message = jsonDecode(payload);
      return switch (message) {
        {'type': 'set', 'id': final num id, 'key': final String key} => (
          id: id,
          key: key,
          value: message['value'],
        ),
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }
}
