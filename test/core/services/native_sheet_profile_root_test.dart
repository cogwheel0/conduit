import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/features/navigation/widgets/sidebar_user_pill.dart'
    show nativeProfileSheetFieldsDiffer;
import 'package:conduit/features/settings/pages/direct_connection_page_ids.dart';
import 'package:conduit/features/settings/pages/hermes_page_ids.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/database/database_manager.dart' show KeptOnlyHere;
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:conduit_core/features/release_notes/models/release_note.dart';
import 'package:flutter_test/flutter_test.dart';

final _l10n = lookupAppLocalizations(const Locale('en'));

const _account = NativeProfileRootAccount(
  displayName: 'Ada',
  email: 'ada@example.com',
);

const _card = (title: 'Ada', subtitle: 'Home Lab +1');

const _everything = NativeProfileRootVisibility(
  showCalendar: true,
  canManageWorkspace: true,
  showScheduledTasks: true,
  showPersonalConnections: true,
  showChatDataControls: true,
);

final _home = OpenWebUiServer(
  id: 'home',
  name: 'Home Lab',
  endpoints: [OpenWebUiEndpoint(id: 'home-lan', url: 'http://10.0.0.2:3000')],
);

final _work = OpenWebUiServer(
  id: 'work',
  name: 'Work',
  endpoints: [OpenWebUiEndpoint(id: 'work-1', url: 'https://chat.work')],
);

OpenWebUiAccountEntry _entry(
  String id,
  OpenWebUiServer server, {
  required String name,
  String? email,
  String? profileImage,
  bool isActive = false,
  bool hasSession = true,
}) => OpenWebUiAccountEntry(
  account: OpenWebUiAccount(id: id, serverId: server.id),
  server: server,
  summary: OpenWebUiAccountSummary(
    name: name,
    email: email,
    profileImage: profileImage,
  ),
  isActive: isActive,
  hasSession: hasSession,
);

const _homeAgent = HermesConnectionProfile(
  id: 'hermes-home',
  name: 'Home agent',
  documentTrustPrincipalId: 'p-home',
  baseUrl: 'http://10.0.0.5:8642',
);

const _laptop = HermesConnectionProfile(
  id: 'hermes-laptop',
  name: 'Laptop',
  documentTrustPrincipalId: 'p-laptop',
  baseUrl: 'http://10.0.0.6:9119',
  mode: HermesBackendMode.desktopGateway,
);

List<List<String>> _ids(List<NativeSheetSectionConfig> sections) => [
  for (final section in sections) [for (final item in section.items) item.id],
];

NativeSheetItemConfig _item(
  List<NativeSheetSectionConfig> sections,
  String id,
) => sections
    .expand((section) => section.items)
    .singleWhere((item) => item.id == id);

List<NativeSheetSectionConfig> _root({
  NativeProfileRootAccount? account = _account,
  NativeProfileRootVisibility visibility = const NativeProfileRootVisibility(),
  int? otherAccountCount = 0,
  String appLanguageTag = 'system',
  bool messagesWait = false,
  KeptOnlyHere onlyHere = (chats: false, notes: false),
}) => buildNativeProfileRootSections(
  _l10n,
  account: account,
  visibility: visibility,
  card: _card,
  appLanguageTag: appLanguageTag,
  otherAccountCount: otherAccountCount,
  messagesWait: messagesWait,
  onlyHere: onlyHere,
);


/// The editor adding a provider on this device.
final _newDirectEditor = directConnectionPageId(
  DirectConnectionEditorSource.local,
  null,
);

