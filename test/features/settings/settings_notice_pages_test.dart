import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/native_memory_sheets.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/features/settings/pages/calendar_settings_page_builders.dart';
import 'package:conduit/features/settings/pages/direct_connection_settings_page_builders.dart';
import 'package:conduit/features/settings/pages/hermes_job_settings_pages.dart';
import 'package:conduit/features/settings/pages/hermes_mcp_settings_pages.dart';
import 'package:conduit/features/settings/pages/hermes_settings_pages.dart';
import 'package:conduit/features/settings/pages/librechat_memory_settings_pages.dart';
import 'package:conduit/features/settings/pages/server_address_settings_pages.dart';
import 'package:conduit/features/settings/pages/webhook_settings_pages.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/auth/openwebui_server_address.dart'
    show ServerAddressDraft;
import 'package:conduit_core/features/calendar/calendar_time.dart';
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_mcp.dart';
import 'package:conduit_core/features/notifications/models/webhook_draft.dart';
import 'package:conduit_core/models/server_memory.dart';
import 'package:flutter_test/flutter_test.dart';

import '../calendar/views/calendar_harness.dart' show FixedCalendarZone;

const _why = "The change wasn't taken.";
final _l10n = AppLocalizationsEn();

const _memory = ServerMemory(
  id: 'tides',
  userId: 'ada',
  content: 'Likes tide tables.',
  updatedAtEpoch: 0,
  createdAtEpoch: 0,
);

NativeSheetDetailConfig _month({CalendarAgendaData? data, String? failure}) {
  const day = CalendarWallTime(2026, 10, 6);
  return buildCalendarMonthPage(
    _l10n,
    (locale: 'en_US', use24Hour: false),
    const FixedCalendarZone(),
    CalendarMonthState(
      available: true,
      month: const CalendarWallTime(2026, 10, 1),
      selectedDay: day,
      today: day,
      data: data,
      failure: failure,
    ),
  ).page;
}

void main() {
  // A page that says why a change was refused says it over its rows and reads
  // it out: none may forget to.
  for (final (name, page) in <(String, NativeSheetDetailConfig)>[
    (
      'a webhook',
      buildWebhookPage(
        _l10n,
        pageId: webhookNewPageId,
        target: null,
        catalog: const [],
        draft: WebhookDraft.from(null),
        notice: (text: _why, problem: true),
      ),
    ),
    ('a new memory', buildNativeMemoryAddDetail(_l10n, notice: _why)),
    (
      'a new memory with its type',
      buildNativeMemoryAddDetail(_l10n, advanced: true, notice: _why),
    ),
    ('a memory', buildNativeMemoryEditDetail(_l10n, _memory, notice: _why)),
    (
      'a LibreChat memory',
      buildLibreChatMemoryPage(
        _l10n,
        pageId: 'memory',
        memory: null,
        draft: (key: '', value: ''),
        canDelete: false,
        notice: _why,
      ),
    ),
    (
      'a server address',
      buildServerAddressPage(
        _l10n,
        serverId: 'harbour',
        endpointId: null,
        draft: ServerAddressDraft(),
        removable: false,
        edited: false,
        notice: _why,
      ),
    ),
    (
      "a server address's advanced settings",
      buildServerAddressAdvancedPage(
        _l10n,
        editorKey: 'harbour',
        draft: ServerAddressDraft(),
        notice: _why,
      ),
    ),
    (
      "a server address's header",
      buildServerAddressHeaderPage(_l10n, editorKey: 'harbour', notice: _why),
    ),
    (
      "a direct connection's header",
      buildDirectConnectionHeaderPage(
        _l10n,
        editorKey: 'harbour',
        notice: _why,
      ),
    ),
    (
      "a tool server's header",
      buildDirectMcpHeaderPage(_l10n, serverKey: 'harbour', notice: _why),
    ),
    (
      "a Hermes connection's header",
      buildHermesConnectionHeaderPage(_l10n, key: 'harbour', notice: _why),
    ),
    ('a Hermes tool server', buildHermesMcpAddPage(_l10n, notice: _why)),
    (
      'one of the catalog',
      buildHermesMcpCatalogEntryPage(
        _l10n,
        const HermesMcpCatalogEntry(
          name: 'tides',
          description: 'Tide tables',
          installed: false,
        ),
        notice: _why,
      ),
    ),
    ('its key', buildHermesMcpKeyPage(_l10n, 'tides', notice: _why)),
    (
      'the Hermes tool servers',
      buildHermesMcpPage(
        _l10n,
        const HermesMcpState(servers: [], notice: _why),
      ),
    ),
    (
      'the scheduled agents',
      buildHermesJobsPage(_l10n, const HermesJobsState(jobs: [], notice: _why)),
    ),
  ]) {
    test('$name says it over the page, and aloud', () {
      check(page.notice?.title).equals(_why);
      check(page.announcement).equals(_why);
    });
  }

  for (final (name, page) in <(String, NativeSheetDetailConfig)>[
    (
      'a new memory',
      buildNativeMemoryAddDetail(
        _l10n,
        content: 'Likes maps.',
        notice: _why,
        canRetry: true,
      ),
    ),
    (
      'a memory',
      buildNativeMemoryEditDetail(
        _l10n,
        _memory,
        content: 'Likes maps.',
        notice: _why,
        canRetry: true,
      ),
    ),
    (
      'the system prompt',
      buildNativeSystemPromptDetail(_l10n, value: '', notice: _why),
    ),
    (
      "LibreChat's memories, not read",
      buildLibreChatMemoriesPage(
        _l10n,
        state: null,
        capabilities: null,
        notice: _why,
      ),
    ),
    (
      'the webhooks, not read',
      buildWebhookListPage(_l10n, data: null, loading: false),
    ),
    ('a month of the calendar, not read', _month(failure: _why)),
    (
      'a month that may be out of date',
      _month(
        data: CalendarAgendaData(
          range: CalendarRange.days(
            const CalendarWallTime(2026, 10, 1),
            31,
            zone: const FixedCalendarZone(),
          ),
          items: const [],
          stale: true,
        ),
      ),
    ),
    (
      'the calendars, not read',
      buildCalendarCalendarsPage(
        _l10n,
        const CalendarCalendarsState(failure: _why),
      ).page,
    ),
    (
      'an event to edit, not read',
      buildCalendarEditorPage(
        _l10n,
        const CalendarEditorState(key: 'kite', loadFailure: _why),
      ).page,
    ),
  ]) {
    test('$name says it aloud, and beside Retry', () {
      final why = switch (name) {
        'the webhooks, not read' => _l10n.notificationTargetsLoadFailed,
        'a month that may be out of date' => _l10n.calendarStale,
        _ => _why,
      };
      check(page.announcement).equals(why);
      check(page.notice).isNull();
      final rows = [
        ...page.shownItems,
        for (final section in page.shownSections) ...section.items,
      ];
      check(rows.first.title).equals(why);
      check(rows[1].title).equals(_l10n.retry);
    });
  }

  for (final notice in [null, _why]) {
    test('a server that is not there says it aloud, as all of its page: '
        '$notice', () {
      final page = buildServerAddressesPage(
        _l10n,
        serverId: 'harbour',
        server: null,
        accounts: const [],
        addressInUse: null,
        notice: notice,
      );
      final why = notice ?? _l10n.errorMessage;
      check(page.announcement).equals(why);
      check(page.shownItems.single.title).equals(why);
    });
  }
}
