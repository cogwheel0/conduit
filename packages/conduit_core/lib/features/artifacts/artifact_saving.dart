/// What an open artifact's page saves, as Open WebUI's web client does it
/// (`ArtifactFrame.svelte`), but asked for first: the server keeps one state
/// for everybody who can open the artifact, and a model wrote the page.
library;

import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart'
    show DeepCollectionEquality, IterableIntegerExtension;
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../l10n/core_strings.dart';
import '../../l10n/core_strings_locale.dart' show coreStringsProvider;
import '../../providers/app_providers.dart';
import '../../services/api_service.dart';
import 'artifact_page.dart';
import 'made_artifact.dart';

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

  /// The page's own values that it isn't known to have or not, by key, with the
  /// length each came in.
  final Map<String, ({Object? value, int length})> _unsure = {};

  /// Why the server last couldn't say what it has.
  ArtifactRefusal? _unreadable;

  Future<void> _last = Future.value();
  int _waiting = 0;

  /// The last message was too much, and that was said.
  bool _full = false;
  bool? _allowed;
  bool _mayWrite = true;

  /// The save whose turn it is went to the server, which may have it.
  bool _sent = false;
  final _closed = Completer<void>();

  /// Takes one message of the host page's (`ArtifactBridge.toHost`), and gives
  /// those to hand to it in turn (`ArtifactBridge.deliverName`). Never fails.
  Future<List<String>> receive(String payload) async {
    if (_closed.isCompleted) return const [];
    if (payload == kArtifactPageEnded) return _ended();
    // The host page sends no such message. So it isn't read, and not kept.
    if (_waiting >= kArtifactSavesWaiting ||
        payload.length > kArtifactSaveMaxLength) {
      if (_full) return const [];
      _full = true;
      return [
        jsonEncode({'type': 'saving', 'note': _strings().artifactSaveFailed}),
      ];
    }
    final (:id, :key, :value) =
        _read(payload) ?? (id: null, key: '', value: null);
    if (id == null) return const [];
    _full = false;
    _waiting++;
    final saved = _last.then(
      (_) => _saveInTurn(id, key, value, payload.length),
    );
    _last = saved.then<void>((_) {}, onError: (_) {});
    try {
      return await saved;
    } finally {
      _waiting--;
    }
  }

  /// The page is gone: what it still wanted to save is not sent. Gives what to
  /// say of that, where it is not the user who closed the page.
  String? close() {
    if (_closed.isCompleted) return null;
    _closed.complete();
    if (_waiting == 0) return null;
    // One may be there: this one, or an earlier one the server is asked about.
    // To check is also how to find out about those that were not sent.
    return _sent || _unsure.isNotEmpty
        ? _strings().artifactSaveUnknown
        : _strings().artifactSaveFailed;
  }

  /// The page is gone from its frame, which its user still sees.
  List<String> _ended() {
    final words = close();
    return [
      if (words != null) jsonEncode({'type': 'saving', 'note': words}),
    ];
  }

  /// Sends nothing while as much isn't known to be saved as may wait: each
  /// value is kept until the server says what it has.
  Future<List<String>> _saveInTurn(
    Object id,
    String key,
    Object? value,
    int length,
  ) async {
    _sent = false;
    if (_closed.isCompleted) return const [];
    if (_unsure.length < kArtifactSavesWaiting &&
        _unsure.values.map((kept) => kept.length).sum <
            kArtifactSaveMaxLength) {
      return _save(id, key, value, length);
    }
    final settled = await _readState();
    if (_closed.isCompleted) return const [];
    if (settled == null) return _refused(id, _why(_unreadable, sent: false));
    final told = await _save(id, key, value, length);
    if (_closed.isCompleted) return const [];
    return [_settles(settled), ...told];
  }

  /// What a save says that was refused for [reason].
  String _why(ArtifactRefusal? reason, {required bool sent}) {
    final strings = _strings();
    return switch (reason) {
      ArtifactRefusal.offline when !sent => strings.artifactSaveOffline,
      ArtifactRefusal.notAllowed => strings.artifactSaveNotAllowed,
      ArtifactRefusal.gone => strings.artifactGone,
      _ => strings.artifactSaveFailed,
    };
  }

  Future<List<String>> _save(
    Object id,
    String key,
    Object? value,
    int length,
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
      _sent = true;
      await api.saveArtifactState(_id, key, value, client: _client);
      _unsure.remove(key);
      _state = {..._state, key: value}
        ..removeWhere((_, value) => value == null);
      final settled = _unsure.isEmpty ? null : await _readState();
      return _saved(id, settled);
    } on ArtifactRefusedException catch (refused) {
      final mayBeSaved =
          _sent &&
          const {
            ArtifactRefusal.offline,
            ArtifactRefusal.failed,
          }.contains(refused.reason);
      final settled = mayBeSaved || refused.reason == ArtifactRefusal.notAllowed
          ? await _readState()
          : null;
      if (_closed.isCompleted) return const [];
      if (mayBeSaved && settled == null) {
        return _notKnown(id, key, value, length);
      }
      if (mayBeSaved &&
          const DeepCollectionEquality().equals(_state[key], value)) {
        return _saved(id, settled);
      }
      return _refused(id, _why(refused.reason, sent: _sent));
    }
  }

  /// Reads what the server has: what that settles, by key, or null where it
  /// can't say.
  Future<Map<String, Object?>?> _readState() async {
    _unreadable = null;
    try {
      final state = await _api()?.getArtifactState(_id);
      if (state == null) return null;
      _state = state;
      final settled = {for (final key in _unsure.keys) key: state[key]};
      _unsure.clear();
      return settled;
    } on ArtifactRefusedException catch (refused) {
      _unreadable = refused.reason;
      return null;
    }
  }

  static String _settles(Map<String, Object?> settled) =>
      jsonEncode({'type': 'change', 'changes': settled});

  /// It is saved. The page hears [settled] too.
  List<String> _saved(Object id, Map<String, Object?>? settled) {
    if (_closed.isCompleted) return const [];
    return [
      if (settled != null && settled.isNotEmpty) _settles(settled),
      jsonEncode({'type': 'result', 'id': id, 'value': null}),
      jsonEncode({
        'type': 'saving',
        'note': _unsure.isEmpty ? '' : _strings().artifactSaveUnknown,
      }),
    ];
  }

  /// The page keeps [value], and hears that it may not be saved.
  List<String> _notKnown(Object id, String key, Object? value, int length) {
    _unsure[key] = (value: value, length: length);
    final words = _strings().artifactSaveUnknown;
    return [
      jsonEncode({'type': 'result', 'id': id, 'error': words, 'kept': true}),
      jsonEncode({'type': 'saving', 'note': words}),
    ];
  }

  /// The page shows a value before it is saved, so without the save [id] it
  /// gets back what is, with its own values where that isn't known. What it has
  /// on its way besides, the host page knows (`artifactHostPage`).
  List<String> _refused(Object id, String words) {
    if (_closed.isCompleted) return const [];
    return [
      jsonEncode({
        'type': 'state',
        'without': id,
        'state': {
          ..._state,
          for (final MapEntry(:key, :value) in _unsure.entries)
            key: value.value,
        }..removeWhere((_, value) => value == null),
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
