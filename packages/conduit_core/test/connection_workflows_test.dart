import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_workflow.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/hermes/controllers/hermes_connection_workflow.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_contract.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

typedef _Case = Map<String, dynamic>;

void main() {
  group('a probe refused for a server set to Always', _refusedProbes);
  final cases = jsonDecode(
    File('test/fixtures/connection_workflows.json').readAsStringSync(),
  ) as _Case;
  for (final row in (cases['direct'] as List).cast<_Case>()) {
    test('Direct ${row["action"]} ${row["outcome"]}', () async {
      final host = _DirectHost(row);
      final editor = _Direct(host);
      addTearDown(editor.close);
      final messages = DirectEditorMessages(
        openWebUiFallbackName: '',
        connecting: '',
        reachFailed: '',
        tailscaleAlwaysNotConnected: '',
        tailscaleAlwaysNotInBuild: '',
        tailscaleAlwaysNoRoute: '',
        tailscaleNotAllowed: '',
        savedServersUnread: '',
        saveConflict: '',
        saveFailed: '',
        unavailable: '',
        probeMessage: (_) => '',
      );
      final result = await switch (row['action']) {
        'connectAndSave' => editor.connectAndSave(
          messages: messages,
        ),
        'save' => editor.save(
          messages: messages,
        ),
        'delete' => editor.delete(
          messages: messages,
          confirmDelete: (_) async {
            host.events.add('confirm');
            host.current = row['ownerChanged'] != true;
            return row['confirm'] as bool;
          },
        ),
        _ => throw StateError('unknown action'),
      };
      expect(host.events, row['events']);
      expect(result.outcome.name, row['outcome']);
      expect(editor.state.isBusy, isFalse);
    });
  }
  for (final row in (cases['hermes'] as List).cast<_Case>()) {
    test(
      'Hermes ${row["action"]} ${row["events"]} ${row["failure"] ?? row["outcome"]}',
      () async {
        final host = _HermesHost(row);
        final editor = host.editor = _Hermes(host);
        addTearDown(editor.close);
        const messages = HermesConnectionMessages(
          connecting: '',
          connected: '',
          saved: '',
          unreachable: '',
          tailscaleAlwaysNotConnected: '',
          tailscaleAlwaysNotInBuild: '',
          tailscaleAlwaysNoRoute: '',
          tailscaleNotAllowed: '',
          savedServersUnread: '',
          persistenceFailed: '',
          activationFailed: '',
        );
        const saved = HermesConfig();
        if (row['action'] == 'save') {
          expect(
            await editor.save(saved, messages: messages),
            row['outcome'] == 'success',
          );
          expect(editor.connectionId, 'new');
        } else {
          expect(row['action'], 'finishOnboarding');
          final result = await editor.finishOnboarding(
            saved: saved,
            messages: messages,
          );
          expect(result.outcome.name, row['outcome']);
        }
        expect(host.events, row['events']);
        expect(editor.operation.isBusy, isFalse);
      },
    );
  }
}

