import 'dart:async';

import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show messageBoxesProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:riverpod/riverpod.dart';

final fromOutsideProvider = Provider(FromOutside.new);

/// What comes from outside the app for a message: something shared, a
/// Shortcut's text, a link's, the widget's, the assistant's, a handoff's. It
/// goes into a new chat, below what came before it and is not sent yet, with
/// what was picked there meanwhile.
class FromOutside {
  FromOutside(this._ref) {
    _ref.onDispose(
      _ref.read(draftBoxesProvider).beforeOpening(_leaving),
    );
  }

  final Ref _ref;

  /// The new chat something went into last ([ChatPicksSession.conversation]).
  Object? _into;

  /// What was picked in that chat, while another one is open.
  _Picks? _left;

  /// What is to be given back to the new chat it names, once the model there is
  /// settled.
  ({Object chat, _Picks picks})? _due;

  Object get _chat => _ref.read(chatPicksSessionProvider.notifier).conversation;

  /// Whether the open new chat still holds something that came from outside.
  /// Files don't say where they are from: only those of that very chat count.
  bool get unsentIsOpen =>
      _ref.read(activeConversationProvider) == null &&
      (_ref.read(prefilledInputTextProvider) != null ||
          _ref.read(messageBoxesProvider).holdGiven ||
          identical(_into, _chat) &&
              _ref.read(attachedFilesProvider).isNotEmpty);

  /// Opens the new chat for something from outside, unless one that still
  /// holds something is open.
  void openNewChat() {
    if (!unsentIsOpen) {
      final left = _left;
      final back =
          left != null &&
          draftOwnerStands(_ref.read, left.draft.owner) &&
          (_ref.read(messageBoxesProvider).leftGiven(left.draft) || left.files);
      startNewChatUnchosen(_ref);
      if (back) unawaited(_giveBack(left));
    }
    entered();
  }

  /// Gives the open new chat what was picked in it: the model at once, and all
  /// else once that is settled, after what the model brings of its own. So it
  /// counts as picked by hand, as before.
  Future<void> _giveBack(_Picks picks) async {
    final due = _due = (chat: _chat, picks: picks);
    final settled = _ref.read(chatPicksSessionProvider.notifier).modelSettled;
    if (picks.model case final model?) {
      _ref.read(isManualModelSelectionProvider.notifier).set(true);
      _ref
          .read(selectedModelProvider.notifier)
          .set(model, allowHidden: true);
      await null;
    } else {
      await settled;
    }
    if (!_ref.mounted || _due != due) return;
    _due = null;
    if (identical(due.chat, _chat) &&
        draftOwnerStands(_ref.read, picks.draft.owner)) {
      picks.restore(_ref);
    }
  }

  /// The open new chat is where something goes.
  void entered() {
    _left = null;
    _into = _chat;
  }

  /// Puts [text] into the message box, below what came before.
  void write(String text) =>
      _ref.read(prefilledInputTextProvider.notifier).add(text);

  /// Another chat is about to be opened.
  void _leaving() {
    if (_ref.read(activeConversationProvider) != null) return;
    final due = _due;
    _due = null;
    _left = !unsentIsOpen
        ? null
        : due != null && identical(due.chat, _chat)
        ? due.picks
        : _Picks(_ref);
  }
}

/// What a new chat was given by hand.
final class _Picks {
  _Picks(Ref ref)
    : draft = ref.read(composerDraftContextProvider),
      files = ref.read(attachedFilesProvider).isNotEmpty,
      model = ref.read(isManualModelSelectionProvider)
          ? ref.read(selectedModelProvider)
          : null,
      tools = ref.read(selectedToolIdsProvider),
      filters = ref.read(selectedFilterIdsProvider),
      webSearch = ref.read(webSearchEnabledProvider.notifier).pick,
      images = ref.read(imageGenerationEnabledProvider.notifier).pick,
      code = ref.read(codeInterpreterEnabledProvider),
      terminal = ref.read(selectedTerminalIdProvider),
      settings = ref.read(pendingOpenWebUiChatSettingsProvider);

  /// The new chat's draft: another account's new chat is not this one.
  final ComposerDraftContext draft;

  /// Whether files wait there: they come back with the chat.
  final bool files;
  final Model? model;
  final List<String> tools;
  final List<String> filters;
  final bool? webSearch;
  final bool? images;
  final bool code;
  final String? terminal;
  final Map<String, dynamic> settings;

  void restore(Ref ref) {
    ref.read(selectedToolIdsProvider.notifier).set(tools);
    ref.read(selectedFilterIdsProvider.notifier).set(filters);
    ref.read(webSearchEnabledProvider.notifier).restorePick(webSearch);
    ref.read(imageGenerationEnabledProvider.notifier).restorePick(images);
    ref.read(selectedTerminalIdProvider.notifier).set(terminal);
    ref.read(codeInterpreterEnabledProvider.notifier).set(code);
    ref.read(pendingOpenWebUiChatSettingsProvider.notifier).replace(settings);
  }
}