void main() {
  group('native Settings root', () {
    test('groups rows in the Flutter Settings order', () {
      final sections = _root(visibility: _everything);

      expect(_ids(sections), [
        [NativeSheetRoutes.profile, nativeAccountsDetailId],
        [
          NativeSheetRoutes.notificationSettings,
          NativeSheetRoutes.aiMemory,
          NativeSheetRoutes.dataConnection,
        ],
        [
          NativeSheetRoutes.appearance,
          nativeAppLanguageId,
          NativeSheetRoutes.chats,
          NativeSheetRoutes.voice,
          NativeSheetRoutes.tailscale,
        ],
        [NativeSheetRoutes.calendar, NativeSheetRoutes.workspace],
        [
          NativeSheetRoutes.scheduledTasks,
          NativeSheetRoutes.personalConnections,
          NativeSheetRoutes.chatDataControls,
        ],
        [NativeSheetRoutes.helpAbout, 'buy-me-a-coffee', 'github-sponsors'],
        [nativeSignOutActionId],
      ]);
      // As in the Settings app, no group has a heading; footers explain the
      // groups that need it.
      expect(sections.map((section) => section.title), everyElement(isNull));
      final advanced = sections[4];
      expect(advanced.footer, _l10n.profileAdvancedFooter);
      expect(sections[5].footer, _l10n.supportConduitFooter);
    });

    test('every row symbol is an outline', () {
      final sections = _root(visibility: _everything);

      final symbols = [
        for (final section in sections)
          for (final item in section.items) item.sfSymbol,
      ];
      expect(
        symbols.where(
          (symbol) => symbol.endsWith('.fill') || symbol.contains('filled'),
        ),
        isEmpty,
      );
      // Voice's waveform stands bare, like the rows around it: in a ring it
      // was the one ringed glyph of its group. The native sheet draws its
      // thin bars a little larger instead.
      final voice = sections
          .expand((section) => section.items)
          .singleWhere((item) => item.id == NativeSheetRoutes.voice);
      expect(voice.sfSymbol, 'waveform');
      // One symbol per row, so no two rows read as the same place.
      expect(symbols.toSet(), hasLength(symbols.length));
    });

    // The card and a Profile row both showed the account and read as two
    // ways to one page. The card is the profile now, as the Settings app's
    // card is its account, and Accounts has a row of its own.
    test('the account card opens its profile, with Accounts and Add account '
        'under it', () {
      final sections = _root();

      final card = sections.first.items.first;
      expect(card.id, NativeSheetRoutes.profile);
      expect(card.title, 'Ada');
      expect(card.subtitle, 'Home Lab +1');
      expect(card.usesProfileAvatar, isTrue);
      // Pushed inside the sheet, not a page behind it.
      expect(card.dismissOnSelect, isFalse);
      final ids = _ids(sections).expand((ids) => ids).toList();
      expect(ids.where((id) => id == NativeSheetRoutes.profile), hasLength(1));
      final accounts = _item(sections, nativeAccountsDetailId);
      expect(accounts.title, _l10n.accountsTitle);
      expect(accounts.usesProfileAvatar, isFalse);
      expect(accounts.dismissOnSelect, isFalse);
      // Adding an account ends the Accounts page, as in Mail, rather than
      // sitting beside the row that leads there.
      expect(ids, isNot(contains(nativeAccountAddActionId)));
      expect(ids, isNot(contains(nativeAccountsAddItemId)));
    });

    test('every root symbol is an outline of one family', () {
      final sections = _root(visibility: _everything);

      // Sparkles are solid stars, the one glyph that read as filled, and the
      // brain alone was as wide as the column; the head with its brain sits
      // in it like its neighbours.
      expect(
        _item(sections, NativeSheetRoutes.aiMemory).sfSymbol,
        'brain.head.profile',
      );
      final symbols = [
        for (final section in sections)
          for (final item in section.items) item.sfSymbol,
      ];
      expect(symbols, isNot(contains('sparkles')));
      expect(symbols.where((symbol) => symbol.endsWith('.fill')), isEmpty);
    });

    test('Advanced rows use their own symbols and open pages of Settings '
        "'s own, inside it", () {
      final sections = _root(visibility: _everything);

      final expected = {
        NativeSheetRoutes.scheduledTasks: 'clock.arrow.circlepath',
        NativeSheetRoutes.personalConnections: 'server.rack',
        NativeSheetRoutes.chatDataControls: 'externaldrive',
      };
      for (final MapEntry(:key, :value) in expected.entries) {
        final item = _item(sections, key);
        expect(item.sfSymbol, value, reason: key);
        expect(item.dismissOnSelect, isFalse, reason: key);
        expect(item.actionId, isNull, reason: key);
      }
    });

    test('Labs stands alone just above About, only where native screens are '
        'offered', () {
      List<List<String>> ids({required bool offered}) => _ids(
        _root(
          visibility: NativeProfileRootVisibility(
            showCalendar: true,
            canManageWorkspace: true,
            showScheduledTasks: true,
            showPersonalConnections: true,
            showChatDataControls: true,
            showLabs: offered,
          ),
        ),
      );

      final offered = ids(offered: true);
      final labs = offered.indexWhere(
        (group) => group.length == 1 && group.single == NativeSheetRoutes.labs,
      );
      expect(labs, isNot(-1));
      expect(offered[labs + 1].first, NativeSheetRoutes.helpAbout);
      expect(
        ids(offered: false).expand((group) => group),
        isNot(contains(NativeSheetRoutes.labs)),
      );
    });

    test('the Advanced and places groups go with their last row', () {
      final sections = _root();

      expect(
        sections.map((section) => section.footer),
        isNot(contains(_l10n.profileAdvancedFooter)),
      );
      final ids = _ids(sections).expand((ids) => ids).toList();
      expect(ids, isNot(contains(NativeSheetRoutes.calendar)));
      expect(ids, isNot(contains(NativeSheetRoutes.workspace)));
      expect(ids, isNot(contains(NativeSheetRoutes.scheduledTasks)));
      expect(_ids(sections), hasLength(5));
    });

    test('with several accounts, Sign out leaves only the active one', () {
      final sections = _root(otherAccountCount: 1);

      final signOut = _ids(sections)
          .firstWhere((ids) => ids.contains(nativeAccountSignOutActionId));
      expect(signOut, [nativeAccountSignOutActionId]);
      expect(
        _item(sections, nativeAccountSignOutActionId).title,
        _l10n.signOut,
      );
    });

    // The sheet reads the saved accounts as it opens. When that read failed
    // or ran late, the row said "Sign out" while it signed out of every
    // account.
    test('with the other accounts unknown, signing out says it signs out '
        'of all of them', () {
      final sections = _root(otherAccountCount: null);

      check(_item(sections, nativeSignOutActionId).title)
          .equals(_l10n.accountsSignOutAll);
      final ids = _ids(sections).expand((ids) => ids);
      check(ids.contains(nativeAccountSignOutActionId)).isFalse();
    });

    test('with one account, signing out is what it always was', () {
      final sections = _root();

      final ids = _ids(sections).expand((ids) => ids).toList();
      expect(ids, isNot(contains(nativeAccountSignOutActionId)));
      expect(_item(sections, nativeSignOutActionId).title, _l10n.signOut);
    });

    test('the app language is picked on the root, beside Appearance', () {
      final sections = _root(appLanguageTag: 'de');

      final language = _item(sections, nativeAppLanguageId);
      expect(language.title, _l10n.appLanguage);
      expect(language.kind, NativeSheetItemKind.searchablePicker);
      expect(language.value, 'de');
      expect(language.options.map((option) => option.id), contains('system'));
    });

    // Next to a usable Hermes or Direct backend Settings stays open with no
    // Open WebUI account; the card still leads to all of them.
    test('without an Open WebUI account, its rows go and the card stays', () {
      final sections = _root(account: null);

      final ids = _ids(sections).expand((ids) => ids).toList();
      for (final id in [
        NativeSheetRoutes.profile,
        NativeSheetRoutes.notificationSettings,
        NativeSheetRoutes.aiMemory,
        NativeSheetRoutes.dataConnection,
        nativeSignOutActionId,
        // Accounts lists the connections now.
        NativeSheetRoutes.directConnections,
        NativeSheetRoutes.hermes,
        nativeConnectOpenWebUiActionId,
      ]) {
        expect(ids, isNot(contains(id)), reason: id);
      }
      expect(_ids(sections).first, [nativeAccountsDetailId]);
    });

    test('with LibreChat in charge, Personalization opens its memories page',
        () {
      const libreChat = NativeProfileRootVisibility(
        showLibreChatPersonalization: true,
      );
      final item = _item(
        _root(account: null, visibility: libreChat),
        nativeLibreChatPersonalizationActionId,
      );
      expect(item.title, _l10n.personalization);
      // The page is Settings's own, inside the sheet.
        expect(item.dismissOnSelect, isFalse);
      expect(item.actionId, isNull);
      // An Open WebUI account signed in has its own AI & Memory instead.
      expect(
        _ids(_root(visibility: libreChat)).expand((ids) => ids),
        isNot(contains(nativeLibreChatPersonalizationActionId)),
      );
    });

    test('without an account, Notifications stays for Hermes and push', () {
      final sections = _root(
        account: null,
        visibility: const NativeProfileRootVisibility(
          showNotificationsWithoutAccount: true,
        ),
      );
      expect(_ids(sections)[1], [
        NativeSheetRoutes.appearance,
        // The app's language, beside Appearance.
        nativeAppLanguageId,
        NativeSheetRoutes.chats,
        NativeSheetRoutes.voice,
        NativeSheetRoutes.tailscale,
        NativeSheetRoutes.notificationSettings,
      ]);
      // With an account it stays among the account's rows, listed once.
      final withAccount = _ids(
        _root(
          visibility: const NativeProfileRootVisibility(
            showNotificationsWithoutAccount: true,
          ),
        ),
      ).expand((ids) => ids).where(
        (id) => id == NativeSheetRoutes.notificationSettings,
      );
      expect(withAccount, hasLength(1));
    });
  });

  group('native Accounts page', () {
    NativeSheetDetailConfig accountsPage({
      List<OpenWebUiAccountEntry>? accounts = const [],
      List<HermesConnectionProfile> hermes = const [],
      String? hermesInUseId,
      List<DirectConnectionProfile>? direct = const [],
      Set<String> pushAttention = const {},
      bool appleOnDevice = false,
      bool applePcc = false,
      bool messagesWait = false,
      KeptOnlyHere onlyHere = (chats: false, notes: false),
    }) => buildNativeAccountsDetail(
      _l10n,
      accounts: accounts,
      hermesConnections: hermes,
      hermesInUseId: hermesInUseId,
      directProfiles: direct,
      pushAttention: pushAttention,
      appleOnDevice: appleOnDevice,
      applePcc: applePcc,
      messagesWait: messagesWait,
      onlyHere: onlyHere,
    );

    test('a card for each server, its accounts under it, the active one '
        'checked', () {
      final page = accountsPage(
        accounts: [
          _entry('alex-home', _home, name: 'Alex', isActive: true),
          _entry('sam-home', _home, name: 'Sam', hasSession: false),
          _entry('alex-work', _work, name: 'Alex L.'),
        ],
      );

      expect(page.id, nativeAccountsDetailId);
      expect(page.title, _l10n.accountsTitle);
      // Add Account is the page's last row, so the bar has no second way.
      expect(page.trailingActionId, isNull);
      expect(page.trailingActionSfSymbol, isNull);
      expect(_ids(page.sections).take(2), [
        [
          '${nativeServerAddressesPagePrefix}home',
          '$nativeAccountSwitchActionId:alex-home',
          '$nativeAccountSwitchActionId:sam-home',
        ],
        [
          '${nativeServerAddressesPagePrefix}work',
          '$nativeAccountSwitchActionId:alex-work',
        ],
      ]);
      final server = _item(
        page.sections,
        '${nativeServerAddressesPagePrefix}home',
      );
      expect(server.title, 'Home Lab');
      expect(server.avatarName, 'Home Lab');
      // It opens the server's page, its accounts and addresses.
      expect(server.dismissOnSelect, isFalse);
      expect(server.actionId, isNull);
      expect(
        _item(
          page.sections,
          '${nativeServerAddressesPagePrefix}work',
        ).avatarName,
        'Work',
      );

      // The one in use stays put.
      final active = _item(
        page.sections,
        '$nativeAccountSwitchActionId:alex-home',
      );
      expect(active.checked, isTrue);
      expect(active.kind, NativeSheetItemKind.info);
      expect(active.actionId, isNull);
      final other = _item(
        page.sections,
        '$nativeAccountSwitchActionId:sam-home',
      );
      expect(other.checked, isFalse);
      expect(other.subtitle, _l10n.accountsSignedOut);
      expect(other.avatarName, 'Sam');
      expect(other.dismissOnSelect, isTrue);
      expect(other.actionId, nativeAccountSwitchActionId);
      expect(other.actionValue, 'sam-home');
    });

    // A switch left the active account signed out: it is switched to again,
    // which opens its sign-in.
    // Initials of "127.0.0.1" read "12"; a server known only by its address
    // shows a server symbol instead.
    test('a server known only by its address shows a server symbol', () {
      final local = OpenWebUiServer(
        id: 'local',
        name: '127.0.0.1',
        endpoints: [
          OpenWebUiEndpoint(id: 'local-1', url: 'http://127.0.0.1:8091'),
        ],
      );
      final page = accountsPage(
        accounts: [_entry('ada-local', local, name: 'Ada', isActive: true)],
      );

      final server = _item(
        page.sections,
        '${nativeServerAddressesPagePrefix}local',
      );
      expect(server.title, '127.0.0.1');
      expect(server.avatarName, isNull);
      expect(server.sfSymbol, 'server.rack');
    });

    test('the active account, signed out, is switched to', () {
      final page = accountsPage(
        accounts: [
          _entry(
            'alex-home',
            _home,
            name: 'Alex',
            isActive: true,
            hasSession: false,
          ),
        ],
      );

      final active = _item(
        page.sections,
        '$nativeAccountSwitchActionId:alex-home',
      );
      expect(active.checked, isTrue);
      expect(active.actionId, nativeAccountSwitchActionId);
    });

    test('an uploaded picture travels with its account', () {
      final page = accountsPage(
        accounts: [
          _entry(
            'alex-home',
            _home,
            name: 'Alex',
            profileImage: 'data:image/png;base64,AQID',
          ),
        ],
      );

      expect(
        _item(
          page.sections,
          '$nativeAccountSwitchActionId:alex-home',
        ).avatarBytes,
        [1, 2, 3],
      );
    });

    test('Hermes connections, the one in use checked, switch on a tap', () {
      final page = accountsPage(
        hermes: const [_homeAgent, _laptop],
        hermesInUseId: _homeAgent.id,
      );

      final home = _item(page.sections, '$nativeHermesUseActionId:hermes-home');
      expect(home.checked, isTrue);
      expect(home.actionId, isNull);
      final laptop = _item(
        page.sections,
        '$nativeHermesUseActionId:hermes-laptop',
      );
      expect(laptop.checked, isFalse);
      // Plain HTTP to another machine: its credentials travel unencrypted.
      expect(laptop.subtitle, 'Desktop Gateway · 10.0.0.6 · Not encrypted');
      expect(laptop.sfSymbol, 'desktopcomputer');
      expect(laptop.actionId, nativeHermesUseActionId);
      expect(laptop.actionValue, 'hermes-laptop');
      // Its own row opens Hermes Agent's page of Settings.
      final hermes = _item(page.sections, hermesSettingsPageId);
      expect(hermes.dismissOnSelect, isFalse);
      expect(hermes.actionId, isNull);
    });

    test('an account or connection whose push needs the user says so', () {
      final page = accountsPage(
        accounts: [_entry('alex-home', _home, name: 'Alex', isActive: true)],
        hermes: const [_homeAgent, _laptop],
        pushAttention: {'owui:alex-home', 'hermes:hermes-laptop'},
      );

      expect(
        _item(page.sections, '$nativeAccountSwitchActionId:alex-home').subtitle,
        startsWith(_l10n.pushAttentionChip),
      );
      expect(
        _item(page.sections, '$nativeHermesUseActionId:hermes-laptop').subtitle,
        '${_l10n.pushAttentionChip} · Desktop Gateway · 10.0.0.6 · '
        'Not encrypted',
      );
      expect(
        _item(page.sections, '$nativeHermesUseActionId:hermes-home').subtitle,
        isNot(contains(_l10n.pushAttentionChip)),
      );
    });

    test('Direct providers, none checked, each open their editor', () {
      final page = accountsPage(
        direct: [
          DirectConnectionProfile(
            id: 'desk',
            name: 'Desk',
            adapterKey: kOllamaAdapterKey,
            baseUrl: 'http://10.0.0.7:11434',
            enabled: false,
          ),
        ],
      );

      // A page of Settings's own: the sheet stays open.
      final desk = _item(
        page.sections,
        directConnectionPageId(DirectConnectionEditorSource.local, 'desk'),
      );
      expect(desk.subtitle, 'Ollama · Disabled');
      expect(desk.checked, isFalse);
      expect(desk.dismissOnSelect, isFalse);
      expect(desk.actionId, isNull);
      expect(
        _ids(page.sections).expand((ids) => ids),
        isNot(contains(_newDirectEditor)),
      );
    });

    test('Direct and its Apple models open their pages in Settings', () {
      final page = accountsPage(appleOnDevice: true, applePcc: true);

      for (final id in [
        directConnectionsPageId,
        directApplePageId(directAppleOnDevice),
        directApplePageId(directApplePcc),
      ]) {
        final row = _item(page.sections, id);
        expect(row.dismissOnSelect, isFalse, reason: id);
        expect(row.actionId, isNull, reason: id);
      }
      // Apple's models are accounts enough: no Add Connection.
      expect(
        _ids(page.sections).expand((ids) => ids),
        isNot(contains(_newDirectEditor)),
      );
    });

    test('ends on Add Account, before Sign Out of All Accounts', () {
      for (final accounts in [
        <OpenWebUiAccountEntry>[],
        [_entry('alex-home', _home, name: 'Alex', isActive: true)],
        [
          _entry('alex-home', _home, name: 'Alex', isActive: true),
          _entry('alex-work', _work, name: 'Alex L.'),
        ],
      ]) {
        final ids = _ids(accountsPage(accounts: accounts).sections);
        final addAt = ids.indexWhere(
          (section) => section.contains(nativeAccountsAddItemId),
        );
        expect(ids[addAt], [nativeAccountsAddItemId]);
        expect(addAt, ids.length - (accounts.length > 1 ? 2 : 1));
      }
      final add = _item(accountsPage().sections, nativeAccountsAddItemId);
      expect(add.title, _l10n.accountsAddAccount);
      expect(add.sfSymbol, 'plus.circle');
      expect(add.accent, isTrue);
      // It opens the kinds to choose from, a page of Settings's own.
      expect(add.dismissOnSelect, isFalse);
      expect(add.showsDisclosure, isTrue);
    });

    test('Add Account lists each kind, each opening its own sign-in', () {
      List<NativeSheetItemConfig> kinds({required bool libreChat}) =>
          buildNativeAddAccountDetail(
            _l10n,
            libreChatEnabled: libreChat,
          ).sections.single.items;

      expect(kinds(libreChat: false).map((row) => row.actionValue), [
        'openWebUi',
        null,
        null,
      ]);
      final rows = kinds(libreChat: true);
      expect(rows.map((row) => row.actionValue), [
        'openWebUi',
        'libreChat',
        null,
        null,
      ]);
      // A sign-in is a flow of its own, opened as the sheet closes.
      expect(
        rows.take(2).every(
          (row) =>
              row.dismissOnSelect && row.actionId == nativeAccountAddActionId,
        ),
        isTrue,
      );
      // A Hermes connection and a provider are forms of Settings's own, the
      // sheet staying open.
      final hermes = rows[2];
      expect(hermes.id, hermesConnectConnectionPageId);
      expect(hermes.dismissOnSelect, isFalse);
      final direct = rows.last;
      expect(direct.id, directConnectionAddAccountPageId);
      expect(direct.dismissOnSelect, isFalse);
    });

    test('an empty card offers to add its first, on its own tab', () {
      final page = accountsPage();

      for (final (id, kind) in [
        ('accounts-openwebui-add', 'openWebUi'),
      ]) {
        final add = _item(page.sections, id);
        expect(add.accent, isTrue, reason: id);
        expect(add.actionId, nativeAccountAddActionId, reason: id);
        expect(add.actionValue, kind, reason: id);
      }
      // Direct's opens the editor adding a provider, in Settings.
      final direct = _item(page.sections, _newDirectEditor);
      expect(direct.accent, isTrue);
      expect(direct.dismissOnSelect, isFalse);
      expect(direct.actionId, isNull);
      // Hermes adds its first connection in a page of Settings's own.
      final hermes = _item(page.sections, hermesConnectConnectionPageId);
      expect(hermes.accent, isTrue);
      expect(hermes.dismissOnSelect, isFalse);
    });

    test('unread accounts say so, and unread providers offer no add', () {
      final page = accountsPage(accounts: null, direct: null);

      final ids = _ids(page.sections).expand((ids) => ids).toList();
      expect(ids, contains('accounts-unreadable'));
      expect(ids, isNot(contains(_newDirectEditor)));
    });

    test('signing out of every account is offered with several', () {
      expect(
        _ids(
          accountsPage(accounts: [_entry('alex-home', _home, name: 'Alex')])
              .sections,
        ).expand((ids) => ids),
        isNot(contains(nativeSignOutActionId)),
      );

      final page = accountsPage(
        accounts: [
          _entry('alex-home', _home, name: 'Alex', isActive: true),
          _entry('sam-home', _home, name: 'Sam'),
        ],
      );
      expect(_ids(page.sections).last, [
        nativeAccountSignOutOfDetailId,
        nativeSignOutActionId,
      ]);
      expect(
        _item(page.sections, nativeSignOutActionId).title,
        _l10n.accountsSignOutAll,
      );
    });

    test('signing out of all says what is deleted and lost, on both '
        'pages', () {
      for (final wait in [false, true]) {
        final accounts = accountsPage(
          accounts: [
            _entry('alex-home', _home, name: 'Alex', isActive: true),
            _entry('sam-home', _home, name: 'Sam'),
          ],
          messagesWait: wait,
          onlyHere: (chats: wait, notes: false),
        );
        for (final sections in [
          _root(messagesWait: wait, onlyHere: (chats: wait, notes: false)),
          accounts.sections,
        ]) {
          final question = _item(sections, nativeSignOutActionId).placeholder!;
          check(question).contains(_l10n.signOutOptionsDescription);
          check(question.contains(_l10n.accountsSignOutLosesQueued))
              .equals(wait);
          check(question.startsWith(_l10n.signOutDeletesChatsHere))
              .equals(wait);
        }
      }
    });

    // Signing out of one account leaves the others signed in; it asks
    // first, so on iOS the sheet closes before the question.
    test('one saved account can be signed out of alone', () {
      final page = buildNativeAccountSignOutDetail(
        _l10n,
        accounts: [
          _entry('alex-home', _home, name: 'Alex', isActive: true),
          _entry('sam-home', _home, name: 'Sam'),
        ],
      );

      final rows = page.sections.single.items;
      expect(rows.map((row) => row.title), [
        _l10n.accountsSignOutOf('Alex'),
        _l10n.accountsSignOutOf('Sam'),
      ]);
      final sam = rows.last;
      expect(sam.destructive, isTrue);
      expect(sam.dismissOnSelect, isTrue);
      expect(sam.actionId, nativeAccountSignOutOfActionId);
      expect(sam.actionValue, 'sam-home');
    });
  });

  test("What's New and the licenses are pages of Settings's own", () {
    final items = buildNativeAboutItems(_l10n, appVersion: '1.0');

    for (final id in [
      NativeSheetRoutes.releaseNotesManual,
      NativeSheetRoutes.openSourceLicenses,
    ]) {
      final item = items.singleWhere((item) => item.id == id);
      expect(item.dismissOnSelect, isFalse, reason: id);
      expect(item.url, isNull, reason: id);
    }
  });

  test("What's New lists each release's highlights, then rating and support",
      () {
    final page = buildNativeReleaseNotesDetail(
      _l10n,
      notes: [
        ReleaseNote(
          version: '2.0.0',
          title: 'New',
          intro: 'Hello.',
          bullets: const ['Faster', 'Hermes'],
          bulletIcons: const ['direct', 'hermes'],
        ),
      ],
      reviewUrl: 'https://example.com/review',
      supportUrl: 'https://example.com/support',
    );

    final release = page.sections.first;
    expect(release.title, '2.0.0');
    expect(release.items.first.kind, NativeSheetItemKind.readOnlyText);
    expect(release.items.first.value, 'Hello.');
    expect(release.items[1].title, 'Faster');
    expect(release.items[1].sfSymbol, 'bolt');
    expect(release.items[2].iconAsset, 'assets/icons/hermes_agent.png');
    expect(page.sections.last.items.map((item) => item.url), [
      'https://example.com/review',
      'https://example.com/support',
    ]);
  });

  test('the licenses list each package once, in order, opening its texts', () {
    final list = buildNativeLicensesDetail(_l10n, {'zeta': 1, 'Alpha': 2});
    final rows = list.sections.single.items;
    expect(rows.map((row) => row.title), ['Alpha', 'zeta']);
    expect(rows.first.id, '${nativeLicensePagePrefix}Alpha');
    expect(rows.first.subtitle, '2');

    final texts = buildNativeLicenseDetail('Alpha', ['MIT', 'BSD']);
    expect(texts.id, rows.first.id);
    expect(texts.items.map((item) => item.value), ['MIT', 'BSD']);
    // Every row has a title: the native sheet draws none without one.
    expect(texts.items.map((item) => item.title), ['Alpha (1)', 'Alpha (2)']);
    expect(
      texts.items.every((item) => item.kind == NativeSheetItemKind.readOnlyText),
      isTrue,
    );
  });

  group('Webhook destinations row', () {
    test('counts the destinations', () {
      String? subtitle(int? count) =>
          buildNativeNotificationTargetsItem(_l10n, count: count).subtitle;

      expect(subtitle(0), 'None');
      expect(subtitle(1), '1 destination');
      expect(subtitle(3), '3 destinations');
      expect(subtitle(null), isNull);
    });

    test('explains destinations in its group footer', () {
      final section = buildNativeNotificationTargetsSection(_l10n, count: 2);

      expect(section.footer, _l10n.notificationTargetsDescription);
      final item = section.items.single;
      expect(item.sfSymbol, 'bell.and.waves.left.and.right');
      // It opens the destinations' own page, inside Settings.
      expect(item.id, nativeNotificationTargetsActionId);
      expect(item.dismissOnSelect, isFalse);
    });
  });

  test('profile page says the account role and status the server holds', () {
    final sections = buildNativeProfileDetailSections(
      _l10n,
      displayName: 'Ada',
      accountProfile: const AccountMetadata(
        id: 'user-1',
        email: 'ada@example.com',
        name: 'Ada',
        role: 'admin',
        isActive: true,
        statusEmoji: '🌴',
        statusMessage: 'Away',
      ),
    );

    expect(_item(sections, 'profile-role').subtitle, 'Admin');
    expect(
      _item(sections, 'profile-status').subtitle,
      '${_l10n.activeStatus} • 🌴 Away',
    );
    // Without a profile there is nothing to say about it.
    expect(
      _ids(
        buildNativeProfileDetailSections(
          _l10n,
          displayName: 'Ada',
          accountProfile: null,
        ),
      ).expand((ids) => ids),
      isNot(contains('profile-role')),
    );
  });

  test('profile page rows show the About text, or Not set', () {
    AccountMetadata profile(String? bio) => AccountMetadata(
      id: 'user-1',
      email: 'ada@example.com',
      name: 'Ada',
      role: 'user',
      isActive: true,
      bio: bio,
    );
    NativeSheetItemConfig row(AccountMetadata? profile, String id) => _item(
      buildNativeProfileDetailSections(
        _l10n,
        displayName: 'Ada',
        accountProfile: profile,
      ),
      id,
    );

    // The name row holds the name; the About text has a row of its own.
    expect(row(profile(' Hello '), 'profile-name').subtitle, 'Ada');
    expect(row(profile(' Hello '), 'profile-about').subtitle, 'Hello');
    expect(row(profile(''), 'profile-name').subtitle, 'Ada');
    expect(row(null, 'profile-about').subtitle, _l10n.notSet);
  });

  test('the profile details row says the gender and birthday set, else '
      'what it holds', () {
    AccountMetadata profile({String? gender, String? dateOfBirth}) =>
        AccountMetadata(
          id: 'user-1',
          email: 'ada@example.com',
          name: 'Ada',
          role: 'user',
          isActive: true,
          gender: gender,
          dateOfBirth: dateOfBirth,
        );
    String? details(AccountMetadata? profile) => _item(
      buildNativeProfileDetailSections(
        _l10n,
        displayName: 'Ada',
        accountProfile: profile,
      ),
      'profile-details',
    ).subtitle;

    expect(
      details(profile(gender: 'female', dateOfBirth: '2001-02-03')),
      '${_l10n.genderFemale} · Feb 3, 2001',
    );
    expect(details(profile(gender: 'Nonbinary')), 'Nonbinary');
    expect(details(profile(dateOfBirth: '2001-02-03')), 'Feb 3, 2001');
    expect(details(profile()), _l10n.profileDetailsSummary);
    expect(details(null), _l10n.profileDetailsSummary);
  });

  test('a refreshed profile reaches the sheet only when an edited field '
      'changed', () {
    const shown = AccountMetadata(
      id: 'user-1',
      email: 'ada@example.com',
      name: 'Ada',
      role: 'user',
      isActive: true,
      bio: 'Hello',
      gender: 'female',
      dateOfBirth: '1990-01-01',
      profileImageUrl: '/avatar.png',
    );
    AccountMetadata copy({
      String? bio = 'Hello',
      String? gender = 'female',
      String? dateOfBirth = '1990-01-01',
      String? profileImageUrl = '/avatar.png',
      String timezone = 'UTC',
    }) => AccountMetadata(
      id: 'user-1',
      email: 'ada@example.com',
      name: 'Ada',
      role: 'user',
      isActive: true,
      bio: bio,
      gender: gender,
      dateOfBirth: dateOfBirth,
      profileImageUrl: profileImageUrl,
      timezone: timezone,
    );

    expect(nativeProfileSheetFieldsDiffer(shown, copy()), isFalse);
    expect(
      nativeProfileSheetFieldsDiffer(shown, copy(timezone: 'CET')),
      isFalse,
    );
    expect(nativeProfileSheetFieldsDiffer(shown, copy(bio: 'New')), isTrue);
    expect(nativeProfileSheetFieldsDiffer(shown, copy(gender: null)), isTrue);
    expect(
      nativeProfileSheetFieldsDiffer(shown, copy(dateOfBirth: '1991-01-01')),
      isTrue,
    );
    expect(
      nativeProfileSheetFieldsDiffer(shown, copy(profileImageUrl: '/new.png')),
      isTrue,
    );
  });
}
