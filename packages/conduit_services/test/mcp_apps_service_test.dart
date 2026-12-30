@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/artifacts/artifact_opener.dart';
import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/artifacts/artifact_saving.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/features/mcp_apps/openwebui_mcp_app.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart'
    show ServerTailscaleRouting;
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleRouterProvider;
import 'package:conduit_core/features/web_embed/page_scripts.dart'
    show pageScriptNoncesScript;
import 'package:conduit_core/features/web_embed/web_embed_document.dart'
    show
        WebEmbedNetwork,
        webEmbedAllFrameBootstrapScript,
        webEmbedBlockedNetworkScript,
        webEmbedLinksScript;
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/mcp_apps_service.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:riverpod/riverpod.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// `mcpApps.*` without an Open WebUI account: what is refused, and what
/// answers that nothing was there. Running an app against a server is
/// the desktop's `--e2e rendering` pass.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late McpAppsService apps;
  String? rule = '';

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('mcp-apps-test');
    runtime = await startTestCore(
      temporary,
      overrides: [webEmbedServerRuleProvider.overrideWith((ref) => rule)],
    );
    apps = McpAppsService(runtime.container, EventBus());
  });

  tearDownAll(() async {
    apps.dispose();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  test('an app needs an Open WebUI account to open', () async {
    await expectLater(
      apps.open(
        const McpAppOpen(
          chatId: 'chat-1',
          app: McpAppDto(
            serverId: 'harbour',
            toolName: 'show_tides',
            binding: 'b',
          ),
        ),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.unauthenticated,
        ),
      ),
    );
  });

  test('messages, context and close for no app answer that none ran', () async {
    expect(
      (await apps.message(const McpAppMessage(appId: 'gone', payload: '{}')))
          .ok,
      isFalse,
    );
    expect(
      apps.context(const McpAppContext(appId: 'gone', theme: 'dark')).ok,
      isFalse,
    );
    expect(apps.close(const McpAppRef(appId: 'gone')).ok, isFalse);
  });

  test("an app's page uses the names the Mac's window has for it", () {
    final names =
        jsonDecode(
              File(
                '../conduit_core/test/fixtures/mcp_apps/desktop_page.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    final page = McpAppsService.hostPage(
      const OpenWebUiMcpApp(
        serverId: 'harbour',
        toolName: 'show_tides',
        binding: 'b',
        arguments: {},
        result: {},
      ),
      const OpenWebUiMcpAppResource(
        html: '<p>Tides</p>',
        csp: "default-src 'none'",
        additionalCsp: '',
        ui: {},
        tool: {},
      ),
      dark: true,
    );
    expect(page, contains('const toHost = ${names['bridge']};'));
    expect(
      page,
      contains(
        'Object.defineProperty(window, ${jsonEncode(names['deliverName'])},',
      ),
    );
    expect(
      names['frameScripts'],
      '$webEmbedBlockedNetworkScript\n$pageScriptNoncesScript',
    );
  });

  group('embeds.document', () {
    Future<EmbedDocument> page(
      EmbedDto embed, {
      WebEmbedNetwork network = WebEmbedNetwork.allowed,
      Future<bool> Function([Uri? page])? ready,
      bool reportsHeight = false,
      bool underServerRule = true,
      bool asksToSend = false,
    }) {
      final service = McpAppsService(
        runtime.container,
        EventBus(),
        embedNetwork: network,
        embedReady: ready,
        ruleWait: Duration.zero,
      );
      addTearDown(service.dispose);
      return service.embedDocument(
        EmbedDocumentQuery(
          embed: embed,
          reportsHeight: reportsHeight,
          underServerRule: underServerRule,
          asksToSend: asksToSend,
        ),
      );
    }

    test('HTML is a sandboxed frame filling the view, given its arguments', () async {
      final document = await page(
        const EmbedDto(
          kind: EmbedKind.html,
          source: '<p>Tides</p>',
          argsText: '{"spot":"</script>"}',
        ),
      );
      expect(document.baseUrl, 'https://embed.conduit.local/');
      expect(
        document.html,
        allOf(
          contains('sandbox="allow-scripts allow-forms allow-popups"'),
          contains('srcdoc="'),
          contains('window.args = '),
          contains(r'\u003C/script\u003E'),
          contains('height: 100vh'),
          isNot(contains('Content-Security-Policy')),
        ),
      );
    });

    test("a tool's HTML is under the server's rule, and is not given while that "
        "isn't known", () async {
      addTearDown(() {
        rule = '';
        runtime.container.invalidate(webEmbedServerRuleProvider);
      });
      void say(String? said) {
        rule = said;
        runtime.container.invalidate(webEmbedServerRuleProvider);
      }

      const html = EmbedDto(kind: EmbedKind.html, source: '<p>Tides</p>');
      say("script-src 'none'");
      expect((await page(html)).html, contains('script-src &amp;#39;none&amp;#39;'));
      // In a chat that isn't the server's, its rule is none, known or not.
      final direct = (await page(html, underServerRule: false)).html;
      expect(direct, isNot(contains('script-src')));
      say(null);
      await expectLater(page(html), throwsA(isA<RpcError>()));
      expect((await page(html, underServerRule: false)).html, direct);
      // Who asks early waits for it.
      final waits = McpAppsService(runtime.container, EventBus());
      addTearDown(waits.dispose);
      final early = waits.embedDocument(const EmbedDocumentQuery(embed: html));
      await pumpEventQueue();
      say("script-src 'none'");
      expect((await early).html, contains('script-src &amp;#39;none&amp;#39;'));
      say(null);
      await page(
        const EmbedDto(kind: EmbedKind.url, source: 'https://example.com/cam'),
      );
    });

    test('a host that blocks the network gets a page that fetches nothing', () async {
      expect(
        (await apps.embedDocument(
          const EmbedDocumentQuery(
            embed: EmbedDto(kind: EmbedKind.html, source: '<p>Tides</p>'),
          ),
        )).html,
        contains("connect-src 'none'"),
      );
      for (final scheme in ['https', 'http']) {
        final document = await page(
          EmbedDto(kind: EmbedKind.url, source: '$scheme://example.com/cam'),
          network: WebEmbedNetwork.blocked,
        );
        expect(document.html, contains('frame-src $scheme://example.com;'));
        // The page loads at its address's scheme, or the web view would
        // block an http frame as mixed content.
        expect(document.baseUrl, '$scheme://embed.conduit.local/');
      }
    });

    test('a host that blocks the network is given what holds the page to it', () async {
      const tides = EmbedDto(kind: EmbedKind.html, source: '<p>Tides</p>');
      const cam = EmbedDto(kind: EmbedKind.url, source: 'https://example.com');
      final inline = await page(tides, network: WebEmbedNetwork.blocked);
      expect(jsonDecode(inline.contentRules!), webViewHostRules());
      for (final script in [
        webEmbedBlockedNetworkScript,
        pageScriptNoncesScript,
      ]) {
        expect(inline.frameScripts, contains(script));
      }
      String links({required bool held}) =>
          webEmbedLinksScript(held: held, android: false);
      expect(inline.pageScript, startsWith(links(held: true)));
      // A site loads what it needs, so nothing but its links is the app's.
      final site = await page(cam, network: WebEmbedNetwork.blocked);
      expect(site.contentRules, isNull);
      expect(site.frameScripts, isEmpty);
      expect(site.pageScript, startsWith(links(held: false)));
      for (final embed in [tides, cam]) {
        final free = await page(embed);
        expect((free.frameScripts, free.contentRules), ('', null));
      }
    });

    test('a page tells its height only to a window that asks', () async {
      const tides = EmbedDto(kind: EmbedKind.html, source: '<p>Tides</p>');
      for (final network in WebEmbedNetwork.values) {
        for (final asks in [true, false]) {
          final document = await page(
            tides,
            network: network,
            reportsHeight: asks,
          );
          expect(document.html.contains('messageHandlers.conduitHost'), asks);
          expect(
            document.frameScripts.contains(webEmbedAllFrameBootstrapScript),
            asks,
          );
          expect(
            document.frameScripts.contains(webEmbedBlockedNetworkScript),
            network == WebEmbedNetwork.blocked,
          );
        }
      }
    });

    test('an HTML page asks to send only in a window that puts it to the person, '
        "a web page's address never", () async {
      const tides = EmbedDto(kind: EmbedKind.html, source: '<p>Tides</p>');
      const cam = EmbedDto(kind: EmbedKind.url, source: 'https://example.com');
      for (final (embed, asks, may) in [
        (tides, true, true),
        (tides, false, false),
        (cam, true, false),
      ]) {
        final document = await page(
          embed,
          network: WebEmbedNetwork.blocked,
          asksToSend: asks,
        );
        expect(document.html.contains('input:prompt:submit'), may);
        expect(document.html.contains("type: 'sendMessage', text"), may);
      }
    });

    test("a page of a server set to Always brings its web view's script", () async {
      final router = runtime.container.read(tailscaleRouterProvider)
        ..setServerOverrides(const [
          (url: 'https://quay.example', routing: ServerTailscaleRouting.always),
        ]);
      addTearDown(() => router.setServerOverrides(const []));
      Future<String> script(String source) async => (await page(
        EmbedDto(kind: EmbedKind.url, source: source),
      )).pageScript;
      expect(
        await script('https://quay.example/cam'),
        endsWith('\n;$webEmbedBlockedNetworkScript'),
      );
      expect(
        await script('https://example.com/cam'),
        allOf(contains('quay.example'), contains('ancestorOrigins')),
      );
    });

    test('an embed with no page of its own is refused', () {
      // At once: it waits for no rule.
      rule = null;
      runtime.container.invalidate(webEmbedServerRuleProvider);
      addTearDown(() {
        rule = '';
        runtime.container.invalidate(webEmbedServerRuleProvider);
      });
      for (final embed in <EmbedDto>[
        const EmbedDto(
          kind: EmbedKind.mcpApp,
          app: McpAppDto(serverId: 'harbour', toolName: 'tides', binding: 'b'),
        ),
        const EmbedDto(kind: EmbedKind.html),
        const EmbedDto(kind: EmbedKind.html, source: '  '),
        const EmbedDto(kind: EmbedKind.url, source: 'javascript:alert(1)'),
        const EmbedDto(kind: EmbedKind.url, source: 'https://'),
        const EmbedDto(kind: EmbedKind.html, source: 'https://example.com'),
      ]) {
        expect(
          () => page(embed),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              ConduitErrorCodes.invalidParams,
            ),
          ),
          reason: '$embed',
        );
      }
    });

    // #1863: the phone's native sheet makes its web view as this answers.
    test('a page is given once it may load, and not when it may not', () async {
      final asked = <Uri?>[];
      for (final (source, remote) in [
        ('<p>Tides</p>', null),
        ('//board.example.com/tides', 'https://board.example.com/tides'),
      ]) {
        final kind = remote == null ? EmbedKind.html : EmbedKind.url;
        final may = Completer<bool>();
        EmbedDocument? given;
        final giving = page(
          EmbedDto(kind: kind, source: source),
          ready: ([page]) {
            asked.add(page);
            return may.future;
          },
        ).then((document) => given = document);
        await pumpEventQueue();
        expect(given, isNull);
        may.complete(true);
        await giving;
        expect(asked.removeLast()?.toString(), remote);

        await expectLater(
          page(
            EmbedDto(kind: kind, source: source),
            ready: ([_]) async => false,
          ),
          throwsA(isA<RpcError>()),
        );
      }
    });
  });

  group('embeds.artifact', () {
    const query = ArtifactDocumentQuery(
      artifact: MadeArtifactDto(id: 'a1', title: 'Tides'),
      theme: 'dark',
      locale: 'de',
    );

    McpAppsService service(
      OpenArtifact open, {
      Future<bool> Function([Uri? page])? ready,
    }) {
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          openArtifactProvider.overrideWithValue(open),
        ],
      );
      addTearDown(container.dispose);
      final service = McpAppsService(container, EventBus(), embedReady: ready);
      addTearDown(service.dispose);
      return service;
    }

    final page = ArtifactPage(
      document: '<p>Tides</p>',
      baseUrl: 'https://embed.example/',
      hosts: const ['https://chat.example.com'],
      anySite: true,
      loadsOtherSites: true,
      webAddress: Uri.parse('https://chat.example.com/artifacts/a1'),
      opening: 'opened-now',
    );

    test('gives the page once its server may be reached', () async {
      final asked = <Object?>[];
      Future<ArtifactPage> open(
        MadeArtifact artifact, {
        required bool dark,
        required String language,
        ArtifactBridge? bridge,
      }) async {
        asked.addAll([artifact.id, dark, language]);
        return page;
      }

      final document = await service(
        open,
        ready: ([page]) async {
          asked.add('$page');
          return true;
        },
      ).openArtifact(query, window: 'w1');
      // Without a destination too: the page may ask for any host.
      expect(asked, [
        'a1',
        true,
        'de',
        'https://chat.example.com',
        'null',
      ]);
      expect(
        document.copyWith(frameScripts: '', pageId: ''),
        const ArtifactDocument(
          pageId: '',
          html: '<p>Tides</p>',
          baseUrl: 'https://embed.example/',
          hosts: ['https://chat.example.com'],
          anySite: true,
          loadsOtherSites: true,
          webAddress: 'https://chat.example.com/artifacts/a1',
        ),
      );
    });

    test('without the rule for web views in force, only a page held to a server '
        'that needs none is given', () async {
      // As the app's gate answers while no rule is acknowledged: a page of the
      // app's own loads only where the system takes no such rule.
      var takesRules = true;
      Future<bool> ready([Uri? page]) async =>
          page == null ? !takesRules : page.host == 'chat.example.com';
      Future<ArtifactDocument> open({
        required bool anySite,
        String host = 'chat.example.com',
      }) => service(
        (artifact, {required dark, required language, bridge}) async => ArtifactPage(
          document: '<p>Tides</p>',
          baseUrl: 'https://embed.example/',
          hosts: ['https://$host'],
          anySite: anySite,
          loadsOtherSites: false,
          webAddress: Uri.parse('https://$host/artifacts/a1'),
        ),
        ready: ready,
      ).openArtifact(query, window: 'w1');
      Matcher refused(String reason) => throwsA(
        isA<RpcError>().having((e) => e.args['reason'], 'reason', reason),
      );
      expect((await open(anySite: false)).html, '<p>Tides</p>');
      await expectLater(open(anySite: true), refused('failed'));
      await expectLater(
        open(anySite: false, host: 'ai.internal.lan'),
        refused('offline'),
      );
      takesRules = false;
      expect((await open(anySite: true)).html, '<p>Tides</p>');
      await expectLater(
        open(anySite: true, host: 'ai.internal.lan'),
        refused('offline'),
      );
    });

    test(
      'a page is not given once the account changed while it waited',
      () async {
        final waiting = Completer<void>();
        final ready = Completer<bool>();
        var epoch = Object();
        final container = ProviderContainer(
          overrides: [
            apiServiceProvider.overrideWithValue(null),
            openArtifactProvider.overrideWithValue(
              (artifact, {required dark, required language, bridge}) async =>
                  page,
            ),
            openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
          ],
        );
        addTearDown(container.dispose);
        final apps = McpAppsService(
          container,
          EventBus(),
          embedReady: ([page]) {
            if (!waiting.isCompleted) waiting.complete();
            return ready.future;
          },
        );
        addTearDown(apps.dispose);
        final refused = expectLater(
          apps.openArtifact(query, window: 'w1'),
          throwsA(
            isA<RpcError>().having(
              (e) => e.args['reason'],
              'reason',
              'signedOut',
            ),
          ),
        );
        await waiting.future;
        epoch = Object();
        container.invalidate(openWebUiAuthSessionEpochProvider);
        ready.complete(true);
        await refused;
      },
    );

    group('that saves', () {
      late _Api api;
      late Object epoch;
      late ProviderContainer container;
      late McpAppsService apps;

      /// The saving of each page opened with it.
      late List<ArtifactSaving> savings;
      Future<void>? opening;

      setUp(() {
        api = _Api();
        epoch = Object();
        container = ProviderContainer(
          overrides: [
            apiServiceProvider.overrideWith((ref) => api),
            openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
            artifactSavingProvider.overrideWithValue((page, confirm) {
              final saving = ArtifactSaving(
                page: page,
                api: () => api,
                confirm: confirm,
                strings: () => CoreStrings.of('en'),
              );
              savings.add(saving);
              return saving;
            }),
            openArtifactProvider.overrideWithValue((
              artifact, {
              required dark,
              required language,
              bridge,
            }) async {
              await opening;
              return page;
            }),
          ],
        );
        opening = null;
        savings = [];
        apps = McpAppsService(container, EventBus());
      });
      tearDown(() {
        apps.dispose();
        container.dispose();
        api.dispose();
      });

      Future<String> open() async => (await apps.openArtifact(
        query.copyWith(saves: true),
        window: 'w1',
      )).pageId;
      Future<ArtifactPageAnswer> set(String page, int id) =>
          apps.artifactMessage(
            ArtifactPageMessage(
              pageId: page,
              payload: '{"type":"set","id":$id,"key":"n","value":$id}',
            ),
            window: 'w1',
          );
      List<Object?> results(ArtifactPageAnswer answer) => [
        for (final message in answer.deliver)
          if (jsonDecode(message) case {'type': 'result', 'id': final id}) id,
      ];

      test('asks in the reply to the first save, and answers it in the reply '
          'to the yes', () async {
        final id = await open();
        // An answer to no question changes nothing.
        await apps.artifactMessage(
          ArtifactPageMessage(pageId: id, allow: true),
          window: 'w1',
        );
        final first = set(id, 1);
        final second = set(id, 2);
        expect(await first, const ArtifactPageAnswer(ask: 'Tides'));
        expect(api.saved, isEmpty);
        final yes = await apps.artifactMessage(
          ArtifactPageMessage(pageId: id, allow: true),
          window: 'w1',
        );
        expect(results(yes), [1]);
        expect(results(await second), [2]);
        expect(results(await set(id, 3)), [3]);
        expect(api.saved, [1, 2, 3]);
      });

      test('a page opened without saving takes no save, and still leads '
          'somewhere', () async {
        final id = (await apps.openArtifact(query, window: 'w1')).pageId;
        expect(await set(id, 1), const ArtifactPageAnswer());
        expect(
          await apps.artifactMessage(
            ArtifactPageMessage(pageId: id, allow: true),
            window: 'w1',
          ),
          const ArtifactPageAnswer(),
        );
        expect(api.saved, isEmpty);
        final link = await apps.artifactMessage(
          ArtifactPageMessage(pageId: id, link: 'https://tides.example/a'),
          window: 'w1',
        );
        expect(link.link, 'https://tides.example/a');
      });

      test(
        'is its window\'s: no other one moves it, and it goes with it',
        () async {
          final id = await open();
          final first = await set(id, 1);
          expect(first.ask, 'Tides');
          String? last;
          for (var n = 0; n < 25; n++) {
            final other = await apps.openArtifact(query, window: 'w2');
            last = other.pageId;
          }
          expect(
            await apps.artifactMessage(
              ArtifactPageMessage(pageId: id, closed: true),
              window: 'w2',
            ),
            const ArtifactPageAnswer(),
          );
          expect(
            await apps.artifactMessage(
              ArtifactPageMessage(pageId: id, allow: true),
              window: 'w2',
            ),
            const ArtifactPageAnswer(closed: true),
          );
          final yes = await apps.artifactMessage(
            ArtifactPageMessage(pageId: id, allow: true),
            window: 'w1',
          );
          expect(results(yes), [1]);

          // One is on its way to the server, and one waits for it.
          final answer = Completer<void>();
          api.beforeSaved = answer.future;
          final sent = set(id, 2);
          final waiting = set(id, 3);
          await pumpEventQueue();
          apps.forgetWindow('w1');
          for (final reply in [sent, waiting, set(id, 4)]) {
            expect(await reply, const ArtifactPageAnswer(closed: true));
          }
          answer.complete();
          await pumpEventQueue();
          expect(api.saved, [1, 2]);
          expect(
            await apps.artifactMessage(
              ArtifactPageMessage(pageId: last!),
              window: 'w2',
            ),
            const ArtifactPageAnswer(),
          );
        },
      );

      test('a window that closes takes its pages along, one still being '
          'opened too', () async {
        final pipe = StreamChannelController<String>(sync: true);
        final session = RpcSession(
          sessionId: 'w9',
          channel: pipe.local,
          system: SystemService(
            paths: testDaemonPaths,
            platform: 'macos',
            daemonVersion: '0.0.0-test',
            requestStop: (_) => fail('nothing here should stop the daemon'),
          ),
          events: EventBus(),
          services: () => CoreServices(mcpApps: apps),
        );
        unawaited(session.listen());
        final client = json_rpc.Peer(pipe.foreign);
        unawaited(client.listen());
        Future<Object?> ask(String method, Map<String, dynamic> params) =>
            client.sendRequest(method, params);
        await ask(
          ConduitMethods.systemHandshake,
          HandshakeRequest(
            protocolVersion: kConduitProtocolVersion,
            clientName: 'test',
            clientVersion: '0.0.0',
            windowKind: WindowKind.headless,
            locale: 'en',
          ).toJson(),
        );
        final saves = query.copyWith(saves: true).toJson();
        final opened = ArtifactDocument.fromJson(
          await ask(ConduitMethods.embedsArtifact, saves)
              as Map<String, dynamic>,
        );
        final asks = ArtifactPageMessage(
          pageId: opened.pageId,
          payload: '{"type":"set","id":1,"key":"n","value":1}',
        );
        expect(
          await ask(ConduitMethods.embedsArtifactMessage, asks.toJson()),
          containsPair('ask', 'Tides'),
        );
        final server = Completer<void>();
        opening = server.future;
        unawaited(
          ask(
            ConduitMethods.embedsArtifact,
            saves,
          ).then<void>((_) {}, onError: (_) {}),
        );
        await pumpEventQueue();
        await session.close();
        server.complete();
        await pumpEventQueue();
        await client.close();
        expect(savings, hasLength(2));
        for (final saving in savings) {
          expect(await saving.receive(asks.payload!), isEmpty);
        }
        expect(api.saved, isEmpty);
      });

      test("is without WebRTC on a server set to Always", () async {
        final router = container.read(tailscaleRouterProvider);
        addTearDown(() => router.setServerOverrides(const []));
        Future<String> scripts(String always) async {
          router.setServerOverrides([
            (url: always, routing: ServerTailscaleRouting.always),
          ]);
          return (await apps.openArtifact(query, window: 'w1')).frameScripts;
        }

        expect(
          await scripts('https://chat.example.com'),
          startsWith(webEmbedBlockedNetworkScript),
        );
        // Another one can still be shown in a frame of the page.
        expect(
          await scripts('https://quay.example'),
          allOf(contains('quay.example'), contains('ancestorOrigins')),
        );
      });

      test('says where a link of the page may lead', () async {
        final id = await open();
        Future<String?> link(String address) async =>
            (await apps.artifactMessage(
              ArtifactPageMessage(pageId: id, link: address),
              window: 'w1',
            )).link;
        expect(
          await link('https://tides.example/a'),
          'https://tides.example/a',
        );
        expect(
          await link('https://chat.example.com/view/opened-now/about.html'),
          'https://chat.example.com/artifacts/a1',
        );
        expect(await link('tel:555'), isNull);
      });

      test('ends with its window and with the account', () async {
        final closed = await open();
        expect((await set(closed, 1)).ask, 'Tides');
        await apps.artifactMessage(
          ArtifactPageMessage(pageId: closed, closed: true),
          window: 'w1',
        );
        final next = await open();
        expect(
          await apps.artifactMessage(
            ArtifactPageMessage(pageId: next),
            window: 'w1',
          ),
          const ArtifactPageAnswer(),
        );
        expect((await set(next, 1)).ask, 'Tides');
        epoch = Object();
        container
          ..invalidate(openWebUiAuthSessionEpochProvider)
          ..read(openWebUiAuthSessionEpochProvider);
        await pumpEventQueue();
        for (final id in [closed, next]) {
          expect(
            await apps.artifactMessage(
              ArtifactPageMessage(pageId: id, allow: true),
              window: 'w1',
            ),
            const ArtifactPageAnswer(closed: true),
          );
          expect(await set(id, 2), const ArtifactPageAnswer(closed: true));
        }
        expect(api.saved, isEmpty);
      });
    });

    test('a refusal says why', () async {
      for (final (reason, code) in [
        (ArtifactRefusal.offline, ConduitErrorCodes.offline),
        (ArtifactRefusal.signedOut, ConduitErrorCodes.unauthenticated),
        (ArtifactRefusal.gone, ConduitErrorCodes.notFound),
        (ArtifactRefusal.notAllowed, ConduitErrorCodes.serverError),
        (ArtifactRefusal.tooLarge, ConduitErrorCodes.serverError),
      ]) {
        await expectLater(
          service(
            (artifact, {required dark, required language, bridge}) async =>
                throw ArtifactRefusedException(reason),
          ).openArtifact(query, window: 'w1'),
          throwsA(
            isA<RpcError>()
                .having((e) => e.code, 'code', code)
                .having((e) => e.args['reason'], 'reason', reason.name),
          ),
        );
      }
    });
  });

  group('with an account', () {
    late _Api api;
    late Object epoch;
    late ProviderContainer container;
    late EventBus events;
    late UiRequestsService ui;
    late McpAppsService apps;
    late List<EventEnvelope> seen;

    setUp(() {
      api = _Api();
      epoch = Object();
      container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith((ref) => api),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        ],
      );
      events = EventBus();
      seen = <EventEnvelope>[];
      events
        ..attach('window', seen.add)
        ..subscribe(
          'window',
          const EventSubscription(
            events: <String>[
              ConduitEvents.mcpAppsEvent,
              ConduitEvents.openUrl,
              ConduitEvents.uiRequest,
              ConduitEvents.uiSettled,
            ],
            scopes: <String>['chat-1'],
          ),
        );
      ui = UiRequestsService(events);
      apps = McpAppsService(container, events, uiRequests: ui);
    });
    tearDown(() {
      apps.dispose();
      container.dispose();
      api.dispose();
    });

    const open = McpAppOpen(
      chatId: 'chat-1',
      app: McpAppDto(serverId: 'harbour', toolName: 'show_tides', binding: 'b'),
    );

    Future<String> started() async {
      final session = await apps.open(open);
      await apps.message(
        McpAppMessage(
          appId: session.appId,
          payload: jsonEncode(<String, Object>{
            'jsonrpc': '2.0',
            'method': 'ui/notifications/initialized',
          }),
        ),
      );
      return session.appId;
    }

    test("an app read under one account is never run under the next", () async {
      final page = Completer<Map<String, dynamic>>();
      api.page = () => page.future;
      final opening = apps.open(open);
      // Another account signs in while the page is read.
      api = _Api();
      epoch = Object();
      container
        ..invalidate(apiServiceProvider)
        ..invalidate(openWebUiAuthSessionEpochProvider);
      container.read(apiServiceProvider);
      page.complete(_page);
      await expectLater(
        opening,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
    });

    test('a link allowed after its app closed is not opened', () async {
      final appId = await started();
      final asking = apps.message(
        McpAppMessage(
          appId: appId,
          payload: jsonEncode(<String, Object>{
            'jsonrpc': '2.0',
            'id': 7,
            'method': 'ui/open-link',
            'params': <String, String>{'url': 'https://example.org/tides'},
          }),
        ),
      );
      final question = ui.pending.single;
      apps.close(McpAppRef(appId: appId));
      ui.respond(UiResponse(requestId: question.requestId, choice: 'allow'));
      await asking;
      expect(seen.where((e) => e.event == ConduitEvents.openUrl), isEmpty);
    });

    test('closing an app takes back the link question it asked', () async {
      final appId = await started();
      final asking = apps.message(
        McpAppMessage(
          appId: appId,
          payload: jsonEncode(<String, Object>{
            'jsonrpc': '2.0',
            'id': 8,
            'method': 'ui/open-link',
            'params': <String, String>{'url': 'https://example.org/tides'},
          }),
        ),
      );
      final question = ui.pending.single;
      apps.close(McpAppRef(appId: appId));
      await asking;
      expect(ui.pending, isEmpty, reason: 'the card stayed up');
      expect(
        seen.where(
          (e) =>
              e.event == ConduitEvents.uiSettled &&
              UiSettled.fromJson(e.payload).requestId == question.requestId,
        ),
        hasLength(1),
      );
      expect(seen.where((e) => e.event == ConduitEvents.openUrl), isEmpty);
    });

    test('closing an app takes back its tool call question', () async {
      final appId = await started();
      final asking = apps.message(
        McpAppMessage(
          appId: appId,
          payload: jsonEncode(<String, Object>{
            'jsonrpc': '2.0',
            'id': 9,
            'method': 'tools/call',
            'params': <String, Object>{
              'name': 'show_tides',
              'arguments': <String, String>{'harbour': 'North'},
            },
          }),
        ),
      );
      final question = ui.pending.single;
      apps.close(McpAppRef(appId: appId));
      await asking;
      expect(ui.pending, isEmpty, reason: 'the card stayed up');
      expect(
        seen.where(
          (e) =>
              e.event == ConduitEvents.uiSettled &&
              UiSettled.fromJson(e.payload).requestId == question.requestId,
        ),
        hasLength(1),
      );
    });

    test('a new sign-in on the same server closes the apps', () async {
      final appId = await started();
      // The same client, a new session: the old one's apps are not its.
      epoch = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      container.read(openWebUiAuthSessionEpochProvider);
      expect(
        apps.context(McpAppContext(appId: appId, theme: 'dark')).ok,
        isFalse,
      );
    });

    test('a closed app hears that it is going', () async {
      final appId = await started();
      seen.clear();
      apps.close(McpAppRef(appId: appId));
      final delivered = <String>[
        for (final e in seen)
          if (e.event == ConduitEvents.mcpAppsEvent)
            McpAppEvent.fromJson(e.payload).message ?? '',
      ];
      expect(
        delivered.where((m) => m.contains('ui/resource-teardown')),
        hasLength(1),
      );
    });
  });
}

const _server = ServerConfig(
  id: 'server',
  name: 'Home server',
  url: 'https://home.invalid',
);

const _page = <String, dynamic>{
  'html': '<p>Tides</p>',
  'csp': "default-src 'none'",
};

/// The account's server, answering the app's page from memory.
final class _Api extends ApiService {
  _Api() : super(serverConfig: _server, workerManager: WorkerManager());

  Future<Map<String, dynamic>> Function() page = () async => _page;

  /// The values an artifact's page saved.
  final List<Object?> saved = [];
  Future<void>? beforeSaved;

  @override
  Future<({String title, bool mayWrite})> getArtifactAccess(String id) async =>
      (title: 'Tides', mayWrite: true);

  @override
  Future<void> saveArtifactState(
    String id,
    String key,
    Object? value, {
    required String client,
  }) async {
    saved.add(value);
    await beforeSaved;
  }

  @override
  Future<Map<String, dynamic>> runMcpAppRequest(
    OpenWebUiMcpApp app, {
    required String method,
    Map<String, dynamic> params = const <String, dynamic>{},
    CancelToken? cancelToken,
  }) => method == 'ui/resource' ? page() : Future.value(<String, dynamic>{});
}
