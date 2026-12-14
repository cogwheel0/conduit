import 'package:conduit_core/features/chat/providers/chat_data_session.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart'
    as core;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

import 'account_scope.dart';
import 'event_bus.dart';

/// Implements `settingsPages.*`: which pages each session has open, the
/// core's pages as the protocol's, and `settingsPages.changed`.
///
/// What a page holds, its text and what its rows do are the core's
/// (`conduit_core/features/settings_pages`), which a host can also use
/// without this service.
final class SettingsPagesService {
  SettingsPagesService(
    this._container, {
    required EventBus events,
    this.useWindowLocale = false,
    this.chatDataFiles = const ChatDataFiles(),
  }) : _events = events;

  final ProviderContainer _container;
  final EventBus _events;
  final bool useWindowLocale;
  final ChatDataFiles chatDataFiles;

  /// Session → page id → the page it has open.
  final Map<String, Map<String, _OpenPage>> _open =
      <String, Map<String, _OpenPage>>{};

  SettingsPage open(
    String sessionId,
    SettingsPageOpen request, {
    String? locale,
  }) {
    final asked = core.SettingsPageRequest(
      pageId: request.pageId,
      client: core.SettingsClient(
        platform: core.SettingsPlatform.values.byName(request.platform.name),
        kinds: {
          for (final kind in request.kinds)
            core.SettingsRowKind.values.byName(kind.name),
        },
      ),
    );
    core.SettingsWindowVisit? window;
    if (request.pageId == core.settingsChatDataPageId) {
      final account = AccountScope.capture(_container);
      window = core.SettingsWindowVisit(
        chatDataFiles: chatDataFiles,
        accountCurrent: () => account.isCurrent,
      );
    } else if (useWindowLocale &&
        request.pageId == core.settingsTailscalePageId) {
      window = core.SettingsWindowVisit();
    }
    final open = _OpenPage(
      useWindowLocale || window != null
          ? core.windowSettingsPageProvider((
              asked,
              useWindowLocale ? locale ?? '' : '',
              window,
            ))
          : core.settingsPageProvider(asked),
      window,
    );
    _container.read(core.settingsPagesProvider).opened(request.pageId);
    final subscription = _container.listen<core.SettingsPage?>(
      open.provider,
      (_, next) => _changed(sessionId, open, next),
    );
    final core.SettingsPage? page;
    try {
      page = subscription.read();
    } catch (_) {
      subscription.close();
      rethrow;
    }
    if (page == null) {
      subscription.close();
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'pageId': request.pageId},
        debugMessage: 'no Settings page "${request.pageId}" is described',
      );
    }
    open
      ..subscription = subscription
      ..sent = page;
    // Opened again: what the session said it draws before is replaced.
    final pages = _open.putIfAbsent(sessionId, () => <String, _OpenPage>{});
    pages.remove(request.pageId)?.close();
    pages[request.pageId] = open;
    return settingsPageDto(page);
  }

  Future<SettingsPage> act(String sessionId, SettingsPageAct request) async {
    final open = _open[sessionId]?[request.pageId];
    if (open == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        args: <String, String>{'pageId': request.pageId},
        debugMessage:
            'settingsPages.act for "${request.pageId}", which this session '
            'has not opened',
      );
    }
    final row = open.sent!.sections
        .expand((s) => s.rows)
        .where((r) => r.id == request.rowId)
        .firstOrNull;
    if (request.pageId == core.settingsChatDataPageId &&
        (row == null ||
            open.acting > 0 ||
            open.window?.accountCurrent?.call() == false)) {
      return settingsPageDto(open.subscription!.read()!);
    }
    if (row != null &&
        (row.disabled || row.kind == core.SettingsRowKind.info)) {
      return settingsPageDto(open.sent!);
    }
    final account = AccountScope.capture(_container);
    // Its answer carries the page, so what changes meanwhile is not also
    // announced to it. Reading the page tells its listeners, so it is read
    // while they are still held back.
    final core.SettingsPage? page;
    open.acting++;
    try {
      await _container
          .read(core.settingsPagesProvider)
          .act(
            request.pageId,
            request.rowId,
            _value(request.value),
            null,
            open.window,
            () => account.isCurrent,
          );
      account.require('the Settings page was answered');
      // Opened again while the change was made: answered as the client
      // draws it now. Left: answered all the same, once.
      final now = _open[sessionId]?[request.pageId];
      if (now != null && !now.closed) {
        page = now.subscription!.read();
        if (page != null) now.sent = page;
      } else {
        page = _container.read(open.provider);
      }
    } finally {
      open.acting--;
      // An account switch can supersede the reply that would have carried
      // the new page. Deliver any withheld change to a still-open window.
      if (!open.closed && open.acting == 0) {
        _changed(sessionId, open, open.subscription!.read());
      }
    }
    if (page == null) {
      throw RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'pageId': request.pageId},
      );
    }
    return settingsPageDto(page);
  }

  void leave(String sessionId, SettingsPageRef request) {
    final pages = _open[sessionId];
    pages?.remove(request.pageId)?.close();
    if (pages != null && pages.isEmpty) _open.remove(sessionId);
  }

  /// The session ended: its pages are no longer on a screen.
  void forgetWindow(String sessionId) {
    for (final open in _open.remove(sessionId)?.values ?? const <_OpenPage>[]) {
      open.close();
    }
  }

  void close() {
    for (final sessionId in _open.keys.toList()) {
      forgetWindow(sessionId);
    }
  }

  void _changed(String sessionId, _OpenPage open, core.SettingsPage? next) {
    if (open.closed) return;
    // Clear an expired account immediately, even while a picker or the
    // server is still holding the previous request.
    if (open.acting > 0 && open.window?.accountCurrent?.call() != false) return;
    // A page that stopped being described keeps what it last showed.
    if (next == null || next == open.sent) return;
    open.sent = next;
    _events.emitTo(
      sessionId,
      ConduitEventSpecs.settingsPagesChanged,
      settingsPageDto(next),
    );
  }

  static core.SettingsValue? _value(SettingsValue? value) {
    if (value == null) return null;
    if (value.flag case final flag?) return core.SettingsValue.flag(flag);
    if (value.text case final text?) return core.SettingsValue.text(text);
    if (value.number case final number?) {
      return core.SettingsValue.number(number);
    }
    if (value.order case final order?) return core.SettingsValue.order(order);
    return null;
  }
}

