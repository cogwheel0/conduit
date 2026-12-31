part of 'folder_page_test.dart';

class _ReadyHermesConfig extends _HermesConfig {
  @override
  String documentTrustPrincipalId() => 'principal';

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

/// A gateway that takes a message once it has made its [session].
class _LateHermesApi extends HermesApiService
    implements HermesDesktopTurnService {
  _LateHermesApi() : super(config: _hermesConfig, dio: Dio());

  var session = Completer<String>();

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String sessionId, {
    CancelToken? cancelToken,
  }) async => const [];

  @override
  Future<List<Map<String, dynamic>>> getCurrentSessionMessages(
    String id,
  ) async => const [];

  @override
  Future<String> createDesktopSession({
    String? title,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
  }) => session.future;

  @override
  Future<HermesResponseStream> streamDesktopResponse(
    HermesChatInput input, {
    String? sessionId,
    required HermesDesktopSessionOptions options,
    CancelToken? cancelToken,
    String? voiceContext,
    int? truncateBeforeRowId,
    int? truncateSeenThroughRowId,
  }) async => HermesResponseStream(
    sessionId: 'session',
    promptAccepted: () => true,
    events: Stream.fromIterable(const [
      HermesTokenDelta('Low at six.'),
      HermesRunDone(),
    ]),
  );
}

/// The folder's page is gone by the time its message has failed.
void leftInBoxTests() {
  for (final edited in [false, true]) {
    testWidgets('words sent from a folder that failed are ${edited ? 'still in '
              'its box where they were changed since' : 'out of its box'} once '
        'the message is answered', (tester) async {
      final originalErrorWidgetBuilder = ErrorWidget.builder;
      final originalFlutterErrorOnError = FlutterError.onError;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        ErrorWidget.builder = originalErrorWidgetBuilder;
        FlutterError.onError = originalFlutterErrorOnError;
      });
      PreferencesStore.debugOverride(InMemoryKeyValueStore());
      addTearDown(PreferencesStore.debugReset);
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final hermes = _LateHermesApi();
      final container = _createContainer(
        folders: const [Folder(id: 'work', name: 'Work')],
        api: _ProjectApi(null, const {}),
        isAuthenticated: true,
        database: db,
        selectedModel: hermesSyntheticModel(),
        extraOverrides: [
          directLocalDatabaseProvider.overrideWithValue(db),
          hermesConfigProvider.overrideWith(_ReadyHermesConfig.new),
          hermesDraftOwnerProvider.overrideWithValue('harbour'),
          hermesApiServiceProvider.overrideWithValue(hermes),
          hermesCapabilitiesProvider.overrideWith(
            (ref) async => const HermesCapabilities(),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(_buildHarnessFromContainer(container));
      await tester.pumpAndSettle();
      container
          .read(selectedModelProvider.notifier)
          .set(hermesSyntheticModel());
      container.read(isManualModelSelectionProvider.notifier).set(true);
      await tester.pumpAndSettle();
      final origin = container.read(composerDraftContextProvider);
      expect(origin.scope, 'new:hermes:harbour:work');
      Future<String> stored() => pumpDatabaseOperation(
        tester,
        () async =>
            await origin.store!.read(origin.scope, origin.chatId) ?? '',
      );

      await tester.enterText(find.byType(TextField).first, 'When is it low?');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('primary-btn-send')));
      await tester.pumpAndSettle();
      expect(find.byType(FolderPage, skipOffstage: false), findsNothing);
      hermes.session.completeError(StateError('no session'));
      await tester.pumpAndSettle();
      await _databaseIdle(tester, db);
      await tester.pumpAndSettle();
      expect(container.read(chatMessagesProvider).last.error, isNotNull);
      // It stands in its chat, with Retry.
      expect(await stored(), isEmpty);

      if (edited) {
        await pumpDatabaseOperation(
          tester,
          () => origin.store!.save(
            origin.scope,
            origin.chatId,
            '{"v":1,"text":"And when high?"}',
          ),
        );
      }
      hermes.session = Completer()..complete('session');
      unawaited(
        regenerateHistoricalMessageById(
          container,
          container.read(chatMessagesProvider).last.id,
        ),
      );
      await tester.pumpAndSettle();
      await _databaseIdle(tester, db);
      await tester.pumpAndSettle();
      expect(container.read(chatMessagesProvider).last.error, isNull);
      expect(await stored(), edited ? contains('And when high?') : isEmpty);
    });
  }
}
