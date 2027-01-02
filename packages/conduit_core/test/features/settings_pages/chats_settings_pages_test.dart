import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/settings_pages/chats_settings_pages.dart';
import 'package:conduit_core/features/settings_pages/models/settings_page.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:test/test.dart';

final _s = CoreStrings.of('en');

const _messageField = [
  'send-on-enter',
  'composer-notes-button',
  'composer-model-name',
];
const _replies = [
  'computer-enabled',
  'temporary-chat-default',
  'citation-show-titles',
  'disable-haptics-streaming',
];
const _advanced = ['advanced-features'];

const _plain = Model(id: 'sample-model', name: 'Sample Model');
const _openRouterImages = Model(
  id: 'painter',
  name: 'Painter',
  capabilities: {'openrouter': true, 'image_generation': true},
);
const _tools = [
  Tool(id: 'weather', name: 'Weather'),
  Tool(id: 'tides', name: 'Tides'),
];
const _filters = [ToggleFilter(id: 'polite', name: 'Polite')];

List<List<String>> _ids(SettingsPage page) => [
  for (final section in page.sections) [for (final row in section.rows) row.id],
];

SettingsRow _row(SettingsPage page, String id) => page.sections
    .expand((section) => section.rows)
    .singleWhere((row) => row.id == id);