/// A probe refused for a server set to Always says why, whether the
/// probe throws the refusal or swallows it after the router noted it.
void _refusedProbes() {
  const always = TailscaleRouteRefused(
    TailscaleRefusalReason.off,
    always: true,
  );
  const automatic = TailscaleRouteRefused(TailscaleRefusalReason.off);
  Future<T> swallowed<T>(TailscaleRouteRefused refusal, T answer) async {
    try {
      throw witnessed(refusal);
    } on TailscaleRouteRefused {
      return answer;
    }
  }

  const hermes = HermesConnectionMessages(
    connecting: '',
    connected: '',
    saved: '',
    unreachable: 'unreachable',
    tailscaleAlwaysNotConnected: 'not connected',
    tailscaleAlwaysNotInBuild: 'not in build',
    tailscaleAlwaysNoRoute: 'no route',
    tailscaleNotAllowed: 'not allowed',
    savedServersUnread: 'list unread',
    persistenceFailed: '',
    activationFailed: '',
  );
  final hermesProbes = <String, (Future<bool> Function(), String)>{
    // The API server's client lets the refusal through.
    'thrown': (
      () async => throw DioException(
        requestOptions: RequestOptions(path: '/v1/capabilities'),
        error: always,
      ),
      'not connected',
    ),
    // The gateway's health check swallows it.
    'swallowed': (() => swallowed(always, false), 'not connected'),
    'a tailnet address set to Automatic': (
      () => swallowed(automatic, false),
      'unreachable',
    ),
    'one whose device turned this one away': (
      () => swallowed(
        const TailscaleRouteRefused(TailscaleRefusalReason.notAllowed),
        false,
      ),
      'not allowed',
    ),
  };
  for (final MapEntry(key: how, value: (probe, words))
      in hermesProbes.entries) {
    test('Hermes Test connection, $how', () async {
      final host = _HermesHost(const {})..onProbe = probe;
      final editor = host.editor = _Hermes(host);
      addTearDown(editor.close);
      await editor.testConnection(
        saved: const HermesConfig(),
        messages: hermes,
      );
      expect(editor.attempt.message, words);
    });

    test('Hermes onboarding, $how', () async {
      final host = _HermesHost(const {})..onProbe = probe;
      final editor = host.editor = _Hermes(host);
      addTearDown(editor.close);
      final result = await editor.finishOnboarding(
        saved: const HermesConfig(),
        messages: hermes,
      );
      expect(result.outcome, HermesConnectionOutcome.unreachable);
      expect(host.events, ['probe']);
      expect(editor.attempt.message, words);
    });
  }

  final direct = DirectEditorMessages(
    openWebUiFallbackName: '',
    connecting: '',
    reachFailed: 'reach failed',
    tailscaleAlwaysNotConnected: 'not connected',
    tailscaleAlwaysNotInBuild: 'not in build',
    tailscaleAlwaysNoRoute: 'no route',
    tailscaleNotAllowed: 'not allowed',
    savedServersUnread: 'list unread',
    saveConflict: '',
    saveFailed: '',
    unavailable: '',
    probeMessage: (probe) => probe.reachable ? 'connected' : 'unreachable',
  );
  final directProbes =
      <String, (Future<DirectConnectionProbe> Function(), String)>{
        'thrown, not connected': (() async => throw always, 'not connected'),
        'thrown, not in this build': (
          () async => throw const TailscaleRouteRefused(
            TailscaleRefusalReason.notInBuild,
            always: true,
          ),
          'not in build',
        ),
        'thrown, turned away by its device': (
          () async =>
              throw const TailscaleRouteRefused(TailscaleRefusalReason.notAllowed),
          'not allowed',
        ),
        // The adapter's catch turns it into its answer.
        'swallowed': (
          () =>
              swallowed(always, const DirectConnectionProbe(reachable: false)),
          'not connected',
        ),
        'another failure': (
          () async => throw StateError('the probe gave up'),
          'reach failed',
        ),
      };
  for (final MapEntry(key: how, value: (probe, words))
      in directProbes.entries) {
    test('Direct Test, $how', () async {
      final host = _DirectHost(const {})..onProbe = probe;
      final editor = _Direct(host);
      addTearDown(editor.close);
      await editor.testConnection(
        messages: direct,
      );
      expect(editor.state.attempt.message, words);
    });
  }
}

class _Direct extends DirectEditorSession<_DirectHost> {
  _Direct(_DirectHost host) : super(gateway: host, form: host);
  @override
  void notifyListeners() {}
}

