import 'dart:convert';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/prompt.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Filling a prompt in. The parsing is the core's and tested
/// there; what is tested here is the exchange: ask once per field, answer
/// with what was given, and let the window supply the clipboard.
void main() {
  late ProviderContainer container;
  setUp(() => container = ProviderContainer());
  tearDown(() => container.dispose());

  PromptsService serviceWith(List<Prompt> prompts) =>
      PromptsService(container, fetch: () async => prompts);

  const plain = Prompt(command: '/hello', title: 'Hello', content: 'Hi there');
  const withInputs = Prompt(
    command: '/standup',
    title: 'Stand-up',
    content:
        'Team {{team | select:options=["Platform","Mobile"]:required=true}}, '
        'blockers: {{blockers | textarea:placeholder=None}}. '
        'Again, {{team}}.',
  );
  const withClipboard = Prompt(
    command: '/explain',
    title: 'Explain',
    content: 'Explain this: {{CLIPBOARD}}',
  );

  test('lists commands, and says which ones read the clipboard', () async {
    final list = await serviceWith(<Prompt>[plain, withClipboard]).list();
    expect(list.prompts.map((p) => p.command), <String>['/hello', '/explain']);
    expect(list.prompts.map((p) => p.usesClipboard), <bool>[false, true]);
  });

  // Each window has a chat and a model of its own. A Hermes chat's own
  // commands are `hermes.catalog`'s.
  for (final kind in [
    PrimaryAccountKind.openWebUi,
    PrimaryAccountKind.libreChat,
  ]) {
    for (final selected in [
      hermesSyntheticModel(),
      const Model(id: 'heron', name: 'Heron'),
      null,
    ]) {
      test("are the ${kind.name} account's, while the app has "
          '${selected?.name ?? 'no model'} selected in another chat', () async {
        container = ProviderContainer(
          overrides: [
            selectedModelProvider.overrideWithValue(selected),
            primaryAccountKindProvider.overrideWithValue(kind),
            libreChatApiServiceProvider.overrideWithValue(_LibreChat().api),
            libreChatCapabilitiesProvider.overrideWith(
              (ref) async => const LibreChatCapabilities(prompts: true),
            ),
          ],
        );
        final service = serviceWith(<Prompt>[plain]);
        final libreChat = kind == PrimaryAccountKind.libreChat;
        final list = await service.list();
        expect(list.prompts.map((p) => p.command), [
          libreChat ? '/tides' : '/hello',
        ]);
        final rendered = await service.render(
          RenderPrompt(command: list.prompts.single.command),
        );
        expect(rendered.content, libreChat ? 'When is high tide?' : 'Hi there');
      });
    }
  }

  test("a LibreChat account that may use no prompts lists none, and doesn't "
      'ask for them', () async {
    final server = _LibreChat();
    container = ProviderContainer(
      overrides: [
        selectedModelProvider.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.libreChat,
        ),
        libreChatApiServiceProvider.overrideWithValue(server.api),
        libreChatCapabilitiesProvider.overrideWith(
          (ref) async => LibreChatCapabilities.minimal,
        ),
      ],
    );
    expect((await PromptsService(container).list()).prompts, isEmpty);
    expect(server.asked, 0);
  });

  test('a prompt without variables is final at once', () async {
    final rendered = await serviceWith(<Prompt>[plain])
        .render(const RenderPrompt(command: '/hello'));
    expect(rendered.content, 'Hi there');
    expect(rendered.inputs, isEmpty);
  });

  test('asks for each field once, then fills every use of it', () async {
    final service = serviceWith(<Prompt>[withInputs]);
    final asked = await service.render(const RenderPrompt(command: '/standup'));
    expect(asked.inputs.map((i) => i.name), <String>['team', 'blockers']);
    final team = asked.inputs.first;
    expect(team.type, 'select');
    expect(team.options, <String>['Platform', 'Mobile']);
    expect(team.required, isTrue);
    expect(asked.inputs.last.placeholder, 'None');

    final answered = await service.render(
      const RenderPrompt(
        command: '/standup',
        values: <String, String>{'team': 'Mobile', 'blockers': 'none'},
      ),
    );
    expect(answered.inputs, isEmpty);
    expect(answered.content, 'Team Mobile, blockers: none. Again, Mobile.');
  });

  test('the clipboard is what the window sent', () async {
    final rendered = await serviceWith(<Prompt>[withClipboard])
        .render(const RenderPrompt(command: '/explain', clipboard: 'x = 1'));
    expect(rendered.content, 'Explain this: x = 1');
  });

  test('an account without a name is User to the model, by no address or user '
      'name', () async {
    container = ProviderContainer(
      overrides: [
        authStateManagerProvider.overrideWith(_Nameless.new),
      ],
    );
    await container.read(authStateManagerProvider.future);
    const prompt = Prompt(
      command: '/letter',
      title: 'Letter',
      content: 'Signed, {{USER_NAME}}.',
    );
    final rendered = await serviceWith(<Prompt>[prompt])
        .render(const RenderPrompt(command: '/letter'));
    expect(rendered.content, 'Signed, User.');
  });

  test('an unknown command is not found', () async {
    expect(
      serviceWith(<Prompt>[plain]).render(const RenderPrompt(command: '/nope')),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
  });
}

final class _Nameless extends AuthStateManager {
  @override
  Future<AuthState> build() async => const AuthState(
    status: AuthStatus.authenticated,
    token: 'token',
    user: User(
      id: 'u1',
      username: 'robin',
      email: 'robin@example.test',
      role: 'user',
    ),
  );
}

/// A LibreChat server with one prompt.
final class _LibreChat implements HttpClientAdapter {
  int asked = 0;

  LibreChatApiService get api => LibreChatApiService(
    LibreChatHttpClient(
      server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
      adapter: this,
    ),
  );

  @override
  Future<ResponseBody> fetch(options, stream, cancel) async {
    expect(options.path, '/api/prompts/all');
    asked++;
    return ResponseBody.fromString(
      jsonEncode([
        {
          '_id': 'group-1',
          'name': 'Tides',
          'productionPrompt': {'prompt': 'When is high tide?'},
        },
      ]),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