void main() {
  test(
    'the image model setting needs one OpenRouter model that makes images',
    () {
      final cases = jsonDecode(
        File('test/fixtures/image_generation_setting.json').readAsStringSync(),
      ) as List<dynamic>;
      for (final entry in cases.cast<Map<String, dynamic>>()) {
        final capabilities = (entry['models'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        final models = [
          for (final (i, flags) in capabilities.indexed)
            Model(id: 'm$i', name: 'Model $i', capabilities: flags),
        ];
        expect(
          showImageGenerationModel(models),
          entry['show'],
          reason: '$capabilities',
        );
      }
    },
  );

  group('Chats', () {
    // One row per thing that changes what the page holds. Direct, Apple,
    // Hermes, LibreChat and no account at all reach the page the same way:
    // no Open WebUI account, and whatever models they list.
    final cases =
        <
          ({
            String name,
            SettingsPlatform platform,
            SettingsLoad load,
            bool openWebUi,
            List<Model> models,
            AppSettings settings,
            List<List<String>> rows,
          })
        >[
          (
            name: 'waiting for the models shows only that it is loading',
            platform: SettingsPlatform.ios,
            load: SettingsLoad.loading,
            openWebUi: true,
            models: const [],
            settings: const AppSettings(),
            rows: [
              ['chats-loading'],
            ],
          ),
          (
            name: 'a failure keeps the switches, and says so among them',
            platform: SettingsPlatform.ios,
            load: SettingsLoad.failed,
            openWebUi: true,
            models: const [],
            settings: const AppSettings(),
            rows: [
              ['message-actions'],
              _messageField,
              _replies,
              ['chats-error'],
              _advanced,
            ],
          ),
          (
            name: 'an Open WebUI account has quick actions and prompts',
            platform: SettingsPlatform.ios,
            load: SettingsLoad.ready,
            openWebUi: true,
            models: const [_plain],
            settings: const AppSettings(),
            rows: [
              ['default-model', 'quick-pills', 'message-actions'],
              _messageField,
              _replies,
              ['advanced-prompt-overrides'],
              _advanced,
            ],
          ),
          (
            name: 'any other backend, or none, has neither',
            platform: SettingsPlatform.ios,
            load: SettingsLoad.ready,
            openWebUi: false,
            models: const [_plain],
            settings: const AppSettings(),
            rows: [
              ['default-model', 'message-actions'],
              _messageField,
              _replies,
              _advanced,
            ],
          ),
          (
            name: 'an OpenRouter image model adds its default',
            platform: SettingsPlatform.ios,
            load: SettingsLoad.ready,
            openWebUi: false,
            models: const [_plain, _openRouterImages],
            settings: const AppSettings(),
            rows: [
              [
                'default-model',
                'default-image-generation-model',
                'message-actions',
              ],
              _messageField,
              _replies,
              _advanced,
            ],
          ),
          (
            name: 'Android adds the assistant choice',
            platform: SettingsPlatform.android,
            load: SettingsLoad.ready,
            openWebUi: false,
            models: const [],
            settings: const AppSettings(),
            rows: [
              ['default-model', 'message-actions'],
              _messageField,
              _replies,
              ['android-assistant-trigger'],
              _advanced,
            ],
          ),
          (
            name: 'Android keeps the assistant choice beside a failure',
            platform: SettingsPlatform.android,
            load: SettingsLoad.failed,
            openWebUi: false,
            models: const [],
            settings: const AppSettings(),
            rows: [
              ['message-actions'],
              _messageField,
              _replies,
              ['android-assistant-trigger'],
              ['chats-error'],
              _advanced,
            ],
          ),
        ];
    for (final c in cases) {
      test(c.name, () {
        final page = buildChatsPage(
          _s,
          platform: c.platform,
          settings: c.settings,
          load: c.load,
          openWebUiAccount: c.openWebUi,
          models: c.models,
        );
        check(_ids(page)).deepEquals(c.rows);
        // While it waits, the one group says so under its row too.
        if (c.load == SettingsLoad.loading) {
          check(page.sections.single.footer).equals(_s.loadingShort);
        }
      });
    }

    test('each row shows the setting it changes', () {
      final page = buildChatsPage(
        _s,
        platform: SettingsPlatform.android,
        settings: const AppSettings(
          sendOnEnter: true,
          showComposerNotesButton: false,
          showModelNameInComposer: true,
          computerEnabled: false,
          temporaryChatByDefault: true,
          citationShowTitles: true,
          disableHapticsWhileStreaming: true,
          advancedFeaturesEnabled: true,
          androidAssistantTrigger: AndroidAssistantTrigger.voiceCall,
        ),
        load: SettingsLoad.ready,
        openWebUiAccount: false,
      );
      check({
        for (final section in page.sections)
          for (final row in section.rows) row.id: ?row.value,
      }).deepEquals({
        'send-on-enter': const SettingsValue.flag(true),
        'composer-notes-button': const SettingsValue.flag(false),
        'composer-model-name': const SettingsValue.flag(true),
        'computer-enabled': const SettingsValue.flag(false),
        'temporary-chat-default': const SettingsValue.flag(true),
        'citation-show-titles': const SettingsValue.flag(true),
        'disable-haptics-streaming': const SettingsValue.flag(true),
        'android-assistant-trigger': const SettingsValue.text('voiceCall'),
        'advanced-features': const SettingsValue.flag(true),
      });
      check([
        for (final option in _row(page, 'android-assistant-trigger').options)
          option.id,
      ]).deepEquals(['overlay', 'newChat', 'voiceCall']);
    });

    test('the folder new chats go to is offered where the account has '
        'folders', () {
      SettingsPage page({List<Folder> folders = const [], String? chosen}) =>
          buildChatsPage(
            _s,
            platform: SettingsPlatform.ios,
            settings: const AppSettings(),
            load: SettingsLoad.ready,
            openWebUiAccount: true,
            folders: folders,
            newChatFolder: chosen,
          );
      check(_ids(page()).expand((rows) => rows).toList())
          .not((it) => it.contains('new-chat-folder'));

      const folders = [Folder(id: 'boats', name: 'Boats')];
      final none = _row(page(folders: folders), 'new-chat-folder');
      check([for (final option in none.options) (option.id, option.label)])
          .deepEquals([('', _s.noFolder), ('boats', 'Boats')]);
      check(none.value).equals(const SettingsValue.text(''));
      check(
        _row(page(folders: folders, chosen: 'boats'), 'new-chat-folder').value,
      ).equals(const SettingsValue.text('boats'));
    });

    test('the model rows say what is chosen', () {
      SettingsPage page(AppSettings settings, {bool imageGeneration = true}) =>
          buildChatsPage(
            _s,
            platform: SettingsPlatform.ios,
            settings: settings,
            load: SettingsLoad.ready,
            openWebUiAccount: true,
            models: const [_plain, _openRouterImages],
            tools: _tools,
            filters: _filters,
            imageGeneration: imageGeneration,
          );
      String? subtitle(AppSettings settings, String row) =>
          _row(page(settings), row).subtitle;

      // The default model: none chosen, one listed, one no longer listed.
      check(subtitle(const AppSettings(), 'default-model'))
          .equals(_s.autoSelect);
      check(
        subtitle(
          const AppSettings(defaultModel: 'sample-model'),
          'default-model',
        ),
      ).equals('Sample Model');
      check(
        subtitle(const AppSettings(defaultModel: 'retired'), 'default-model'),
      ).equals(_s.directConnectionUnavailableLabel);

      // Without an Open WebUI account there is no server to choose.
      String? alone(AppSettings settings) => _row(
        buildChatsPage(
          _s,
          platform: SettingsPlatform.ios,
          settings: settings,
          load: SettingsLoad.ready,
          openWebUiAccount: false,
          models: const [_plain],
        ),
        'default-model',
      ).subtitle;
      check(alone(const AppSettings())).equals(_s.ollamaThinkingAutomatic);
      check(alone(const AppSettings(defaultModel: 'hermes:agent:default')))
          .equals(_s.directConnectionUnavailableLabel);

      check(subtitle(const AppSettings(), 'default-image-generation-model'))
          .equals(_s.openRouterDefaultImageGenerationModel);
      check(
        subtitle(
          const AppSettings(openRouterImageGenerationModel: 'studio/canvas'),
          'default-image-generation-model',
        ),
      ).equals('studio/canvas');

      // A pill no longer on offer (a tool gone from the server) is not
      // counted; a filter of the model in use is.
      check(
        subtitle(
          const AppSettings(
            quickPills: ['web', 'weather', 'gone', 'filter:polite'],
          ),
          'quick-pills',
        ),
      ).equals(_s.quickActionsSelectedCount(3));
      // Nor is Image Generation while the server has it off.
      const chosen = AppSettings(quickPills: ['web', 'image']);
      check(subtitle(chosen, 'quick-pills'))
          .equals(_s.quickActionsSelectedCount(2));
      check(_row(page(chosen, imageGeneration: false), 'quick-pills').subtitle)
          .equals(_s.quickActionsSelectedCount(1));

      // Every row that leads somewhere names the page.
      check({
        for (final section in page(const AppSettings()).sections)
          for (final row in section.rows) row.id: ?row.opens,
      }).deepEquals({
        'default-model': 'default-model',
        'default-image-generation-model': 'default-image-generation-model',
        'quick-pills': 'quick-pills',
        'message-actions': 'message-actions',
        'advanced-prompt-overrides': 'advanced-prompt-overrides',
      });
    });
  });

  group('Message Actions', () {
    final cases =
        <
          ({
            String name,
            List<String>? saved,
            List<List<String>> rows,
            List<String?> footers,
            List<String?> reorder,
          })
        >[
          (
            name: 'Automatic lists no actions',
            saved: null,
            rows: [
              ['message-actions-automatic'],
              ['message-actions-reset'],
            ],
            footers: [_s.messageActionsDescription, null],
            reorder: [null, null],
          ),
          (
            name: 'chosen actions come in their order, the rest under More',
            saved: ['regenerate', 'copy'],
            rows: [
              ['message-actions-automatic'],
              ['message-action:regenerate', 'message-action:copy'],
              [
                'message-action:tts',
                'message-action:retry-without-effort',
                'message-action:merge',
                'message-action:usage',
                'message-action:fork',
                'message-action:share',
                'message-action:delete',
              ],
              ['message-actions-reset'],
            ],
            footers: [null, _s.messageActionsDescription, null, null],
            reorder: [null, 'message-actions-reorder', null, null],
          ),
          (
            name: 'with none chosen, More explains the page',
            saved: [],
            rows: [
              ['message-actions-automatic'],
              [
                'message-action:copy',
                'message-action:tts',
                'message-action:regenerate',
                'message-action:retry-without-effort',
                'message-action:merge',
                'message-action:usage',
                'message-action:fork',
                'message-action:share',
                'message-action:delete',
              ],
              ['message-actions-reset'],
            ],
            footers: [null, _s.messageActionsDescription, null],
            reorder: [null, null, null],
          ),
          (
            name: 'an action this version no longer has is left out',
            saved: ['copy', 'retired-action'],
            rows: [
              ['message-actions-automatic'],
              ['message-action:copy'],
              [
                'message-action:tts',
                'message-action:regenerate',
                'message-action:retry-without-effort',
                'message-action:merge',
                'message-action:usage',
                'message-action:fork',
                'message-action:share',
                'message-action:delete',
              ],
              ['message-actions-reset'],
            ],
            footers: [null, _s.messageActionsDescription, null, null],
            reorder: [null, 'message-actions-reorder', null, null],
          ),
        ];
    for (final c in cases) {
      test(c.name, () {
        final page = buildMessageActionsPage(
          _s,
          AppSettings(inlineMessageActions: c.saved),
        );
        check(_ids(page)).deepEquals(c.rows);
        check([for (final section in page.sections) section.footer])
            .deepEquals(c.footers);
        check([for (final section in page.sections) section.reorderId])
            .deepEquals(c.reorder);
        check(_row(page, 'message-actions-automatic').value)
            .equals(SettingsValue.flag(c.saved == null));
        // Under Below Responses a switch is on; under More it is off.
        for (final section in page.sections) {
          for (final row in section.rows) {
            if (!row.id.startsWith('message-action:')) continue;
            check(row.value)
                .equals(SettingsValue.flag(section.reorderId != null));
          }
        }
      });
    }
  });

  group('Quick Actions', () {
    SettingsPage page(
      SettingsLoad load, {
      List<String> chosen = const [],
      List<Tool> tools = _tools,
      bool imageGeneration = true,
    }) => buildQuickPillsPage(
      _s,
      settings: AppSettings(quickPills: chosen),
      load: load,
      tools: tools,
      filters: _filters,
      imageGeneration: imageGeneration,
    );

    test('leaves image generation out while the server has it off', () {
      // Chosen before, it is nothing to clear.
      check(
        _ids(
          page(SettingsLoad.ready, chosen: ['image'], imageGeneration: false),
        ).single,
      ).deepEquals([
        'quick-pill:web',
        'quick-pill:weather',
        'quick-pill:tides',
        'quick-pill:filter:polite',
      ]);
    });

    test('waits for the tools, and says when they cannot be read', () {
      check(_ids(page(SettingsLoad.loading))).deepEquals([
        ['quick-pills-loading'],
      ]);
      check(_ids(page(SettingsLoad.failed))).deepEquals([
        ['quick-pills-error'],
      ]);
    });

    test('lists web, image, the tools and the model\'s filters', () {
      final none = page(SettingsLoad.ready);
      check(_ids(none)).deepEquals([
        [
          'quick-pill:web',
          'quick-pill:image',
          'quick-pill:weather',
          'quick-pill:tides',
          'quick-pill:filter:polite',
        ],
      ]);
      // A tool's name is the server's own.
      check(_row(none, 'quick-pill:weather').title).equals('Weather');

      // Clear is there only while something is chosen, and a chosen pill no
      // longer on offer does not count as something.
      final some = page(
        SettingsLoad.ready,
        chosen: ['tides', 'filter:polite', 'gone'],
      );
      check({for (final row in some.sections.first.rows) row.id: ?row.value})
          .deepEquals({
            'quick-pill:web': const SettingsValue.flag(false),
            'quick-pill:image': const SettingsValue.flag(false),
            'quick-pill:weather': const SettingsValue.flag(false),
            'quick-pill:tides': const SettingsValue.flag(true),
            'quick-pill:filter:polite': const SettingsValue.flag(true),
          });
      // Clear loses something, so it is in a group of its own.
      check(_ids(some).last).deepEquals(['quick-pills-clear']);
      check(_row(some, 'quick-pills-clear').destructive).isTrue();
      check(_ids(page(SettingsLoad.ready, chosen: ['gone'])).single)
          .not((ids) => ids.contains('quick-pills-clear'));
    });
  });
}
