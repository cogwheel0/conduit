import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/core_settings_pages.dart';
import 'package:conduit/features/settings/settings_controller.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/views/settings_symbols.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/tailscale_runtime_port.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit/features/settings/settings_pages.dart' as flutter;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

final AppLocalizations _l10n = lookupAppLocalizations(const Locale('en'));

final _applyDetailPatchChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.applyDetailPatch',
  NativeSheetHostApi.pigeonChannelCodec,
);

/// The API of the one server signed in to.
final class _Api extends Mock implements ApiService {
  _Api() {
    when(() => serverConfig).thenReturn(
      const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://example.com',
      ),
    );
  }
}

final class _Listed extends Models {
  @override
  Future<List<Model>> build() async => const [
    Model(id: 'm1', name: 'Model One'),
  ];
}

/// The signed-in user, swapped by a test.
final class _SignedIn extends Notifier<User?> {
  @override
  User? build() => _user('a');

  void use(User? user) => state = user;
}

final _signedIn = NotifierProvider<_SignedIn, User?>(_SignedIn.new);

User _user(String id) =>
    User(id: id, username: id, email: '$id@example.com', role: 'user');

/// The module over the app's providers, with what it sends the native
/// sheet recorded.
({
  ProviderContainer container,
  CoreSettingsPages pages,
  _Api api,
  List<PlatformNativeSheetApplyDetailPatchRequest> patches,
  List<String> said,
})
_rig({
  Completer<void>? hold,
  bool signedIn = true,
  SettingsController? controller,
}) {
  final patches = <PlatformNativeSheetApplyDetailPatchRequest>[];
  final said = <String>[];
  NativeSheetBridge.instance.debugIsIOSOverride = true;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
        message,
      ) async {
        patches.add(
          (message! as List<Object?>).single!
              as PlatformNativeSheetApplyDetailPatchRequest,
        );
        // The sheet answering late, when a test holds it.
        await hold?.future;
        return <Object?>[true];
      });
  addTearDown(() {
    NativeSheetBridge.instance.debugIsIOSOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, null);
  });
  final api = _Api();
  final container = ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      currentUserProvider2.overrideWith(
        (ref) => signedIn ? ref.watch(_signedIn) : null,
      ),
      apiServiceProvider.overrideWithValue(signedIn ? api : null),
      modelsProvider.overrideWith(_Listed.new),
      appLanguageTagProvider.overrideWith((ref) => ref.watch(_language)),
      tailscaleRuntimePortProvider.overrideWithValue(_runtime),
      secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
      flutter.settingsSurfaceProvider.overrideWith(
        (ref) => _Surface(ref, said),
      ),
      if (controller != null)
        settingsControllerProvider.overrideWithValue(controller),
    ],
  );
  addTearDown(container.dispose);
  final pages = container
      .read(settingsPageModulesProvider)
      .whereType<CoreSettingsPages>()
      .single;
  return (
    container: container,
    pages: pages,
    api: api,
    patches: patches,
    said: said,
  );
}

/// Notes what is said.
final class _Surface extends flutter.SettingsSurface {
  _Surface(super.ref, this.said);

  final List<String> said;

  @override
  Future<void> say(
    AppLocalizations l10n,
    String message, {
    bool isError = false,
    bool foreignWords = false,
    bool Function()? whileMeant,
  }) async => said.add(message);
}

/// Attaches the Settings controller, as the app does.
final class _Attached extends ConsumerStatefulWidget {
  const _Attached(this.controller);

  final SettingsController controller;

  @override
  ConsumerState<_Attached> createState() => _AttachedState();
}

