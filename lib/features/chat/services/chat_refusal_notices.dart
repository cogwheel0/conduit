import 'dart:async';

import 'package:conduit/shared/utils/chat_title_text.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show uiRequestPortProvider;
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart' show ChatRefusal;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';

/// Says what became of the chats and folders whose change the server refused.
///
/// The first sync after an outage can bring many refusals: those that come
/// close together are said as one, which names the chat when it is only one.
/// Two chats of the same title count as one: the sentence is true of both. Folders
/// are named while they are few, as what was written in them is kept nowhere. What
/// nobody would see (the app is in the background, or has no screen yet) waits,
/// and is dropped once its session has ended or another account is in charge
/// ([chatRefusalOwnerProvider]).
class ChatRefusalNotices {
  ChatRefusalNotices({
    required UiRequestPort requests,
    required Object Function() owner,
    BuildContext? Function()? screen,
  }) : _requests = requests,
       _owner = owner,
       _screen = screen ?? (() => NavigationService.context);

  static const _together = Duration(seconds: 2);
  static const _titleLength = 40;

  /// How many folders one notice names.
  static const _foldersNamed = 3;

  final UiRequestPort _requests;
  final Object Function() _owner;
  final BuildContext? Function() _screen;
  final List<(ChatRefusal, String, Object)> _waiting = [];
  final List<(String, Object)> _folders = [];
  late final AppLifecycleListener _lifecycle = AppLifecycleListener(
    onResume: _say,
  );
  Timer? _timer;

  void add(ChatRefusal refusal, String title) {
    _lifecycle;
    _waiting.add((refusal, title, _owner()));
    _wait();
  }

  /// Folder [name] is as the server has it again.
  void addFolder(String name) {
    _lifecycle;
    _folders.add((name, _owner()));
    _wait();
  }

  void dispose() {
    _timer?.cancel();
    _lifecycle.dispose();
  }

  void _wait() {
    _timer?.cancel();
    _timer = Timer(_together, _say);
  }

  void _say() {
    if (_waiting.isEmpty && _folders.isEmpty) return;
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    final context = _screen();
    final l10n = context == null ? null : AppLocalizations.of(context);
    if (l10n == null) return _wait();
    _timer?.cancel();
    final owner = _owner();
    final said = [
      for (final (refusal, title, of) in _waiting)
        if (of == owner) (refusal, title),
    ];
    final folders = {
      for (final (name, of) in _folders)
        if (of == owner) name,
    };
    _waiting.clear();
    _folders.clear();
    final sentences = [
      if (folders.length > _foldersNamed)
        l10n.folderChangesRefused
      else
        for (final name in folders) l10n.folderChangeRefused(_cut(name)),
      if (said.isNotEmpty)
        {for (final (_, title) in said) title}.length > 1
            ? l10n.chatChangesRefused
            : _sentence(
                l10n,
                _oneOf({for (final (refusal, _) in said) refusal}),
                said.first.$2,
              ),
    ];
    if (sentences.isEmpty) return;
    _requests.notify(
      UiNoticeLevel.warning,
      sentences.join('\n'),
      whileMeant: () => _owner() == owner,
    );
  }

  /// What is true of a chat with all of [refusals].
  static ChatRefusal _oneOf(Set<ChatRefusal> refusals) =>
      refusals.contains(ChatRefusal.gone)
      ? ChatRefusal.gone
      : refusals.length > 1
      ? ChatRefusal.changed
      : refusals.single;

  static String _cut(String name) {
    final characters = name.characters;
    return characters.length <= _titleLength
        ? name
        : '${characters.take(_titleLength - 1).toString().trimRight()}…';
  }

  static String _sentence(
    AppLocalizations l10n,
    ChatRefusal refusal,
    String title,
  ) {
    final name = _cut(chatTitleText(l10n, title).trim());
    return switch (refusal) {
      ChatRefusal.changed => l10n.chatChangeRefused(name),
      ChatRefusal.moved => l10n.chatMoveRefused(name),
      ChatRefusal.deleted => l10n.chatDeleteRefused(name),
      ChatRefusal.gone => l10n.chatGoneFromServer(name),
    };
  }
}

final chatRefusalNoticesProvider = Provider<ChatRefusalNotices>((ref) {
  final notices = ChatRefusalNotices(
    requests: ref.watch(uiRequestPortProvider),
    owner: () => ref.read(chatRefusalOwnerProvider),
  );
  ref.onDispose(notices.dispose);
  return notices;
});
