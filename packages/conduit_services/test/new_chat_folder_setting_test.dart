import 'package:checks/checks.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const [
    Folder(id: 'boats', name: 'Boats'),
    Folder(id: 'read-only', name: 'Tides', shared: true, permission: 'read'),
  ];

  void drop(String id) => state = AsyncData([
    for (final folder in state.requireValue)
      if (folder.id != id) folder,
  ]);
}

void main() {
  late ProviderContainer container;
  late EventBus events;
  late CoreSettingsService settings;

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    container = ProviderContainer(
      overrides: [
        foldersAvailableProvider.overrideWithValue(true),
        foldersProvider.overrideWith(_Folders.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(foldersProvider.future);
    events = EventBus();
    settings = CoreSettingsService(container, events: events);
    addTearDown(settings.dispose);
  });

  Future<AppSettingsDto> set(AppSettingsPatch patch) => settings.set(patch);

  test('the folder for new chats is set, cleared, and gone with the folder, '
      'which the windows are told', () async {
    var told = 0;
    events.tap((_, _, _) => told++);

    check(
      (await set(const AppSettingsPatch(newChatFolder: 'boats'))).newChatFolder,
    ).equals('boats');
    check(
      (await set(const AppSettingsPatch(clear: ['newChatFolder'])))
          .newChatFolder,
    ).isNull();
    await set(const AppSettingsPatch(newChatFolder: 'boats'));

    await pumpEventQueue();
    told = 0;
    (container.read(foldersProvider.notifier) as _Folders).drop('boats');
    await pumpEventQueue();
    check(settings.get().newChatFolder).isNull();
    check(told).equals(1);
  });

  test('a folder that takes no new chats is refused', () async {
    for (final id in ['gone', 'read-only']) {
      await check(set(AppSettingsPatch(newChatFolder: id))).throws<RpcError>(
        (it) => it
            .has((e) => e.code, 'code')
            .equals(ConduitErrorCodes.invalidParams),
      );
    }
    check(settings.get().newChatFolder).isNull();
  });

  test(
    "a window's new chat is in the folder it names, not the chosen one",
    () async {
      await set(const AppSettingsPatch(newChatFolder: 'boats'));
      final session = ProviderContainer(
        parent: container,
        overrides: chatSessionScopedAppOverrides(),
      );
      addTearDown(session.dispose);
      check(container.read(pendingFolderIdProvider)).equals('boats');
      check(session.read(pendingFolderIdProvider)).isNull();
      session.read(pendingFolderIdProvider.notifier)
        ..set('other')
        ..clear();
      check(session.read(pendingFolderIdProvider)).isNull();
    },
  );
}
