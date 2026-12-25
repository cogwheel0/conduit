/// What an open artifact's page saves, as Open WebUI's web client does it
/// (`ArtifactFrame.svelte`), but asked for first: the server keeps one state
/// for everybody who can open the artifact, and a model wrote the page.
library;

import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart' show DeepCollectionEquality;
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
/// told, and gets what is saved. One with no answer may be saved all the same:
/// the server is asked once, and where it can't say, the page keeps its value
/// and the user is told that it isn't known.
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

  /// What the server had when it last said.
  Map<String, dynamic> _state;

  /// The page's own values that it isn't known to have or not, by key.
  final Map<String, Object?> _unsure = {};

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
    // In its turn too: what an earlier save brings would undo it otherwise.
    final taken =
        payload.length <= kArtifactSaveMaxLength &&
        _waiting < kArtifactSavesWaiting;
    _waiting++;
    final saved = _last.then(
      (_) async => taken
          ? await _save(id, key, value, reverts)
          : _refused(id, _strings().artifactSaveFailed),
    );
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
    var sent = false;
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
      sent = true;
      await api.saveArtifactState(_id, key, value, client: _client);
      _unsure.remove(key);
      _state = {..._state, key: value}
        ..removeWhere((_, value) => value == null);
      final settled = _unsure.isEmpty ? null : await _readState();
      return _saved(id, key, value, reverts, settled);
    } on ArtifactRefusedException catch (refused) {
      final mayBeSaved =
          sent &&
          const {
            ArtifactRefusal.offline,
            ArtifactRefusal.failed,
          }.contains(refused.reason);
      final settled = mayBeSaved || refused.reason == ArtifactRefusal.notAllowed
          ? await _readState()
          : null;
      if (_closed.isCompleted) return const [];
      if (mayBeSaved && settled == null) {
        return _notKnown(id, key, value, reverts);
      }
      if (mayBeSaved &&
          const DeepCollectionEquality().equals(_state[key], value)) {
        return _saved(id, key, value, reverts, settled);
      }
      return _refused(id, switch (refused.reason) {
        ArtifactRefusal.offline when !sent => strings.artifactSaveOffline,
        ArtifactRefusal.notAllowed => strings.artifactSaveNotAllowed,
        ArtifactRefusal.gone => strings.artifactGone,
        _ => strings.artifactSaveFailed,
      });
    }
  }

  /// Reads what the server has: what that settles, by key, or null where it
  /// can't say.
  Future<Map<String, Object?>?> _readState() async {
    try {
      final state = await _api()?.getArtifactState(_id);
      if (state == null) return null;
      _state = state;
      final settled = {for (final key in _unsure.keys) key: state[key]};
      _unsure.clear();
      return settled;
    } on ArtifactRefusedException {
      return null;
    }
  }

  /// [key] is saved. The page hears [settled] too, and [value] where it was put
  /// back since it asked and no longer shows it.
  List<String> _saved(
    Object id,
    String key,
    Object? value,
    int reverts,
    Map<String, Object?>? settled,
  ) {
    if (_closed.isCompleted) return const [];
    final changes = {...?settled, if (reverts != _reverts) key: value};
    // What waits may be under one of these keys, and is shown again then.
    if (settled?.isNotEmpty ?? false) _reverts++;
    return [
      if (changes.isNotEmpty)
        jsonEncode({'type': 'change', 'changes': changes}),
      jsonEncode({'type': 'result', 'id': id, 'value': null}),
      jsonEncode({
        'type': 'saving',
        'note': _unsure.isEmpty ? '' : _strings().artifactSaveUnknown,
      }),
    ];
  }

  /// The page keeps [value], and hears that it may not be saved.
  List<String> _notKnown(Object id, String key, Object? value, int reverts) {
    _unsure[key] = value;
    final words = _strings().artifactSaveUnknown;
    return [
      if (reverts != _reverts)
        jsonEncode({
          'type': 'change',
          'changes': {key: value},
        }),
      jsonEncode({'type': 'result', 'id': id, 'error': words, 'kept': true}),
      jsonEncode({'type': 'saving', 'note': words}),
    ];
  }

  /// The page shows a value before it is saved, so it gets back what is, with
  /// its own values where that isn't known.
  List<String> _refused(Object id, String words) {
    if (_closed.isCompleted) return const [];
    _reverts++;
    return [
      jsonEncode({
        'type': 'state',
        'state': {..._state, ..._unsure}
          ..removeWhere((_, value) => value == null),
      }),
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
