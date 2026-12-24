import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

class _Selection extends SelectedModel {
  @override
  Model? build() => null;
}

class _OpenChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

void main() {
  final file = jsonDecode(
    File('test/fixtures/librechat_selection.json').readAsStringSync(),
  ) as _Json;
  void cases(String group, Object? Function(_Json) run) {
    for (final (i, c) in (file[group] as List).cast<_Json>().indexed) {
      test('$group $i', () => expect(run(c), c['expected']));
    }
  }

  final catalog = file['catalog'] as _Json;
  final endpoint = catalog['endpoint'] as String;
  final models = libreChatCatalog(
    startupConfig: const {},
    endpoints: {
      endpoint: {'type': 'custom'},
    },
    models: {endpoint: (catalog['models'] as List).cast<String>()},
  );
  final entries = {
    'web': const Model(id: 'web', name: 'Web'),
    for (final model in models) libreChatTargetOf(model)!.model!: model,
  };
  final aliases = {
    ...entries,
    'lookalike': Model.fromJson(models.first.toJson()),
  };
  String? id(Object? alias) => aliases[alias]?.id ?? alias as String?;
  String? label(String? id) =>
      entries.entries.where((e) => e.value.id == id).firstOrNull?.key ?? id;
  Conversation? chat(_Json c) {
    if (c['chat'] == null) return null;
    final time = DateTime.utc(2028);
    return withChatStorageProvenance(
      Conversation(
        id: c['temporary'] == true ? 'local:c' : 'c',
        title: 'Lagoon',
        createdAt: time,
        updatedAt: time,
        model: c['saved'] == null ? null : ' ${id(c['saved'])} ',
        userId: c['owner'] as String?,
      ),
      ChatStorageKind.values.byName(c['chat'] as String),
    );
  }

  test('a late model pick cannot follow a LibreChat account switch', () {
    var account = 'a';
    final container = ProviderContainer(
      overrides: [
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.libreChat,
        ),
        activeLibreChatAccountProvider.overrideWith(
          (ref) => LibreChatAccount(
            id: account,
            userId: account,
            server: const LibreChatServer(baseUrl: 'https://lagoon.example'),
          ),
        ),
        activeConversationProvider.overrideWith(_OpenChat.new),
        selectedModelProvider.overrideWith(_Selection.new),
        apiServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    final target = captureChatModelPickTarget(container);
    account = 'b';
    container.invalidate(activeLibreChatAccountProvider);
    expect(
      applyChatModelPick(container, models.first, target: target),
      isFalse,
    );
    expect(container.read(isManualModelSelectionProvider), isFalse);
    expect(container.read(selectedModelProvider), isNull);
    expect(
      applyChatModelPick(
        container,
        models.last,
        target: captureChatModelPickTarget(container),
      ),
      isTrue,
    );
    expect(container.read(isManualModelSelectionProvider), isTrue);
    expect(container.read(selectedModelProvider), same(models.last));
  });

  cases('selection', (c) {
    final current = aliases[c['current']];
    final available = [
      for (final alias in c['available'] as List? ?? entries.keys)
        aliases[alias]!,
    ];
    final preference = accountlessDefaultModelId(
      current: current,
      manual: c['manual'] == true,
      open: chat(c),
      configured: id(c['configured']),
    );
    final selected = accountlessSelection(
      models: available,
      current: current,
      preferredBackend: PreferredBackend.libreChat,
      preferredModelId: preference,
    );
    final unpicked = automaticModelAmong(
      available,
      preferred: PreferredBackend.libreChat,
      openWebUiAccount: false,
      openWebUiListRead: false,
    );
    return {
      'preference': label(preference),
      'selected': label(selected?.id),
      'unpicked': label(unpicked?.id),
    };
  });
  cases('picks', (c) {
    final open = chat(c);
    final picker = chatPickerModels(open, entries.values.toList());
    return {
      'picker': [for (final model in picker) label(model.id)],
      'mentions': chatModelMentionsAvailable(open, aliases[c['selected']]),
      'persist':
          open != null &&
          chatModelPickPersists(
            open,
            entries[c['pick']]!,
            c['viewer'] as String?,
          ),
    };
  });
  cases('menu', (c) {
    final menu = libreChatConversationMenu(
      readOnly: c['readOnly'] == true,
      temporary: c['temporary'] == true,
      online: c['online'] == true,
      sharedLinks: c['sharedLinks'] == true,
      shareId: c['shareId'] as String?,
    );
    return [
      if (menu.share) 'share',
      if (menu.duplicate) 'duplicate',
      if (menu.move) 'move',
      if (menu.markUnread) 'markUnread',
      if (menu.generateTitle) 'generateTitle',
      if (menu.export) 'export',
      if (menu.tags) 'tags',
    ];
  });
  cases('transitions', (c) {
    final changed = libreChatActionAccountChanged(
      openedFor: c['openedFor'] as String?,
      active: c['active'] as String?,
    );
    return {
      'accountChanged': changed,
      'openCopy': chatCopyMayOpen(
        sameAccount: !changed,
        startedSelection: c['start'] as int,
        currentSelection: c['now'] as int,
        forkSource: c['forkSource'] as String?,
        active: c['open'] as String?,
      ),
    };
  });
}
