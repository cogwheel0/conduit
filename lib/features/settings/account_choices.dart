import 'dart:async';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/services/native_sheet_hydration_service.dart';
import '../../core/utils/current_localizations.dart';
import '../../l10n/app_localizations.dart';
import '../../core/utils/native_sheet_utils.dart';
import 'settings_pages.dart';

const memoryPageId = 'personalization-memory';
const memoryEnabledId = 'memory-enabled';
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
  final void Function(String Function(AppLocalizations l10n) message) sayFailed;

  // Each change has the number it joined the controller's queue with. An answer
  // to an older one leaves the page to the last.
  int _lastMemory = 0;

  /// The prompt last sent, while the account doesn't have it, and whether its
  /// server refused it.
  ({int number, String text, bool refused})? _unsaved;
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
  }

  /// Change [number] of a page's row [id] joined the queue.
  void asked(int number, String id, Object? value) {
    if (id == memoryEnabledId) _lastMemory = number;
    if (id == systemPromptPageId && value is String) _sent(number, value);
  }

  /// The page's switch has moved already, and its words follow at once. Once the
  /// last change of it is settled, it is drawn as the account has it.
  Future<void> setMemory(int number, bool enabled) async {
    final asked = owner();
    final taken = _taken((settings) => settings.setMemoryEnabled(enabled));
    if (number == _lastMemory) await _drawMemory();
    final refused = !await taken;
    // Pressed again meanwhile: that press says how it ended.
    if (asked != owner() || number != _lastMemory) return;
    if (refused) {
      sayFailed((l10n) => l10n.namedActionFailed(l10n.memoryTitle));
    }
    await _drawMemory();
  }

  Future<void> _drawMemory() => ref()
      .read(nativeSheetHydrationServiceProvider)
      .hydrateDetail(memoryPageId);

  /// The prompt's page starts from what was sent at once: drawn again, it keeps
  /// the words typed on only where its text is still the one it was drawn with.
  void _sent(int number, String prompt) {
    _unsaved = (number: number, text: prompt, refused: false);
    unawaited(_drawPrompt());
  }

  /// Refused, the words stay on the page, which says so and offers them again;
  /// left meanwhile, it shows them so when it is opened again.
  Future<void> setPrompt(int number, String prompt) async {
    final asked = owner();
    final taken = await _taken((settings) => settings.setSystemPrompt(prompt));
    if (asked != owner()) return;
    // Sent again meanwhile: that one says how it ended.
    if (_unsaved?.number != number) return;
    _unsaved = taken ? null : (number: number, text: prompt, refused: true);
    if (taken) return;
    if (_promptShown) {
      await _drawPrompt();
    } else {
      sayFailed((l10n) => l10n.wordsNotSaved(l10n.yourSystemPrompt));
    }
  }

  Future<void> retryPrompt(int number) async {
    if (_unsaved case (number: _, :final text, refused: true)) {
      _sent(number, text);
      await setPrompt(number, text);
    }
  }

  Future<void> _drawPrompt() async {
    final (number: _, :text, :refused) = _unsaved!;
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
