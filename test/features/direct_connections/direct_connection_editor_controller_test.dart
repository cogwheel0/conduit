import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit/features/direct_connections/controllers/direct_connection_editor_form.dart';
import 'package:conduit/features/direct_connections/controllers/direct_connection_editor_workflow.dart';
import 'package:conduit/features/direct_connections/controllers/direct_custom_headers_controller.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/services/direct_connection_profile_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the api-key header is reserved only while the editor supplies it', () {
    final editor = _EditorHarness();
    addTearDown(editor.dispose);
    final form = editor.form..hydrate(null);
    form.setAuthentication(DirectAuthenticationMode.apiKeyHeader);
    form.apiKey.text = 'sample';
    form.headerName.text = '  Api-Key  ';
    form.headerValue.text = 'custom';
    expect(form.commitPendingCustomHeader(), isFalse);
    expect(form.headerError?.issue, DirectHeaderValidationIssue.reservedName);
    form.setAuthentication(DirectAuthenticationMode.bearer);
    expect(form.headerError, isNull);
    expect(form.commitPendingCustomHeader(), isTrue);
    expect(form.customHeaders, {'Api-Key': 'custom'});
    form.setAuthentication(DirectAuthenticationMode.apiKeyHeader);
    expect(form.headerError?.issue, DirectHeaderValidationIssue.reservedName);
    expect(form.isReadyToSubmit, isFalse);
    form.removeCustomHeader('Api-Key');
    expect(form.isReadyToSubmit, isTrue);
  });

  test('form owns provider transitions and profile creation', () {
    final editor = _EditorHarness();
    addTearDown(editor.dispose);
    editor.form.hydrate(null);

    editor.form.selectProviderPreset(
      kOllamaAdapterKey,
      ollamaDefaultName: 'Ollama Cloud',
      openRouterDefaultName: 'OpenRouter',
    );

    check(editor.form.adapterKey).equals(kOllamaAdapterKey);
    check(editor.form.name.text).equals('Ollama Cloud');
    check(editor.form.baseUrl.text).equals('https://ollama.com');

    editor.form.setAuthentication(DirectAuthenticationMode.none);
    final result = editor.form.buildDraft(
      validateFields: true,
      openWebUiFallbackName: 'Open WebUI connection',
    );

    check(result.errors.hasAny).isFalse();
    check(result.profile).isNotNull();
    check(result.profile!.adapterKey).equals(kOllamaAdapterKey);
  });

  test(
    'a new OpenAI connection starts on Responses until a mode is picked',
    () {
      final editor = _EditorHarness();
      addTearDown(editor.dispose);
      final form = editor.form;
      form.hydrate(null);
      form.apiKey.text = 'sk-test';

      check(form.openAiApiMode).equals(DirectOpenAiApiMode.responses);
      final result = form.buildDraft(
        validateFields: true,
        openWebUiFallbackName: 'Open WebUI connection',
      );
      check(result.profile?.openAiApiMode)
          .equals(DirectOpenAiApiMode.responses);

      form.baseUrl.text = 'http://localhost:1234/v1';
      check(form.openAiApiMode).equals(DirectOpenAiApiMode.chatCompletions);
      form.baseUrl.text = 'https://api.openai.com/v1';
      check(form.openAiApiMode).equals(DirectOpenAiApiMode.responses);

      void preset(String value) => form.selectProviderPreset(
        value,
        ollamaDefaultName: 'Ollama Cloud',
        openRouterDefaultName: 'OpenRouter',
      );
      preset(kOpenRouterProviderPreset);
      check(form.openAiApiMode).equals(DirectOpenAiApiMode.chatCompletions);
      preset(kOpenAiCompatibleAdapterKey);
      check(form.openAiApiMode).equals(DirectOpenAiApiMode.responses);

      form.setOpenAiApiMode(DirectOpenAiApiMode.chatCompletions);
      form.baseUrl.text = 'https://eu.api.openai.com/v1';
      check(form.openAiApiMode).equals(DirectOpenAiApiMode.chatCompletions);
    },
  );

  test('a saved OpenAI connection keeps its API mode', () {
    final editor = _EditorHarness(isNew: false);
    addTearDown(editor.dispose);
    editor.form.hydrate(
      DirectConnectionProfile(
        id: 'profile',
        name: 'OpenAI',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://api.openai.com/v1',
      ),
    );
    editor.form.baseUrl.text = 'https://eu.api.openai.com/v1';

    check(editor.form.openAiApiMode)
        .equals(DirectOpenAiApiMode.chatCompletions);
  });

  test('draft validation returns typed field issues', () {
    final editor = _EditorHarness();
    addTearDown(editor.dispose);
    editor.form.hydrate(null);
    editor.form.name.clear();
    editor.form.baseUrl.text = 'not a URL';

    final result = editor.form.buildDraft(
      validateFields: true,
      openWebUiFallbackName: 'Open WebUI connection',
    );

    check(result.profile).isNull();
    check(result.errors.name).equals(DirectDraftValidationIssue.nameRequired);
    check(result.errors.url).equals(DirectDraftValidationIssue.invalidUrl);
    check(result.errors.apiKey)
        .equals(DirectDraftValidationIssue.apiKeyRequired);
  });

  test('custom-header validation is typed and case-insensitive', () {
    final editor = _EditorHarness();
    addTearDown(editor.dispose);

    editor.form.headerName.text = 'Authorization';
    check(editor.form.addCustomHeader()).isFalse();
    check(editor.form.headerError?.issue)
        .equals(DirectHeaderValidationIssue.reservedName);

    editor.form.headerName.text = 'X-Tenant';
    editor.form.headerValue.text = 'one';
    check(editor.form.addCustomHeader()).isTrue();
    editor.form.headerName.text = 'x-tenant';
    editor.form.headerValue.text = 'two';
    check(editor.form.addCustomHeader()).isFalse();
    check(editor.form.headerError?.issue)
        .equals(DirectHeaderValidationIssue.duplicateName);
  });

  test('custom-header validation publishes only through the owning form', () {
    final editor = _EditorHarness();
    addTearDown(editor.dispose);
    var formNotifications = 0;
    editor.form.addListener(() => formNotifications++);

    editor.form.headerName.text = 'Authorization';
    formNotifications = 0;
    check(editor.form.addCustomHeader()).isFalse();
    check(formNotifications).equals(2);
    check(editor.form.headerError).isNotNull();

    formNotifications = 0;
    editor.form.headerName.text = 'X-Tenant';
    check(editor.form.headerError).isNull();
    check(formNotifications).equals(1);
  });

  test('a moved connection leaves its saved headers and asks for its key', () {
    final editor = _EditorHarness(isNew: false);
    addTearDown(editor.dispose);
    final form = editor.form;
    DirectConnectionProfile? draft() => form
        .buildDraft(validateFields: true, openWebUiFallbackName: 'Provider')
        .profile;
    form.hydrate(
      DirectConnectionProfile(
        id: 'profile',
        name: 'Provider',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'https://old.example/v1',
        apiKey: 'old-key',
        customHeaders: {'X-Tenant': 'secret'},
      ),
    );
    form.baseUrl.text = 'https://new.example/v1';
    check(form.headers.notSent).deepEquals(['X-Tenant']);
    check(draft()).isNull();

    // Choosing no sign-in answers for the key, whose field is then hidden.
    form.setAuthentication(DirectAuthenticationMode.none);
    check(draft()!.customHeaders).isEmpty();
    check(draft()!.apiKey ?? '').isEmpty();

    form.headerName.text = 'X-Tenant';
    form.headerValue.text = 'secret';
    check(form.addCustomHeader()).isTrue();
    check(form.headers.notSent).isEmpty();
    check(draft()!.customHeaders).deepEquals({'X-Tenant': 'secret'});
  });

  test('asks once for each server that gets a key unencrypted', () async {
    final editor = _EditorHarness(isNew: false);
    addTearDown(editor.dispose);
    final form = editor.form;
    form.hydrate(
      DirectConnectionProfile(
        id: 'profile',
        name: 'Provider',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'http://192.168.1.5:8080/v1',
        apiKey: 'old-key',
      ),
    );
    var asked = 0;
    Future<bool> may({bool agree = true}) =>
        editor.workflow.mayUsePlainHttp(messages: _messages, () async {
          asked++;
          return agree;
        });

    check(await may()).isTrue();
    check(asked, because: 'it is saved for this server').equals(0);

    form.baseUrl.text = 'http://box.example/v1';
    check(await may()).isTrue();
    check(asked, because: 'without its key the draft is refused').equals(0);
    form.apiKey.text = 'new-key';
    check(await may(agree: false)).isFalse();
    check(await may()).isTrue();
    form.baseUrl.text = 'http://box.example/other';
    check(await may()).isTrue();
    check(asked, because: 'agreed for this server').equals(2);
    form.baseUrl.text = 'http://den.example/v1';
    check(await may()).isTrue();
    form.baseUrl.text = 'http://box.example/v1';
    check(await may()).isTrue();
    check(asked, because: 'both are remembered').equals(3);

    for (final url in ['https://box.example', 'http://localhost:1234/v1']) {
      form.baseUrl.text = url;
      check(await may()).isTrue();
    }
    form.baseUrl.text = 'http://10.0.0.7/v1';
    form.setAuthentication(DirectAuthenticationMode.none);
    check(await may()).isTrue();
    check(asked, because: 'nothing secret goes there').equals(3);
  });

  test('a saved key of spaces is no consent to send a real one', () async {
    final editor = _EditorHarness(isNew: false);
    addTearDown(editor.dispose);
    editor.form.hydrate(
      DirectConnectionProfile(
        id: 'profile',
        name: 'Provider',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'http://box.example/v1',
        apiKey: '  ',
      ),
    );
    editor.form.apiKey.text = 'new-key';
    var asked = false;
    await editor.workflow.mayUsePlainHttp(
      messages: _messages,
      () async => asked = true,
    );
    check(asked).isTrue();
  });

  test('a saved address that cannot be read keeps its headers from others', () {
    final editor = _EditorHarness(isNew: false);
    addTearDown(editor.dispose);
    editor.form.hydrate(
      DirectConnectionProfile(
        id: 'profile',
        name: 'Provider',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'not an address',
        customHeaders: {'X-Tenant': 'secret'},
      ),
    );
    check(editor.form.headers.notSent).isEmpty();
    editor.form.baseUrl.text = 'https://new.example/v1';
    check(editor.form.headers.notSent).deepEquals(['X-Tenant']);
  });

  test(
    'editor workflow admits one operation and resets stale feedback',
    () async {
      final probe = Completer<DirectConnectionProbe>();
      final target = _FakeDirectConnectionEditorTarget(
        probeHandler: (_) => probe.future,
      );
      final editor = _EditorHarness(target: target);
      addTearDown(editor.dispose);
      editor.form.hydrate(null);
      editor.form.setAuthentication(DirectAuthenticationMode.none);

      final testFuture = editor.workflow.testConnection(
        messages: _messages,
      );
      check(editor.workflow.state.operation)
          .equals(DirectEditorOperation.testing);

      final concurrentSave = await editor.workflow.save(
        messages: _messages,
      );
      check(concurrentSave.outcome).equals(DirectEditorActionOutcome.cancelled);

      probe.complete(const DirectConnectionProbe(reachable: false));
      final testResult = await testFuture;
      check(testResult.outcome).equals(DirectEditorActionOutcome.unreachable);
      check(editor.workflow.state.operation).equals(DirectEditorOperation.idle);
      check(editor.workflow.state.attempt.isVisible).isTrue();

      editor.form.name.text = 'Updated provider';
      check(editor.workflow.state.operationError).isNull();
      check(editor.workflow.state.attempt.isVisible).isFalse();
    },
  );

  test('save workflow validates and delegates persistence', () async {
    final target = _FakeDirectConnectionEditorTarget();
    final editor = _EditorHarness(target: target);
    addTearDown(editor.dispose);
    editor.form.hydrate(null);
    editor.form.setAuthentication(DirectAuthenticationMode.none);

    final result = await editor.workflow.save(
      messages: _messages,
    );

    check(result.outcome).equals(DirectEditorActionOutcome.succeeded);
    check(target.savedProfile).isNotNull();
    check(target.savedProfile!.name).equals('My provider');
    check(target.savedIntent).isNotNull();
    check(target.savedIntent!.authentication)
        .equals(DirectAuthenticationMode.none);
  });

  test('owner identity is captured once and includes auth epoch identity', () {
    final editor = _EditorHarness(
      source: DirectConnectionEditorSource.openWebUi,
    );
    addTearDown(editor.dispose);
    final epoch = Object();

    editor.workflow.captureOwner(
      serverId: 'server',
      accountId: 'account',
      authEpoch: epoch,
    );
    editor.workflow.captureOwner(
      serverId: 'replacement',
      accountId: 'replacement',
      authEpoch: Object(),
    );

    check(
      editor.workflow.ownerMatches(
        serverId: 'server',
        accountId: 'account',
        authEpoch: epoch,
      ),
    ).isTrue();
    check(
      editor.workflow.ownerMatches(
        serverId: 'server',
        accountId: 'account',
        authEpoch: Object(),
      ),
    ).isFalse();
  });

  test(
    'workflow publishes form and workflow state through one notifier',
    () async {
      final editor = _EditorHarness(
        source: DirectConnectionEditorSource.openWebUi,
      );
      addTearDown(editor.dispose);
      final epoch = Object();
      var notifications = 0;
      editor.workflow.addListener(() => notifications++);

      editor.workflow.hydrate(null);
      editor.workflow.captureOwner(
        serverId: 'server',
        accountId: 'account',
        authEpoch: epoch,
      );
      check(editor.workflow.state.hydrated).isTrue();
      check(editor.workflow.state.owner).isNotNull();
      check(notifications).equals(2);
      editor.form.name.text = 'Updated provider';
      check(notifications).equals(3);
    },
  );

  test(
    'disposed local editor ignores a late compare-and-swap conflict',
    () async {
      final save = Completer<void>();
      final target = _FakeDirectConnectionEditorTarget(
        saveHandler: (_) => save.future,
      );
      final editor = _EditorHarness(target: target);
      editor.form.hydrate(null);
      editor.form.setAuthentication(DirectAuthenticationMode.none);

      final result = editor.workflow.save(
        messages: _messages,
      );
      await Future<void>.delayed(Duration.zero);
      editor.dispose();
      save.completeError(
        DirectConnectionProfileConflictException(currentProfiles: const []),
      );

      check((await result).outcome)
          .equals(DirectEditorActionOutcome.unavailable);
    },
  );
}

