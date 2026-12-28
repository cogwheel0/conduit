import 'dart:async';

import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show messageBoxesProvider;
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

  /// Whether the open new chat still holds something that came from outside.
  /// Files don't say where they are from: only those of that very chat count.
  bool get unsentIsOpen =>
      _ref.read(activeConversationProvider) == null &&
      (_ref.read(prefilledInputTextProvider) != null ||
          _ref.read(messageBoxesProvider).holdGiven ||
          identical(
                _into,
                _ref.read(chatPicksSessionProvider.notifier).conversation,
              ) &&
              _ref.read(attachedFilesProvider).isNotEmpty);

  /// Opens the new chat for something from outside, unless one that still
  /// holds something is open.
  void openNewChat() {
    if (!unsentIsOpen) {
      final left = _left;
      final back =
          left != null &&
          left.account == _ref.read(openWebUiAuthSessionEpochProvider) &&
          (_ref.read(messageBoxesProvider).leftGiven || left.files);
      startNewChatUnchosen(_ref);
      if (back) left.restore(_ref);
    }
    entered();
  }

  /// The open new chat is where something goes.
  void entered() {
    _left = null;
    _into = _ref.read(chatPicksSessionProvider.notifier).conversation;
  }

  /// Puts [text] into the message box, below what came before.
  void write(String text) =>
      _ref.read(prefilledInputTextProvider.notifier).add(text);

  /// Another chat is about to be opened.
  void _leaving() {
    if (_ref.read(activeConversationProvider) != null) return;
    _left = unsentIsOpen ? _Picks(_ref) : null;
  }
}

/// What a new chat was given by hand.
final class _Picks {
  _Picks(Ref ref)
    : account = ref.read(openWebUiAuthSessionEpochProvider),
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

  final Object account;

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
    if (model case final model?) {
      ref.read(isManualModelSelectionProvider.notifier).set(true);
      ref.read(selectedModelProvider.notifier).set(model, allowHidden: true);
    }
    ref.read(selectedFilterIdsProvider.notifier).set(filters);
    ref.read(webSearchEnabledProvider.notifier).restorePick(webSearch);
    ref.read(imageGenerationEnabledProvider.notifier).restorePick(images);
    ref.read(selectedTerminalIdProvider.notifier).set(terminal);
    ref.read(codeInterpreterEnabledProvider.notifier).set(code);
    ref.read(pendingOpenWebUiChatSettingsProvider.notifier).replace(settings);
    ref.read(selectedToolIdsProvider.notifier).set(tools);
    // A new chat adds its model's own tools in a moment, also one that was
    // switched off here.
    final chat = ref.read(chatPicksSessionProvider.notifier).conversation;
    unawaited(
      Future<void>.delayed(Duration.zero, () {
        if (ref.mounted &&
            identical(
              ref.read(chatPicksSessionProvider.notifier).conversation,
              chat,
            )) {
          ref.read(selectedToolIdsProvider.notifier).set(tools);
        }
      }),
    );
  }
}
