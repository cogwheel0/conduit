import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/chat/utils/chat_share_url.dart';
import 'package:conduit_core/features/chat/views/chat_page_rules.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_prompts.dart';
import 'package:conduit_core/features/librechat/models/librechat_share.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

void main() {
  final file = jsonDecode(
    File('test/fixtures/librechat_actions.json').readAsStringSync(),
  ) as _Json;
  void cases(String group, Object? Function(_Json) run) {
    for (final (i, c) in (file[group] as List).cast<_Json>().indexed) {
      test('$group $i', () => expect(run(c), c['expected']));
    }
  }

  cases('memories', (c) {
    final draft = LibreChatMemoryDraft(
      originalKey: c['originalKey'] as String?,
      key: c['key'] as String,
      value: c['value'] as String,
    );
    return {
      'key': draft.key,
      'value': draft.value,
      'missing': draft.missingKey,
      'valid': draft.validKey,
      'newKey': draft.newKey,
    };
  });
  cases(
    'owners',
    (c) => ownsLibreChatMemories(
      openedFor: c['openedFor'] as String?,
      active: c['active'] as String?,
      primary: c['primary'] == true,
    ),
  );
  cases('rights', (c) {
    final capabilities = LibreChatCapabilities.from(
      startupConfig: c['config'] as _Json? ?? {},
      permissions: c['permissions'] as _Json,
      endpoints: {},
    );
    final rights = capabilities.memoryActions;
    final rows = chatShareSheetRows(
      unavailable: false,
      linked: c['linked'] == true,
      canPublish: capabilities.sharedLinks,
      audienceOffered: false,
    );
    return {
      'memory': [
        if (rights.create) 'create',
        if (rights.edit) 'edit',
        if (rights.toggle) 'toggle',
      ],
      'share': rows.map((row) => row.name).toList(),
    };
  });
  final catalog = file['catalog'] as _Json;
  cases('presets', (c) {
    final models = libreChatCatalog(
      startupConfig: c['config'] as _Json,
      endpoints: catalog['endpoints'] as _Json,
      models: (catalog['models'] as _Json).map(
        (key, value) => MapEntry(key, (value as List).cast<String>()),
      ),
      agents: (catalog['agents'] as List).cast<_Json>(),
    );
    return models.map((model) {
      final section = libreChatModelSection(model)!;
      final target = libreChatTargetOf(model)!;
      return {
        'id': model.id,
        'group': section.label,
        'order': section.order,
        'parameters': target.turnParameters,
      };
    }).toList();
  });
  cases('lookups', (c) {
    final result = libreChatShareLookup(
      stored: c['stored'] as String?,
      answer: c['answer'] as String?,
    );
    return {'id': result.shareId, 'confirmed': result.confirmed};
  });
  cases('links', (c) {
    final server = libreChatSharedLink(c['server'] as _Json);
    final plan = libreChatPublish(shown: c['shown'] as String?, server: server);
    return {
      'publish': plan.action.name,
      'snapshotFiles': plan.snapshotFiles,
      'revokeId': server?.shareId,
    };
  });
  cases('urls', (c) {
    try {
      return buildLibreChatShareUrl(
        baseUrl: c['base'] as String,
        shareId: c['id'] as String,
      );
    } on FormatException {
      return null;
    }
  });
}