final class _EditorHarness {
  _EditorHarness({
    DirectConnectionEditorSource source = DirectConnectionEditorSource.local,
    bool isNew = true,
    _FakeDirectConnectionEditorTarget? target,
  }) {
    final mode =
        target?.mode ??
        (isNew
            ? DirectConnectionEditorMode.create(source: source)
            : DirectConnectionEditorMode.edit(
                profileId: 'existing-profile',
                source: source,
              ));
    this.target = target ?? _FakeDirectConnectionEditorTarget(mode: mode);
    workflow = DirectConnectionEditorWorkflow(gateway: this.target);
    form = workflow.form;
  }

  late final _FakeDirectConnectionEditorTarget target;
  late final DirectConnectionEditorForm form;
  late final DirectConnectionEditorWorkflow workflow;

  void dispose() {
    workflow.dispose();
  }
}

const _messages = DirectEditorMessages(
  openWebUiFallbackName: 'Open WebUI connection',
  connecting: 'Connecting',
  reachFailed: 'Connection failed',
  tailscaleAlwaysNotConnected: 'Tailscale is not connected',
  tailscaleAlwaysNotInBuild: 'Tailscale is not in this build',
  tailscaleAlwaysNoRoute: 'no route',
  tailscaleNotAllowed: 'not allowed',
  savedServersUnread: 'the list could not be read',
  saveConflict: 'Save conflict',
  saveFailed: 'Save failed',
  unavailable: 'Unavailable',
  probeMessage: _probeMessage,
);

