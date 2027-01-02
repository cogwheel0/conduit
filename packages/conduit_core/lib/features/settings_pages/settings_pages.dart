/// Settings as the core describes it: what each page holds, in the app's
/// language, for the client that draws it, and what each row does.
///
/// A host draws a page by watching [settingsPageProvider] after it tells
/// [SettingsPages.opened], and sends a row's change to [SettingsPages.act].
/// `docs/internals/settings-pages.md` says why the text is the core's.
library;

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show appLanguageTagProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'chat_model_settings_pages.dart';
import 'chat_data_settings_page.dart';
import 'chats_settings_pages.dart';
import 'models/settings_page.dart';
import 'preference_settings_pages.dart';
import 'settings_page_parts.dart';
import 'settings_row_fallback.dart';
import 'tailscale_settings_pages.dart';
import 'tool_sign_ins_settings_page.dart';

export 'chat_data_settings_page.dart' show settingsChatDataPageId;
export 'chat_model_settings_pages.dart'
    show
        AskedModelPrompt,
        isSettingsModelPromptPageId,
        leftModelPromptPage,
        refusedModelPrompt,
        settingsDefaultModelPageId,
        settingsImageGenerationModelPageId,
        settingsModelPromptPageId,
        settingsPromptOverridesPageId;
export 'chats_settings_pages.dart'
    show
        settingsChatsPageId,
        settingsMessageActionsPageId,
        settingsQuickPillsPageId;
export 'models/settings_page.dart';
export 'preference_settings_pages.dart'
    show
        settingsAppearancePageId,
        settingsDataPageId,
        settingsPrivacyPageId,
        settingsThemeProvider;
export 'settings_page_parts.dart' show SettingsWindowVisit;
export 'tailscale_settings_pages.dart' show settingsTailscalePageId;
export 'tool_sign_ins_settings_page.dart' show settingsToolSignInsPageId;

/// One Settings page as it is now, or null for a page the core does not
/// describe.
///
/// It is built again when anything it shows changes: a setting, what the
/// server lists, the account in use, the app's language. A page described
/// for one account is therefore never left standing for the next.
final settingsPageProvider = Provider.autoDispose
    .family<SettingsPage?, SettingsPageRequest>(
      (ref, request) => _describe(ref, request, ref.watch(coreStringsProvider)),
    );

/// A daemon can serve windows with different system languages. A language
/// chosen in the app still applies to every open page.
final windowSettingsPageProvider = Provider.autoDispose
    .family<SettingsPage?, (SettingsPageRequest, String, SettingsWindowVisit?)>(
      (ref, args) {
        final (request, language, window) = args;
        final locale = coreStringsLocaleFor([
          ?ref.watch(appLanguageTagProvider),
          language,
        ]);
        return _describe(
          ref,
          request,
          locale == null
              ? ref.watch(coreStringsProvider)
              : CoreStrings.of(locale),
          window: window,
        );
      },
    );

SettingsPage? _describe(
  Ref ref,
  SettingsPageRequest request,
  CoreStrings strings, {
  SettingsWindowVisit? window,
}) {
  final page =
      preferenceSettingsPage(ref, request.pageId, strings) ??
      chatsSettingsPage(ref, request.pageId, request.client, strings) ??
      toolSignInsSettingsPage(ref, request.pageId, strings) ??
      chatModelSettingsPage(ref, request.pageId, strings) ??
      chatDataSettingsPage(ref, request.pageId, strings, window) ??
      tailscaleSettingsPage(ref, request.pageId, strings, window: window);
  return page == null ? null : settingsPageFor(page, request.client, strings);
}

final settingsPagesProvider = Provider<SettingsPages>(SettingsPages.new);

/// What the rows of the Settings pages do.
final class SettingsPages {
  SettingsPages(this._ref);

  final Ref _ref;
  Future<void> _queue = Future<void>.value();

  /// The account a change belongs to: the user signed in, on the server
  /// they are signed in to (both null with none).
  (String?, String?) _owner() => (
    _ref.read(currentUserProvider2)?.id,
    _ref.read(apiServiceProvider)?.serverConfig.id,
  );