final class _OpenPage {
  _OpenPage(this.provider, this.window);

  final core.SettingsWindowVisit? window;

  final Provider<core.SettingsPage?> provider;
  ProviderSubscription<core.SettingsPage?>? subscription;

  /// What the session was last sent, by an answer or by the event.
  core.SettingsPage? sent;

  /// The session's acts on the page still being made.
  int acting = 0;
  bool closed = false;

  void close() {
    closed = true;
    window?.close();
    subscription?.close();
  }
}

/// [page] as the protocol carries it.
SettingsPage settingsPageDto(core.SettingsPage page) => SettingsPage(
  id: page.id,
  title: page.title,
  sections: [
    for (final section in page.sections)
      SettingsSection(
        title: section.title,
        footer: section.footer,
        reorderId: section.reorderId,
        rows: [for (final row in section.rows) _row(row)],
      ),
  ],
  confirmId: page.confirmId,
  confirmLabel: page.confirmLabel,
  discardPrompt: switch (page.discardPrompt) {
    null => null,
    final prompt => SettingsDiscardPrompt(
      title: prompt.title,
      message: prompt.message,
      discardLabel: prompt.discardLabel,
      keepLabel: prompt.keepLabel,
    ),
  },
  busy: page.busy,
  edited: page.edited,
);

SettingsRow _row(core.SettingsRow row) => SettingsRow(
  id: row.id,
  kind: SettingsRowKind.values.byName(row.kind.name),
  title: row.title,
  subtitle: row.subtitle,
  symbol: row.symbol.sfName,
  value: switch (row.value) {
    null => null,
    core.SettingsFlag(:final on) => SettingsValue(flag: on),
    core.SettingsText(:final text) => SettingsValue(text: text),
    core.SettingsNumber(:final number) => SettingsValue(number: number),
    core.SettingsOrder(:final ids) => SettingsValue(order: ids),
  },
  placeholder: row.placeholder,
  options: [
    for (final option in row.options)
      SettingsOption(
        id: option.id,
        label: option.label,
        subtitle: option.subtitle,
        symbol: option.symbol?.sfName,
        enabled: option.enabled,
        destructive: option.destructive,
        filterGroup: option.filterGroup,
        swatches: option.swatches,
        darkSwatches: option.darkSwatches,
      ),
  ],
  min: row.min,
  max: row.max,
  divisions: row.divisions,
  keyboard: switch (row.keyboard) {
    null => null,
    final keyboard => SettingsKeyboard.values.byName(keyboard.name),
  },
  passwordRole: switch (row.passwordRole) {
    null => null,
    final role => SettingsPasswordRole.values.byName(role.name),
  },
  filterAllLabel: row.filterAllLabel,
  opens: row.opens,
  showsDisclosure: row.showsDisclosure,
  destructive: row.destructive,
  accent: row.accent,
  checked: row.checked,
  disabled: row.disabled,
  pending: row.pending,
  symbolTint: switch (row.symbolTint) {
    null => null,
    core.SettingsSymbolTint.positive => SettingsSymbolTint.positive,
  },
  confirmMessage: row.confirmMessage,
);
