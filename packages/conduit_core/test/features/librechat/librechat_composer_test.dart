import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_prompt_form.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

List<Tool> _rows(LibreChatComposerOptions options) => options.tools(
  webSearchLabel: 'Web',
  codeLabel: 'Code',
  fileSearchLabel: 'Files',
  fileSearchDescription: 'Look in files',
  connectDescription: 'Connect',
  serverDescription: 'Tools',
);

void main() {
  final file = jsonDecode(
    File('test/fixtures/librechat_composer.json').readAsStringSync(),
  ) as _Json;
  final catalog = libreChatCatalog(
    startupConfig: const {
      'modelSpecs': {
        'list': [
          {
            'name': 'Night',
            'preset': {'endpoint': 'Sky', 'model': 'Moon'},
          },
        ],
      },
    },
    endpoints: const {
      'agents': <String, dynamic>{},
      'Sky': <String, dynamic>{},
    },
    models: const {
      'Sky': ['Moon'],
    },
    agents: const [
      {'id': 'star', 'name': 'Star'},
    ],
  );
  for (final c in (file['targets'] as List).cast<_Json>()) {
    test('composer ${c['target']} ${c['allow']}', () async {
      final allowed = c['allow'] as List;
      final model = c['target'] == 'none'
          ? null
          : catalog.singleWhere(
              (model) => libreChatTargetOf(model)?.kind.name == c['target'],
            );
      final options = await libreChatComposerOptionsFor(
        model,
        capabilities: () async => LibreChatCapabilities(
          webSearch: allowed.contains('web'),
          codeInterpreter: allowed.contains('code'),
          fileSearch: allowed.contains('files'),
          prompts: allowed.contains('prompts'),
        ),
        api: () => null,
      );
      check(options.prompts).equals(c['prompts'] as bool);
      check(_rows(options).map((row) => row.id).toList()).deepEquals(c['ids']);
    });
  }
  test('MCP tool menu and connection actions', () {
    final c = file['mcp'] as _Json;
    final options = LibreChatComposerOptions(
      webSearch: true,
      mcpServers: libreChatMcpServerOptions(
        servers: c['servers'] as _Json,
        status: c['status'] as _Json,
        settings: c['settings'] as _Json,
      ),
    );
    final rows = _rows(options);
    final ids = rows.map((row) => row.id).toList();
    check(ids).deepEquals(c['ids']);
    check(ids.where(options.needsConnection).toList()).deepEquals(c['connect']);
    check([
      for (final row in rows)
        if (row.meta?['libreChatNeedsConnection'] == true) row.id,
    ]).deepEquals(c['connect']);
  });

  for (final (i, c) in (file['forms'] as List).cast<_Json>().indexed) {
    test('prompt form $i', () {
      final form = LibreChatPromptForm(c['input'] as String);
      check([
        for (final field in form.fields)
          {
            'name': field.name,
            'options': field.options,
            'default': ?field.defaultValue,
            'hint': ?field.placeholder,
          },
      ]).deepEquals(c['fields']);
      check(
        form.fill(
          (c['answers'] as _Json).cast<String, String>(),
          userName: c['user'] as String?,
        ),
      ).equals(c['filled'] as String);
    });
  }
}