  /// Says [pageId] has come on screen, each time it does, before the host
  /// watches it. A page that shows a record kept on the server reads it
  /// again, so a record read earlier, which a listener elsewhere has kept,
  /// is not shown as the server's now. Returns the visit it starts, which a
  /// host that queues changes before asking [act] passes back with them.
  int opened(String pageId) {
    final visit = _ref
        .read(settingsPageOpensProvider(pageId).notifier)
        .opened();
    openedChatModelSettingsPage(_ref, pageId);
    openedTailscaleSettingsPage(_ref, pageId);
    openedToolSignInsSettingsPage(_ref, pageId);
    return visit;
  }

  /// The model's prompt that the row [rowId] of [pageId] asks to be saved, if any. It is
  /// the last one asked for from now on, whatever its turn waits for: [act] gets it then,
  /// or [dropped].
  AskedModelPrompt? takes(String pageId, String rowId, SettingsValue? value) =>
      askedModelPrompt(_ref, pageId, rowId, value);

  /// [taken] never reached [act], or was saved: where it wasn't, its words are there again.
  void dropped(AskedModelPrompt taken) => _ref
      .read(unsavedModelPromptsProvider.notifier)
      .answered(taken, kept: false);

  /// Does what the row [rowId] of [pageId] does, with the [value] the
  /// client holds for it. Completes when it is done.
  ///
  /// A change waits its turn behind the ones before it. If another account
  /// has taken over by then, the change, made on a page of the last one, is
  /// dropped rather than made for the new one. A row the page lacks and a
  /// value of the wrong kind change nothing; a change that fails is logged,
  /// and the page, read again, says what was kept.
  ///
  /// [visit] is the visit of the page the change was made on ([opened]);
  /// none is the visit now. What a page holds for one visit is not changed
  /// by a change made on another. A host can supply [stillCurrent] to
  /// reject a queued edit after a switch away and back to the same user, and
  /// gives what it [takes] before its own queue.
  Future<void> act(
    String pageId,
    String rowId, [
    SettingsValue? value,
    int? visit,
    SettingsWindowVisit? window,
    bool Function()? stillCurrent,
    AskedModelPrompt? taken,
  ]) {
    final owner = _owner();
    final int sentOn = visit ?? _ref.read(settingsPageOpensProvider(pageId));
    final asked = taken ?? askedModelPrompt(_ref, pageId, rowId, value);
    Future<void> apply() async {
      if (!_ref.mounted ||
          owner != _owner() ||
          window?.active == false ||
          stillCurrent?.call() == false) {
        return;
      }
      try {
        // Found without waiting: whichever page acts starts in the turn
        // the account was just checked in, so what it reads of the account
        // is the one that asked.
        if (pageId == settingsChatDataPageId) {
          if (window == null &&
              sentOn != _ref.read(settingsPageOpensProvider(pageId))) {
            return;
          }
          await actOnChatDataSettingsPage(_ref, rowId, value, window);
        } else if (isPreferenceSettingsPage(pageId)) {
          await actOnPreferenceSettingsPage(_ref, pageId, rowId, value);
        } else if (isChatsSettingsPage(pageId)) {
          await actOnChatsSettingsPage(_ref, pageId, rowId, value);
        } else if (pageId == settingsToolSignInsPageId) {
          await actOnToolSignInsSettingsPage(_ref, rowId);
        } else if (isTailscaleSettingsPage(pageId)) {
          await actOnTailscaleSettingsPage(
            _ref,
            rowId,
            value,
            visit: sentOn,
            window: window,
          );
        } else {
          await actOnChatModelSettingsPage(_ref, pageId, rowId, value, asked);
        }
      } catch (error, stackTrace) {
        DebugLogger.error(
          'act-failed',
          scope: 'settings/pages',
          error: error,
          stackTrace: stackTrace,
          data: {'page': pageId, 'row': rowId},
        );
      }
    }

    // The service admits one action per Chat Data Controls visit. A native
    // picker can stay open indefinitely, even after the window has gone.
    // Other visits and preference changes must still be able to proceed.
    if (pageId == settingsChatDataPageId && window != null) return apply();
    return _queue = _queue.then((_) => apply()).whenComplete(() {
      // Whatever kept it from being saved, its words are there again.
      if (asked != null && _ref.mounted) {
        _ref
            .read(unsavedModelPromptsProvider.notifier)
            .answered(asked, kept: false);
      }
    });
  }
}