final class _AttachedState extends ConsumerState<_Attached> {
  @override
  void initState() {
    super.initState();
    widget.controller.attach(ref);
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

/// The Settings controller's queue as a test sets it: how many changes have
/// joined it, and which one is being handled.
final class _Queue extends SettingsController {
  int queued = 0;
  int? handling;

  @override
  int get controlsQueued => queued;

  @override
  int? get controlHandled => handling;
}

/// The language chosen in the app, swapped by a test.
final class _Language extends Notifier<String?> {
  @override
  String? build() => null;

  void use(String? tag) => state = tag;
}

final _language = NotifierProvider<_Language, String?>(_Language.new);

/// A Tailscale engine that reports what a test tells it to.
final class _Runtime implements TailscaleRuntimePort {
  final StreamController<TailscaleRuntimeEvent> _events =
      StreamController<TailscaleRuntimeEvent>.broadcast();

  @override
  bool get isAvailable => true;

  @override
  Stream<TailscaleRuntimeEvent> get events => _events.stream;

  void emit(TailscaleStatus status) =>
      _events.add(TailscaleStatusRuntimeEvent(status));

  @override
  Future<void> start(TailscaleStartParams params) async {}

  @override
  Future<TailscaleStatus?> refreshStatus() async => null;

  @override
  Future<TailscaleRouteAnswer> routeTo(String host, int port) async =>
      TailscaleRouteAnswer.tailnet;

  @override
  void setTailnetOnlyHosts(Map<String, bool>? hosts) {}

  @override
  void rebind() {}

  @override
  Future<void> logout() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() {}
}

final _runtime = _Runtime();

/// An obviously fake auth key, looked for wherever it must not be.
const _key = 'tskey-test-not-a-key';

/// Every string [value] holds, however deep: a Pigeon message, a map, a list.
Iterable<String> _strings(Object? value) sync* {
  if (value is String) {
    yield value;
  } else if (value is List) {
    for (final item in value) {
      yield* _strings(item);
    }
  } else if (value is Map) {
    for (final entry in value.entries) {
      yield* _strings(entry.key);
      yield* _strings(entry.value);
    }
  } else if (value != null && value is! num && value is! bool) {
    try {
      yield* _strings((value as dynamic).encode());
    } on NoSuchMethodError {
      // An enum, or anything else with no fields to carry text.
    }
  }
}

const _connected = TailscaleStatus(
  state: TailscaleConnectionState.connected,
  backendState: 'Running',
  selfIp: '100.64.0.1',
  proxyPort: 1055,
  peers: [
    TailscalePeer(
      id: 'peer-1',
      hostName: 'studio',
      dnsName: 'studio.tail-example.ts.net.',
      online: true,
    ),
  ],
);

List<PlatformNativeSheetItem> _rows(
  PlatformNativeSheetApplyDetailPatchRequest patch,
) => [for (final section in patch.sections) ...section.items];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  });
  tearDown(PreferencesStore.debugReset);

  test('the client is this platform, drawing every kind', () {
    for (final (platform, expected) in [
      (TargetPlatform.android, SettingsPlatform.android),
      (TargetPlatform.iOS, SettingsPlatform.ios),
    ]) {
      final client = settingsClientFor(platform);
      check(client.platform).equals(expected);
      check(client.kinds).deepEquals(SettingsRowKind.values.toSet());
    }
  });

  test('a page maps field for field, its sections kept as they are', () {
    const page = SettingsPage(
      id: 'page',
      title: 'Page',
      confirmId: 'save',
      confirmLabel: 'Save',
      busy: true,
      edited: true,
      discardPrompt: SettingsDiscardPrompt(
        title: 'Discard?',
        message: 'Lost',
        discardLabel: 'Discard',
        keepLabel: 'Keep',
      ),
      sections: [
        SettingsSection(
          title: 'Head',
          footer: 'Foot',
          reorderId: 'order',
          rows: [
            SettingsRow(
              id: 'row',
              title: 'Row',
              subtitle: 'Sub',
              symbol: SettingsSymbol.bolt,
              kind: SettingsRowKind.dropdown,
              value: SettingsValue.text('b'),
              placeholder: 'Type',
              min: 1,
              max: 9,
              divisions: 8,
              keyboard: SettingsKeyboard.url,
              passwordRole: SettingsPasswordRole.newPassword,
              filterAllLabel: 'All',
              showsDisclosure: false,
              destructive: true,
              accent: true,
              checked: true,
              disabled: true,
              pending: true,
              symbolTint: SettingsSymbolTint.positive,
              confirmMessage: 'Sure?',
              options: [
                SettingsOption(
                  id: 'b',
                  label: 'B',
                  subtitle: 'Bee',
                  symbol: SettingsSymbol.infoCircle,
                  enabled: false,
                  destructive: true,
                  filterGroup: 'g',
                  swatches: [1],
                  darkSwatches: [2],
                ),
              ],
            ),
            // Leads to another page, which a renderer opens by the row's id.
            SettingsRow(id: 'lead', title: 'Lead', opens: 'next-page'),
          ],
        ),
        SettingsSection(
          rows: [SettingsRow(id: 'tail', title: 'Tail')],
        ),
      ],
    );

    final detail = nativeSheetDetailOf(page);

    check(detail.id).equals('page');
    check(detail.title).equals('Page');
    check(detail.subtitle).isNull();
    check(detail.items).isEmpty();
    check(detail.confirmActionId).equals('save');
    check(detail.confirmActionLabel).equals('Save');
    check(detail.busy).isTrue();
    check(detail.edited).isTrue();
    check(detail.discardPrompt).isNotNull()
      ..has((p) => p.title, 'title').equals('Discard?')
      ..has((p) => p.message, 'message').equals('Lost')
      ..has((p) => p.discardLabel, 'discardLabel').equals('Discard')
      ..has((p) => p.keepLabel, 'keepLabel').equals('Keep');
    check(detail.sections).length.equals(2);
    final [first, second] = detail.sections;
    check(first.title).equals('Head');
    check(first.footer).equals('Foot');
    check(first.reorderActionId).equals('order');
    check(second.items.single.id).equals('tail');

    final row = first.items.first;
    check(row.id).equals('row');
    check(row.title).equals('Row');
    check(row.subtitle).equals('Sub');
    check(row.sfSymbol).equals('bolt');
    check(row.kind).equals(NativeSheetItemKind.dropdown);
    check(row.value).equals('b');
    check(row.placeholder).equals('Type');
    check(row.min).equals(1);
    check(row.max).equals(9);
    check(row.divisions).equals(8);
    check(row.keyboard).equals(NativeSheetKeyboard.url);
    check(row.passwordRole).equals(NativeSheetPasswordRole.newPassword);
    check(row.filterAllLabel).equals('All');
    check(row.showsDisclosure).equals(false);
    check(row.destructive).isTrue();
    check(row.accent).isTrue();
    check(row.checked).isTrue();
    check(row.disabled).isTrue();
    check(row.pending).equals(true);
    // The green the sheet and Flutter's pages drew online devices in before.
    check(row.symbolColor).equals(0xFF34C759);
    check(row.confirmMessage).equals('Sure?');
    final option = row.options.single;
    check(option.id).equals('b');
    check(option.label).equals('B');
    check(option.subtitle).equals('Bee');
    check(option.sfSymbol).equals('info.circle');
    check(option.enabled).isFalse();
    check(option.destructive).isTrue();
    check(option.filterGroup).equals('g');
    check(option.swatches).isNotNull().deepEquals([1]);
    check(option.darkSwatches).isNotNull().deepEquals([2]);

    check(first.items.last.id).equals('next-page');
  });

  test('every kind is drawn as the kind of the same name', () {
    for (final kind in SettingsRowKind.values) {
      final detail = nativeSheetDetailOf(
        SettingsPage(
          id: 'p',
          title: 'P',
          sections: [
            SettingsSection(
              rows: [SettingsRow(id: 'r', title: 'R', kind: kind)],
            ),
          ],
        ),
      );
      check(detail.sections.single.items.single.kind.name).equals(kind.name);
    }
  });

  test('every symbol in the core\'s table has a Material icon', () {
    final table = jsonDecode(
      File('packages/conduit_core/test/fixtures/settings_symbols.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;
    for (final symbol in (table['symbols'] as List).cast<String>()) {
      check(
        because: symbol,
        settingsMaterialIcons.containsKey(symbol),
      ).isTrue();
    }
  });

  test('a value goes out as the renderers hold it, and comes back as the '
      "row's kind takes it", () {
    for (final (value, held) in <(SettingsValue?, Object?)>[
      (null, null),
      (const SettingsValue.flag(true), true),
      (const SettingsValue.text('model:a'), 'model:a'),
      (const SettingsValue.number(2.5), 2.5),
      (const SettingsValue.order(['x', 'y']), ['x', 'y']),
    ]) {
      final out = nativeSheetValueOf(value);
      if (held is List) {
        check(out).isA<List<String>>().deepEquals(held);
      } else {
        check(out).equals(held);
      }
    }

    for (final (kind, sent, expected)
        in <(SettingsRowKind, Object?, SettingsValue?)>[
          (SettingsRowKind.toggle, true, const SettingsValue.flag(true)),
          (SettingsRowKind.toggle, 'true', null),
          (SettingsRowKind.slider, 3, const SettingsValue.number(3)),
          (SettingsRowKind.slider, 'x', null),
          (
            SettingsRowKind.textField,
            ' typed ',
            const SettingsValue.text(' typed '),
          ),
          (
            SettingsRowKind.multilineTextField,
            'a\nb',
            const SettingsValue.text('a\nb'),
          ),
          (SettingsRowKind.secureTextField, 's', const SettingsValue.text('s')),
          (SettingsRowKind.code, 'c', const SettingsValue.text('c')),
          // Option ids are the core's, passed back untouched.
          (
            SettingsRowKind.dropdown,
            'server-choice',
            const SettingsValue.text('server-choice'),
          ),
          (
            SettingsRowKind.dropdown,
            'model:m1',
            const SettingsValue.text('model:m1'),
          ),
          (
            SettingsRowKind.searchablePicker,
            'o',
            const SettingsValue.text('o'),
          ),
          (
            SettingsRowKind.segment,
            'newChat',
            const SettingsValue.text('newChat'),
          ),
          (
            SettingsRowKind.appearanceTiles,
            'dark',
            const SettingsValue.text('dark'),
          ),
          (
            SettingsRowKind.date,
            '2026-01-02T00:00:00.000',
            const SettingsValue.text('2026-01-02T00:00:00.000'),
          ),
          (
            SettingsRowKind.time,
            '2026-01-02T09:30:00.000',
            const SettingsValue.text('2026-01-02T09:30:00.000'),
          ),
          (SettingsRowKind.dropdown, true, null),
          // A tap.
          (SettingsRowKind.navigation, true, null),
          (SettingsRowKind.info, true, null),
          (SettingsRowKind.readOnlyText, true, null),
          (SettingsRowKind.diffLine, true, null),
        ]) {
      check(
        because: '$kind $sent',
        settingsValueFrom(kind, sent),
      ).equals(expected);
    }

    check(settingsOrderFrom(['b', 'a']))
        .equals(const SettingsValue.order(['b', 'a']));
    check(settingsOrderFrom(['b', 1])).isNull();
    check(settingsOrderFrom('b')).isNull();
  });

  group('a page as the renderer has drawn it', () {
    const page = SettingsPage(
      id: 'p',
      title: 'P',
      sections: [
        SettingsSection(
          reorderId: 'order',
          rows: [
            SettingsRow(
              id: 'a',
              title: 'A',
              kind: SettingsRowKind.toggle,
              value: SettingsValue.flag(true),
            ),
            SettingsRow(
              id: 'b',
              title: 'B',
              kind: SettingsRowKind.toggle,
              value: SettingsValue.flag(true),
            ),
            SettingsRow(
              id: 'c',
              title: 'C',
              kind: SettingsRowKind.toggle,
              value: SettingsValue.flag(true),
            ),
          ],
        ),
      ],
    );

    test('a switch flipped holds its new value', () {
      final drawn = settingsPageAsDrawn(
        page,
        'b',
        const SettingsValue.flag(false),
      );
      check(drawn.sections.single.rows[1].value)
          .equals(const SettingsValue.flag(false));
      check(drawn.sections.single.rows[0]).equals(page.sections.single.rows[0]);
    });

    test('rows dragged are in their new order, and equal the page the core '
        'answers with that order', () {
      final drawn = settingsPageAsDrawn(
        page,
        'order',
        const SettingsValue.order(['c', 'a', 'b']),
      );
      final rows = page.sections.single.rows;
      check(drawn).equals(
        page.copyWith(
          sections: [
            page.sections.single.copyWith(rows: [rows[2], rows[0], rows[1]]),
          ],
        ),
      );
    });

    test('a tap leaves it as it was', () {
      check(settingsPageAsDrawn(page, 'a', null)).equals(page);
    });
  });

  test("a model's prompt page reads the server's record on each visit, not "
      'each time it shows again', () async {
    final rig = _rig();
    var reads = 0;
    when(() => rig.api.getModelRecord('m1')).thenAnswer((_) async {
      reads++;
      return {
        'write_access': true,
        'params': {'system': 'Answer in rhyme $reads'},
      };
    });
    final page = settingsModelPromptPageId('m1');
    String? shown() =>
        _rows(rig.patches.lastWhere((patch) => patch.detailId == page))
                .single
                .value
            as String?;
    // Something else keeps the page, and the record, as it is.
    rig.container.listen(
      settingsPageProvider(
        SettingsPageRequest(
          pageId: page,
          client: settingsClientFor(defaultTargetPlatform),
        ),
      ),
      (_, _) {},
    );
    await pumpEventQueue();
    check(reads).equals(1);

    // Opened: read again, though the record was held.
    await rig.pages.hydrate(page, _l10n);
    await pumpEventQueue();
    check(reads).equals(2);
    check(shown()).equals('Answer in rhyme 2');

    // Shown again on the same visit: not read, so the field, and what is
    // typed in it, stays.
    await rig.pages.hydrate(page, _l10n);
    await pumpEventQueue();
    check(reads).equals(2);

    rig.pages.pageLeft(page);
    await rig.pages.hydrate(page, _l10n);
    await pumpEventQueue();
    check(reads).equals(3);
    check(shown()).equals('Answer in rhyme 3');
  });

  test("a model's prompt refused once its page is left is told once, and is "
      'there again on the next visit', () async {
    final rig = _rig();
    when(() => rig.api.getModelRecord('m1')).thenAnswer(
      (_) async => {
        'write_access': true,
        'params': {'system': 'Be brief.'},
      },
    );
    final answer = Completer<Map<String, dynamic>?>();
    when(() => rig.api.updateModelSystemPrompt('m1', any()))
        .thenAnswer((_) => answer.future);
    final page = settingsModelPromptPageId('m1');
    List<Object?> shown() => [
      for (final row in _rows(
        rig.patches.lastWhere((patch) => patch.detailId == page),
      ))
        row.value,
    ];
    await rig.pages.hydrate(page, _l10n);
    await pumpEventQueue();
    final saving = rig.pages.handleChange(
      'model-system-prompt:m1',
      'Be curt.',
      _l10n,
    );
    await pumpEventQueue();
    rig.pages.pageLeft(page);
    check(rig.said).isEmpty();
    answer.completeError(StateError('refused'));
    await saving;
    check(rig.said).deepEquals([
      _l10n.wordsNotSaved(_l10n.modelSystemPromptTitle('Model One')),
    ]);

    await rig.pages.hydrate(page, _l10n);
    await pumpEventQueue();
    check(shown()).deepEquals([null, null, 'Be curt.']);
    // Left again, which asks first: the words are let go of.
    rig.pages.pageLeft(page);
    await rig.pages.hydrate(page, _l10n);
    await pumpEventQueue();
    check(shown()).deepEquals(['Be brief.']);
    check(rig.said).length.equals(1);
  });

  for (final closes in [false, true]) {
    test(
      "a model's prompt refused as its page goes is told, and is there on the "
      'next visit${closes ? ', Settings closed' : ''}',
      () async {
        var now = DateTime(2030);
        await withClock(Clock(() => now), () async {
          final rig = _rig();
          when(() => rig.api.getModelRecord('m1')).thenAnswer(
            (_) async => {
              'write_access': true,
              'params': {'system': 'Be brief.'},
            },
          );
          when(() => rig.api.updateModelSystemPrompt('m1', any()))
              .thenAnswer((_) async => throw StateError('refused'));
          final page = settingsModelPromptPageId('m1');
          List<Object?> shown() => [
            for (final row in _rows(
              rig.patches.lastWhere((patch) => patch.detailId == page),
            ))
              row.value,
          ];
          Future<void> visit() async {
            await rig.pages.hydrate(page, _l10n);
            await pumpEventQueue();
          }

          Future<void> save() async {
            await rig.pages.handleChange(
              'model-system-prompt:m1',
              'Be curt.',
              _l10n,
            );
            await pumpEventQueue();
          }

          void leave() =>
              closes ? rig.pages.settingsClosed() : rig.pages.pageLeft(page);
          await visit();
          await save();
          check(rig.said).isEmpty();
          now = now.add(const Duration(milliseconds: 300));
          leave();
          await pumpEventQueue();
          check(rig.said).deepEquals([
            _l10n.wordsNotSaved(_l10n.modelSystemPromptTitle('Model One')),
          ]);
          await visit();
          check(shown()).deepEquals([null, null, 'Be curt.']);

          // There long enough to be seen, it goes with the page.
          await save();
          now = now.add(const Duration(seconds: 5));
          leave();
          await visit();
          check(shown()).deepEquals(['Be brief.']);
          check(rig.said).length.equals(1);
        });
      },
    );
  }

  for (final kept in [true, false]) {
    testWidgets("a model's prompt sent while one before it waits is the last word from the "
        'press on${kept ? '' : ', refused too'}', (tester) async {
      final rig = _rig();
      when(() => rig.api.getModelRecord('m1')).thenAnswer(
        (_) async => {
          'write_access': true,
          'params': {'system': 'Be brief.'},
        },
      );
      final answers = <String, Completer<Map<String, dynamic>?>>{};
      when(() => rig.api.updateModelSystemPrompt('m1', any())).thenAnswer(
        (call) => (answers[call.positionalArguments[1] as String] = Completer())
            .future,
      );
      final controller = rig.container.read(settingsControllerProvider);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: rig.container,
          child: _Attached(controller),
        ),
      );
      final page = settingsModelPromptPageId('m1');
      Object? shown() =>
          _rows(rig.patches.lastWhere((patch) => patch.detailId == page))
              .last
              .value;
      void send(String text) => controller.handle(
        NativeSheetControlChanged(id: 'model-system-prompt:m1', value: text),
      );
      unawaited(rig.pages.hydrate(page, _l10n));
      await tester.pumpAndSettle();
      send('First.');
      await tester.pumpAndSettle();
      send('Second.');
      await tester.pumpAndSettle();
      check(shown()).equals('Second.');
      rig.pages.pageLeft(page);
      answers['First.']!.completeError(StateError('refused'));
      await tester.pumpAndSettle();
      check(rig.said).isEmpty();
      kept
          ? answers['Second.']!.complete({'id': 'm1'})
          : answers['Second.']!.completeError(StateError('refused'));
      await tester.pumpAndSettle();
      check(rig.said).length.equals(kept ? 0 : 1);
      if (kept) return;
      unawaited(rig.pages.hydrate(page, _l10n));
      await tester.pumpAndSettle();
      check(shown()).equals('Second.');
    });
  }

  test(
    "a model's prompt refused on a page that has no field for it is told, and "
    'kept',
    () async {
      final rig = _rig();
      var writable = true;
      when(() => rig.api.getModelRecord('m1')).thenAnswer(
        (_) async => {
          'write_access': writable,
          'params': {'system': 'Be brief.'},
        },
      );
      final answer = Completer<Map<String, dynamic>?>();
      when(() => rig.api.updateModelSystemPrompt('m1', any()))
          .thenAnswer((_) => answer.future);
      final page = settingsModelPromptPageId('m1');
      Future<void> visit() async {
        await rig.pages.hydrate(page, _l10n);
        await pumpEventQueue();
      }

      await visit();
      final saving = rig.pages.handleChange(
        'model-system-prompt:m1',
        'Be curt.',
        _l10n,
      );
      await pumpEventQueue();
      rig.pages.pageLeft(page);
      writable = false;
      await visit();
      answer.completeError(StateError('refused'));
      await saving;
      await pumpEventQueue();
      check(rig.said).length.equals(1);
      rig.pages.pageLeft(page);
      writable = true;
      await visit();
      final rows = _rows(
        rig.patches.lastWhere((patch) => patch.detailId == page),
      );
      check(rows.last.value).equals('Be curt.');
      check(rig.said).length.equals(1);
    },
  );

  test(
    "a page holding a text field is taken off the sheet when another "
    'account takes over, so text typed for the last one is dropped',
    () async {
      final rig = _rig();
      const page = settingsImageGenerationModelPageId;
      await rig.pages.hydrate(page, _l10n);
      await pumpEventQueue();
      rig.patches.clear();

      rig.container.read(_signedIn.notifier).use(_user('b'));
      await pumpEventQueue();

      final sent = [
        for (final patch in rig.patches)
          if (patch.detailId == page) patch,
      ];
      bool holdsField(PlatformNativeSheetApplyDetailPatchRequest patch) =>
          _rows(patch).any((row) => row.id == page);
      // A page without the field, then the page again.
      check(sent.any((patch) => !holdsField(patch))).isTrue();
      check(holdsField(sent.last)).isTrue();
    },
  );

  test('every page the core describes as a model\'s prompt is its own, '
      'however it was reached', () {
    final rig = _rig();
    check(rig.pages.ownsPage(settingsModelPromptPageId('org/model:7b')))
        .isTrue();
    check(rig.pages.ownsPage(settingsChatsPageId)).isTrue();
    check(rig.pages.ownsPage('model-prompt:')).isFalse();
    check(rig.pages.ownsPage('appearance')).isFalse();
  });

  test('text committed for one account is not saved for another that took '
      'over while the page was being sent back', () async {
    final hold = Completer<void>();
    final rig = _rig(hold: hold);
    const page = settingsImageGenerationModelPageId;
    // Drawn before the sheet is held.
    final drawn = rig.pages.hydrate(page, _l10n);
    hold.complete();
    await drawn;
    await pumpEventQueue();

    // Which account was signed in when the text was saved.
    String? savedFor;
    rig.container.listen(
      appSettingsProvider.select((s) => s.openRouterImageGenerationModel),
      (_, next) {
        if (next == 'example/for-a') {
          savedFor = rig.container.read(currentUserProvider2)?.id;
        }
      },
    );
    final late = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
          message,
        ) async {
          await late.future;
          return <Object?>[true];
        });
    final committing = rig.pages.handleChange(page, 'example/for-a', _l10n);
    await pumpEventQueue();
    rig.container.read(_signedIn.notifier).use(_user('b'));
    await pumpEventQueue();
    late.complete();
    await committing;
    await pumpEventQueue();

    check(savedFor).not((it) => it.equals('b'));
  });

  test("a model's prompt page reached by an id the core reads the same way "
      'is filled in under the id it was asked for', () async {
    final rig = _rig();
    when(() => rig.api.getModelRecord('org:model')).thenAnswer(
      (_) async => {
        'write_access': true,
        'params': {'system': 'Keep it short'},
      },
    );
    const asked = 'model-prompt:org:model';
    check(rig.pages.ownsPage(asked)).isTrue();

    await rig.pages.hydrate(asked, _l10n);
    await pumpEventQueue();

    final sent = rig.patches.lastWhere(
      (patch) => patch.whole?.title != null && patch.detailId == asked,
      orElse: () => throw StateError('nothing sent under $asked'),
    );
    check(_rows(sent).single.value).equals('Keep it short');
  });

  group('Settings › Tailscale', () {
    test('is the core\'s, opened from anywhere', () {
      check(_rig().pages.ownsPage(settingsTailscalePageId)).isTrue();
    });

    test(
      'a key committed is never sent back to a renderer, on any path',
      () async {
        final rig = _rig();
        await rig.pages.hydrate(settingsTailscalePageId, _l10n);
        await pumpEventQueue();

        await rig.pages.handleChange('tailscale.auth-key', _key, _l10n);
        await pumpEventQueue();
        final key = _rows(
          rig.patches.lastWhere((p) => p.detailId == settingsTailscalePageId),
        ).singleWhere((row) => row.id == 'tailscale.auth-key');
        // Held, and shown only as held.
        check(key.placeholder).equals('••••••••••••');

        _runtime.emit(_connected);
        await pumpEventQueue();
        rig.container.read(_language.notifier).use('de');
        await pumpEventQueue();
        rig.container.read(_signedIn.notifier).use(_user('b'));
        await pumpEventQueue();
        rig.container.read(_language.notifier).use(null);
        await pumpEventQueue();

        check(rig.patches.where((p) => p.detailId == settingsTailscalePageId))
            .length
            .isGreaterThan(3);
        check(_strings(rig.patches).toList()).not((it) => it.contains(_key));
        check(
          _strings([
            for (final page
                in rig.container
                    .read(flutter.settingsPagesProvider)
                    .pages
                    .values)
              page.toMap(),
          ]).toList(),
        ).not((it) => it.contains(_key));
      },
    );

    test('a status the engine repeats sends the page nothing', () async {
      final rig = _rig();
      await rig.pages.hydrate(settingsTailscalePageId, _l10n);
      await pumpEventQueue();
      _runtime.emit(_connected);
      await pumpEventQueue();
      rig.patches.clear();

      _runtime.emit(_connected);
      await pumpEventQueue();

      check(rig.patches.where((p) => p.detailId == settingsTailscalePageId))
          .isEmpty();
    });

    test(
      'with no account signed in, a field and Save still reach the core',
      () async {
        final rig = _rig(signedIn: false);
        await rig.pages.hydrate(settingsTailscalePageId, _l10n);
        await pumpEventQueue();

        await rig.pages.handleChange(
          'tailscale.hostname',
          'example-node',
          _l10n,
        );
        await rig.pages.handleChange('tailscale.save', true, _l10n);
        await pumpEventQueue();

        check(rig.container.read(tailscaleControllerProvider).config.hostname)
            .equals('example-node');
      },
    );

    test(
      'a key typed on an earlier visit is not saved on a later one',
      () async {
        final queue = _Queue();
        final rig = _rig(controller: queue);
        await rig.pages.hydrate(settingsTailscalePageId, _l10n);
        await pumpEventQueue();
        // A key typed then waits its turn behind a slower change.
        queue.queued = 1;

        // Left, and opened again, before that turn came.
        rig.pages.pageLeft(settingsTailscalePageId);
        await rig.pages.hydrate(settingsTailscalePageId, _l10n);
        await pumpEventQueue();
        queue.handling = 1;
        await rig.pages.handleChange('tailscale.auth-key', _key, _l10n);
        // Nor is a name typed then shown in this visit's field: the core
        // does not keep it, so nothing would take it off again.
        rig.patches.clear();
        await rig.pages.handleChange(
          'tailscale.hostname',
          'earlier-visit-node',
          _l10n,
        );
        await pumpEventQueue();
        check(_strings(rig.patches).toList())
            .not((it) => it.contains('earlier-visit-node'));
        queue.handling = null;
        await rig.pages.handleChange('tailscale.save', true, _l10n);
        await pumpEventQueue();
        check(rig.container.read(tailscaleControllerProvider).config.hasAuthKey)
            .isFalse();

        // One typed on this visit is.
        queue
          ..queued = 2
          ..handling = 2;
        await rig.pages.handleChange('tailscale.auth-key', _key, _l10n);
        queue.handling = null;
        await rig.pages.handleChange('tailscale.save', true, _l10n);
        await pumpEventQueue();
        check(rig.container.read(tailscaleControllerProvider).config.hasAuthKey)
            .isTrue();
      },
    );
  });
}