class _DirectHost
    implements
        DirectConnectionEditorGateway,
        DirectEditorFields,
        DirectEditorResourceSubscription {
  _DirectHost(this.row);
  final _Case row;
  final events = <String>[];
  bool current = true;
  DirectConnectionProfile? probed;
  var builds = 0;
  @override
  final mode = const DirectConnectionEditorMode.edit(
    profileId: 'sample',
    source: DirectConnectionEditorSource.openWebUi,
  );
  @override
  DirectConnectionEditorPolicy get policy => mode.policy;
  @override
  final savedProfile = DirectConnectionProfile(
    id: 'sample',
    name: 'Station',
    adapterKey: kOpenAiCompatibleAdapterKey,
    baseUrl: 'https://station.example',
  );
  @override
  final authentication = DirectAuthenticationMode.none;
  @override
  DirectEditorLoadState get resourceState => DirectEditorLoadData(
    DirectEditorResource(
      availability: DirectEditorResourceAvailability.ready,
      profile: savedProfile,
      authentication: authentication,
      owner: DirectEditorOwner(
        serverId: 'station',
        accountId: 'paper',
        authEpoch: Object(),
      ),
    ),
  );
  @override
  DirectEditorResourceSubscription subscribe(
    DirectEditorResourceListener listener, {
    bool fireImmediately = false,
  }) {
    if (fireImmediately) listener(resourceState);
    return this;
  }

  @override
  void close() {}
  @override
  void addListener(void Function() listener) {}
  @override
  void removeListener(void Function() listener) {}
  @override
  int get draftRevision => 0;
  @override
  void hydrate(Object? value, {DirectAuthenticationMode? authentication}) {}
  @override
  bool refreshBaseline(
    Object? value, {
    DirectAuthenticationMode? authentication,
  }) => false;
  @override
  bool ownerIsCurrent(DirectEditorOwner? owner) => current;
  @override
  Future<void> reload() async {}
  @override
  DirectDraftBuildResult buildDraft({
    required bool validateFields,
    required String openWebUiFallbackName,
  }) => DirectDraftBuildResult(
    // A later build is a different draft: a save must keep the probed one.
    profile: row['invalid'] == true
        ? null
        : builds++ == 0
        ? savedProfile
        : DirectConnectionProfile(
            id: 'sample',
            name: 'Rebuilt',
            adapterKey: kOpenAiCompatibleAdapterKey,
            baseUrl: 'https://rebuilt.example',
          ),
    errors: const DirectDraftErrors(),
  );

  /// Answers the probe instead of [row], when set.
  Future<DirectConnectionProbe> Function()? onProbe;
  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async {
    if (onProbe case final answer?) return answer();
    probed = profile;
    events.add('probe');
    current = row['probe'] != 'ownerChanged';
    return DirectConnectionProbe(reachable: row['probe'] != 'unreachable');
  }

  @override
  Future<void> save(DirectEditorSaveIntent intent) async {
    events.add('save');
    expect(intent.draft, same(probed ?? savedProfile));
    if (row['save'] == 'conflict') {
      throw const DirectEditorSaveConflict('revision');
    }
  }

  @override
  Future<void> delete(DirectEditorDeleteIntent intent) async {
    events.add('delete');
  }
}

class _Hermes extends HermesConnectionWorkflow {
  _Hermes(this.host) : super(gateway: host);
  final _HermesHost host;
  String? suggestion;
  @override
  HermesConnectionForm get form => HermesConnectionForm(
    mode: HermesBackendMode.desktopGateway,
    url: 'https://station.example',
    name: host.row['userName'] as String? ?? suggestion ?? '',
    nameDirty: nameDirty,
    nameSource: host.row['userName'] != null
        ? HermesConnectionNameSource.user
        : HermesConnectionNameSource.derived,
  );
  @override
  void useSuggestedName(String value) {
    suggestion = value;
  }

  @override
  void resetPersistedFields(HermesConfig config) {
    host.events.add('reset');
  }

  @override
  void notifyListeners() {}
}

class _HermesHost implements HermesConnectionGateway {
  _HermesHost(this.row);
  final _Case row;
  final events = <String>[];
  late final _Hermes editor;

  /// Answers the probe instead of [row], when set.
  Future<bool> Function()? onProbe;
  @override
  Future<bool> probe(HermesConfig draft) async {
    events.add('probe');
    if (onProbe case final answer?) return answer();
    if (row['probe'] == 'cancel') editor.cancelPendingOnboarding();
    return row['probe'] != 'unreachable';
  }

  @override
  Future<String?> suggestDisplayName(HermesConfig draft) async {
    events.add('suggest');
    return 'Field station';
  }

  @override
  Future<String?> persist(HermesConnectionDraft draft) async {
    events.add('persist');
    if (row['editDuringSave'] == true) editor.markDraftChanged();
    return 'new';
  }

  @override
  Future<void> commitOnboarding(
    HermesConnectionDraft draft, {
    required bool Function() isCurrent,
  }) async {
    events.add('commit');
    expect(isCurrent(), isTrue);
    if (row['userName'] == null) expect(draft.config.name, 'Field station');
    if (row['cancelDuringCommit'] == true) editor.cancelPendingOnboarding();
    if (row['failure'] case final String stage) {
      throw HermesConnectionCommitException(
        stage: HermesConnectionCommitStage.values.byName(stage),
        error: 'failed',
      );
    }
  }
}