String _probeMessage(DirectConnectionProbe probe) =>
    probe.reachable ? 'Connected' : 'Connection failed';

final class _FakeDirectConnectionEditorTarget
    implements DirectConnectionEditorGateway {
  _FakeDirectConnectionEditorTarget({
    this.mode = const DirectConnectionEditorMode.create(),
    this.probeHandler,
    this.saveHandler,
  });

  @override
  final DirectConnectionEditorMode mode;
  @override
  DirectConnectionEditorPolicy get policy => mode.policy;
  @override
  DirectEditorLoadState get resourceState => const DirectEditorLoadData(
    DirectEditorResource(availability: DirectEditorResourceAvailability.ready),
  );
  final Future<DirectConnectionProbe> Function(DirectConnectionProfile)?
  probeHandler;
  final Future<void> Function(DirectEditorSaveIntent)? saveHandler;
  DirectConnectionProfile? savedProfile;
  DirectEditorSaveIntent? savedIntent;

  @override
  DirectEditorResourceSubscription subscribe(
    DirectEditorResourceListener listener, {
    bool fireImmediately = false,
  }) {
    if (fireImmediately) listener(resourceState);
    return const _FakeDirectEditorResourceSubscription();
  }

  @override
  Future<void> reload() async {}

  @override
  void hydrate(DirectEditorResource resource) {}

  @override
  bool refreshBaseline(DirectEditorResource resource) => false;

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) =>
      probeHandler?.call(profile) ??
      Future.value(const DirectConnectionProbe(reachable: true));

  @override
  Future<void> save(DirectEditorSaveIntent intent) async {
    savedIntent = intent;
    savedProfile = intent.draft;
    await saveHandler?.call(intent);
  }

  @override
  bool ownerIsCurrent(DirectEditorOwner? owner) => true;

  @override
  Future<void> delete(DirectEditorDeleteIntent intent) async {}
}

final class _FakeDirectEditorResourceSubscription
    implements DirectEditorResourceSubscription {
  const _FakeDirectEditorResourceSubscription();

  @override
  void close() {}
}
