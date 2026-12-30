import 'dart:async';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/services/native_sheet_hydration_service.dart';
import '../../core/utils/current_localizations.dart';
import '../../core/utils/native_sheet_utils.dart';
import 'settings_pages.dart';

const memoryPageId = 'personalization-memory';
const systemPromptPageId = 'system-prompt';

/// The Memory switch and Your System Prompt, which the account keeps: what
/// their pages show when the server didn't take a change.
class AccountChoices {
  AccountChoices({
    required this.ref,
    required this.owner,
    required this.sayFailed,
  });

  /// The app root's, read at each use: it can be another by then.
  final WidgetRef Function() ref;

  /// The account the pages are of.
  final Object Function() owner;
  final void Function() sayFailed;

  bool _memoryPutBack = false;

  /// The prompt last sent that the account doesn't have yet, and whether its
  /// server refused it.
  ({String text, bool refused})? _unsaved;
  bool _promptShown = false;

  /// The prompt's page opened. True when it was drawn with the words that
  /// aren't saved, so that the account's own don't take their place.
  bool promptOpened() {
    _promptShown = true;
    if (_unsaved == null) return false;
    unawaited(_drawPrompt());
    return true;
  }

  /// The prompt's page closed. It asked before it let go of words it said were
  /// refused; a refusal still to come keeps them for its next visit.
  void promptClosed() {
    if (_promptShown && (_unsaved?.refused ?? false)) _unsaved = null;
    _promptShown = false;
  }

  void forget() {
    _unsaved = null;
    _promptShown = false;
    _memoryPutBack = false;
  }

  /// The page's switch has moved already: refused, it moves back.
  Future<void> setMemory(bool enabled) async {
    final asked = owner();
    final taken = await _taken(
      (settings) => settings.setMemoryEnabled(enabled),
    );
    if (asked != owner()) return;
    if (!taken) sayFailed();
    // Also after one that went through behind a refused one: drawn again for
    // that, the switch may show what this one has changed since.
    if (taken && !_memoryPutBack) return;
    _memoryPutBack = !taken;
    await ref()
        .read(nativeSheetHydrationServiceProvider)
        .hydrateDetail(memoryPageId);
  }

  /// [prompt] was sent from its page, and may have to wait its turn. The page
  /// starts from it at once: a page drawn again keeps the words typed on only
  /// where its text is still the one it was drawn with.
  void promptSent(String prompt) {
    _unsaved = (text: prompt, refused: false);
    unawaited(_drawPrompt());
  }

  /// Refused, the words stay on the page, which says so and offers them again;
  /// left meanwhile, it shows them so when it is opened again.
  Future<void> setPrompt(String prompt) async {
    final asked = owner();
    final taken = await _taken((settings) => settings.setSystemPrompt(prompt));
    if (asked != owner()) return;
    // Sent again meanwhile: that one says how it ended.
    if (_unsaved != null && _unsaved!.text != prompt) return;
    _unsaved = taken ? null : (text: prompt, refused: true);
    if (taken) return;
    if (_promptShown) {
      await _drawPrompt();
    } else {
      sayFailed();
    }
  }

  Future<void> retryPrompt() async {
    if (_unsaved case (:final text, refused: true)) {
      promptSent(text);
      await setPrompt(text);
    }
  }

  Future<void> _drawPrompt() async {
    final (:text, :refused) = _unsaved!;
    final l10n = currentAppLocalizations();
    await ref()
        .read(settingsSurfaceProvider)
        .applyDetail(
          buildNativeSystemPromptDetail(
            l10n,
            value: text,
            notice: refused ? l10n.errorMessage : null,
          ),
        );
  }

  Future<bool> _taken(
    Future<void> Function(PersonalizationSettings settings) change,
  ) async {
    try {
      await change(ref().read(personalizationSettingsProvider.notifier));
      return true;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'account-choice-refused',
        scope: 'native/sheet',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }
}
