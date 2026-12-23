import 'dart:async';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/channels/providers/channel_app_replies.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit/shared/widgets/adaptive_toolbar_components.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/timeline_day_headers.dart';
import 'package:conduit/features/channels/views/channel_page.dart';
import 'package:conduit/features/channels/widgets/channel_app_content.dart';
import 'package:conduit/features/channels/widgets/thread_panel.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/chat/providers/composer_draft_provider.dart';
import 'package:conduit/features/navigation/utils/chat_list_back.dart';
import 'package:conduit/features/navigation/widgets/responsive_drawer_layout.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart' show SystemChannels;
import 'package:flutter_test/flutter_test.dart';

final _channelApiOwnerProvider =
    NotifierProvider<_MutableChannelApiOwner, ApiService?>(
      _MutableChannelApiOwner.new,
    );
final _channelAuthEpochProvider =
    NotifierProvider<_MutableChannelAuthEpoch, Object>(
      _MutableChannelAuthEpoch.new,
    );

void main() {
  testWidgets('channel previews exclude the composer as its height changes', (
    tester,
  ) async {
    final api = _ChannelApi(messages: [_messageJson('A folded paper sketch.')]);
    final container = _appRigContainer(api);
    addTearDown(container.dispose);
    await _pumpChannelPage(tester, container);
    await tester.pumpAndSettle();
    final composer = find.byType(ModernChatInput).first;
    for (final lines in [1, 7]) {
      await tester.enterText(
        find
            .descendant(of: composer, matching: find.byType(EditableText))
            .first,
        List.filled(lines, 'Fold the next corner.').join('\n'),
      );
      await tester.pumpAndSettle();
      final visible = NativeContextMenuViewport.boundsOf(
        tester.element(find.byType(ConduitContextMenu).first),
      );
      expect(visible, isNotNull);
      expect(visible!.bottom, closeTo(tester.getRect(composer).top, 0.01));
      expect(visible.height, greaterThan(0));
    }
  });

  testWidgets('days are separated, and the day read at the top sticks there', (
    tester,
  ) async {
    await withClock(Clock.fixed(DateTime(2026, 11, 8, 18)), () async {
      // Five tall messages a day over three days, newest first as the server
      // answers.
      final api = _ChannelApi(
        messages: [
          for (final day in [8, 7, 6])
            for (var hour = 14; hour >= 10; hour--)
              {
                ..._messageJson(List.filled(4, 'Nov $day, $hour h').join('\n')),
                'id': 'message-$day-$hour',
                'created_at':
                    DateTime(2026, 11, day, hour).microsecondsSinceEpoch * 1000,
              },
        ],
      );
      final container = _appRigContainer(api);
      addTearDown(container.dispose);
      await _pumpChannelPage(tester, container);
      await tester.pumpAndSettle();

      final headers = find.byType(TimelineDayHeaders);
      final list = find.descendant(
        of: headers,
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(list.first).position;
      final line =
          tester.getTopLeft(headers).dy +
          tester.widget<TimelineDayHeaders>(headers).stickTop;
      Finder separator(String label) => find.descendant(
        of: list.first,
        matching: find.widgetWithText(TimelineDayLabel, label),
      );
      String? stuck() {
        final label = find.byKey(timelineDayStuckLabelKey);
        if (label.evaluate().isEmpty) return null;
        return tester.widget<Text>(
          find.descendant(of: label, matching: find.byType(Text)),
        ).data;
      }

      // Puts the top of [label]'s separator [below] the stuck line.
      Future<void> placeSeparator(String label, double below) async {
        position.jumpTo(0);
        await tester.pump();
        await tester.scrollUntilVisible(
          separator(label),
          100,
          scrollable: list.first,
        );
        await tester.ensureVisible(separator(label));
        await tester.pumpAndSettle();
        final top = tester.getTopLeft(separator(label)).dy;
        // Reversed: more scroll offset moves the rows down.
        position.jumpTo(position.pixels + line + below - top);
        await tester.pump();
        await tester.pump();
      }

      const older = 'Friday, November 6';
      for (final (label, day) in [('Today', 8), ('Yesterday', 7), (older, 6)]) {
        await tester.ensureVisible(separator(label));
        await tester.pumpAndSettle();
        check(separator(label).evaluate()).length.equals(1);
        // A day's first message names its sender, though the same person
        // wrote the one before it.
        check(
          find
              .descendant(
                of: find.byKey(ValueKey<String>('message-$day-10')),
                matching: find.textContaining('Alice'),
              )
              .evaluate(),
        ).isNotEmpty();
      }
      check(find.textContaining('Nov 6, 10 h').evaluate()).isNotEmpty();

      // Yesterday's separator arriving pushes the older day's label; the
      // label names Yesterday once the separator reaches the line.
      await placeSeparator('Yesterday', 6);
      check(stuck()).equals(older);
      await placeSeparator('Yesterday', -6);
      check(stuck()).equals('Yesterday');

      await placeSeparator('Today', 6);
      check(stuck()).equals('Yesterday');
      await placeSeparator('Today', -6);
      check(stuck()).equals('Today');

      // Back at the newest message, the bottom row's day is stuck.
      position.jumpTo(0);
      await tester.pump();
      await tester.pump();
      check(stuck()).equals('Today');

      // The stuck label shows only while the list moves.
      double shown() => tester
          .widget<AnimatedOpacity>(find.byKey(timelineDayStuckFadeKey))
          .opacity;
      check(shown()).equals(0);
      final drag = await tester.startGesture(tester.getCenter(list.first));
      await drag.moveBy(const Offset(0, 60));
      await tester.pump();
      check(shown()).equals(1);
      await drag.up();
      await tester.pumpAndSettle();
      check(shown()).equals(0);
    });
  });

  testWidgets('a posted message is stored at once and gets its sender later', (
    tester,
  ) async {
    final userLoading = Completer<User?>();
    final api = _ChannelApi(
      // The server's answer to a post names only the sender's id.
      sendResponse: Completer<Map<String, dynamic>>()
        ..complete({
          'id': 'message-2',
          'channel_id': 'channel-1',
          'user_id': 'user-1',
          'content': 'hello',
        }),
    );
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        currentUserProvider.overrideWith((ref) => userLoading.future),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChannelPage(channelId: 'channel-1'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));

    final send =
        tester
                .widget<ModernChatInput>(find.byType(ModernChatInput).first)
                .onSendMessage('hello')
            as Future<void>;
    // The post is stored without waiting for the user to load.
    await send;
    await tester.pump(const Duration(milliseconds: 1));
    final stored = container
        .read(channelMessagesProvider('channel-1'))
        .requireValue
        .single;
    check(stored.id).equals('message-2');
    check(stored.user).isNull();

    userLoading.complete(
      const User(
        id: 'user-1',
        username: 'alice',
        email: 'alice@example.test',
        name: 'Alice',
        role: 'user',
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));

    final posted = container
        .read(channelMessagesProvider('channel-1'))
        .requireValue
        .single;
    check(posted.userName).equals('Alice');
  });

  testWidgets(
    'mounted channel reloads details when API and auth owner change',
    (tester) async {
      final firstResponse = Completer<Map<String, dynamic>>();
      final firstSendResponse = Completer<Map<String, dynamic>>();
      final replacementSendResponse = Completer<Map<String, dynamic>>();
      final firstApi = _ChannelApi(
        firstResponse: firstResponse,
        sendResponse: firstSendResponse,
        messages: [_messageJson('Original message')],
      );
      final replacementApi = _ChannelApi(
        channelName: 'Replacement channel',
        sendResponse: replacementSendResponse,
        messages: [_messageJson('Replacement message')],
      );
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith(
            (ref) => ref.watch(_channelApiOwnerProvider),
          ),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_channelAuthEpochProvider),
          ),
          currentUserProvider.overrideWith(
            (ref) async => const User(
              id: 'user-1',
              username: 'alice',
              email: 'alice@example.test',
              name: 'Alice',
              role: 'user',
            ),
          ),
          socketServiceProvider.overrideWithValue(null),
        ],
      );
      addTearDown(container.dispose);
      container.read(_channelApiOwnerProvider.notifier).set(firstApi);
      final firstAuthEpoch = container.read(_channelAuthEpochProvider);
      final replacementAuthEpoch = Object();

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const ChannelPage(channelId: 'channel-1'),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 1));
      check(firstApi.getChannelCalls).equals(1);

      final messageMenu = tester.widget<ConduitContextMenu>(
        find.byType(ConduitContextMenu).first,
      );
      for (final label in ['Reply', 'Thread', 'Edit']) {
        await messageMenu.actions
            .singleWhere((action) => action.label == label)
            .onSelected();
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(find.text('Replying to Alice'), findsOneWidget);
      expect(find.byType(ThreadPanel), findsOneWidget);
      final draftContexts = tester
          .elementList(find.byType(ModernChatInput))
          .map(
            (element) =>
                ProviderScope.containerOf(element)
                    .read(composerDraftContextProvider),
          )
          .toList();
      expect(
        draftContexts.map((draft) => draft.scope),
        containsAll(['channel', 'thread:channel-1']),
      );
      expect(
        draftContexts.every((draft) => draft.temporary && draft.store == null),
        isTrue,
      );

      check(
        tester
            .widgetList<TextField>(find.byType(TextField))
            .any((field) => field.controller?.text == 'Original message'),
      ).isTrue();

      final composerField = find.descendant(
        of: find.byType(ModernChatInput).first,
        matching: find.byType(EditableText),
      );
      await tester.enterText(composerField, 'Unsent paper sketch');
      await tester.pump();
      expect(
        tester.widget<EditableText>(composerField).controller.text,
        'Unsent paper sketch',
      );

      unawaited(
        messageMenu.actions
            .singleWhere((action) => action.label == 'React')
            .onSelected(),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('👍'), findsOneWidget);

      final firstSend =
          tester
                  .widget<ModernChatInput>(find.byType(ModernChatInput).first)
                  .onSendMessage('Old owner message')
              as Future<void>;
      await tester.pump(const Duration(milliseconds: 1));
      check(firstApi.postChannelMessageCalls).equals(1);

      container.read(_channelApiOwnerProvider.notifier).set(replacementApi);
      container
          .read(_channelAuthEpochProvider.notifier)
          .set(replacementAuthEpoch);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 1));

      check(replacementApi.getChannelCalls).equals(1);
      check(container.read(activeChannelProvider)?.name)
          .equals('Replacement channel');
      expect(find.text('Replying to Alice'), findsNothing);
      expect(find.byType(ThreadPanel), findsNothing);
      expect(
        tester.widget<EditableText>(composerField).controller.text,
        isEmpty,
      );
      check(
        tester
            .widgetList<TextField>(find.byType(TextField))
            .any((field) => field.controller?.text == 'Original message'),
      ).isFalse();

      // Return to the exact API/auth/channel owner that opened the picker.
      // Only the operation generation distinguishes this A -> B -> A cycle.
      container.read(_channelApiOwnerProvider.notifier).set(firstApi);
      container.read(_channelAuthEpochProvider.notifier).set(firstAuthEpoch);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 1));
      firstSendResponse.complete(_messageJson('Old owner response'));
      await firstSend;
      await tester.pump(const Duration(milliseconds: 1));
      expect(find.text('Old owner response'), findsNothing);
      tester
          .widget<GestureDetector>(
            find
                .ancestor(
                  of: find.text('👍'),
                  matching: find.byType(GestureDetector),
                )
                .first,
          )
          .onTap!();
      await tester.pump(const Duration(milliseconds: 300));
      check(firstApi.addMessageReactionCalls).equals(0);
      check(replacementApi.addMessageReactionCalls).equals(0);

      container.read(_channelApiOwnerProvider.notifier).set(replacementApi);
      container
          .read(_channelAuthEpochProvider.notifier)
          .set(replacementAuthEpoch);
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 1));

      final replacementComposer = tester.widget<ModernChatInput>(
        find.byType(ModernChatInput).first,
      );
      final replacementSend = replacementComposer.onSendMessage(
        'Replacement owner message',
      ) as Future<void>;
      await tester.pump(const Duration(milliseconds: 1));
      check(replacementApi.postChannelMessageCalls).equals(1);

      await (replacementComposer.onSendMessage('Must remain blocked')
          as Future<void>);
      check(replacementApi.postChannelMessageCalls).equals(1);

      replacementSendResponse.complete(
        _messageJson('Replacement owner response'),
      );
      await replacementSend;
      await tester.pump(const Duration(milliseconds: 1));

      firstResponse.complete(_channelJson('Stale channel'));
      await tester.pump(const Duration(milliseconds: 1));
      check(container.read(activeChannelProvider)?.name)
          .equals('Replacement channel');

      container.read(_channelApiOwnerProvider.notifier).set(null);
      container.read(_channelAuthEpochProvider.notifier).rotate();
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 1));
      check(container.read(activeChannelProvider)).isNull();

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('a thread shows reply reactions and toggles them', (
    tester,
  ) async {
    final api = _ChannelApi(
      messages: [_messageJson('Parent')],
      threadMessages: [
        {
          'id': 'reply-1',
          'channel_id': 'channel-1',
          'parent_id': 'message-1',
          'content': 'A reply',
          'reactions': [
            {
              'name': '🎉',
              'users': [
                {'id': 'user-2'},
              ],
              'count': 1,
            },
          ],
        },
      ],
    );
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        currentUserProvider.overrideWith(
          (ref) async => const User(
            id: 'user-1',
            username: 'alice',
            email: 'alice@example.test',
            name: 'Alice',
            role: 'user',
          ),
        ),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChannelPage(channelId: 'channel-1'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));
    await tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
        .actions
        .singleWhere((action) => action.label == 'Thread')
        .onSelected();
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 300));

    final chip = find.descendant(
      of: find.byType(ThreadPanel),
      matching: find.widgetWithText(ActionChip, '🎉 1'),
    );
    expect(chip, findsOneWidget);
    tester.widget<ActionChip>(chip).onPressed!();
    await tester.pump(const Duration(milliseconds: 1));
    check(api.reactedMessageIds).deepEquals(['reply-1']);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  // The phone thread sheet can be a native sheet with no Material behind it.
  testWidgets('a thread panel without a Material ancestor shows reactions', (
    tester,
  ) async {
    final api = _ChannelApi(
      threadMessages: [
        {
          'id': 'reply-1',
          'channel_id': 'channel-1',
          'parent_id': 'message-1',
          'content': 'A reply',
          'reactions': [
            {
              'name': '🎉',
              'users': [
                {'id': 'user-2'},
              ],
              'count': 1,
            },
          ],
        },
      ],
    );
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ThreadPanel(
            channelId: 'channel-1',
            parentMessage: ChannelMessage.fromJson(_messageJson('Parent')),
            onClose: () {},
            onReactionTap: (_, _) {},
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));

    check(tester.takeException()).isNull();
    expect(find.widgetWithText(ActionChip, '🎉 1'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  // A long parent was held above the replies, which it pushed off the
  // screen with nothing to scroll (#860).
  testWidgets('a thread under a long parent scrolls to its replies', (
    tester,
  ) async {
    final api = _ChannelApi(
      threadMessages: [
        {
          'id': 'reply-1',
          'channel_id': 'channel-1',
          'parent_id': 'message-1',
          'content': 'A reply',
          'reactions': [
            {
              'name': '🎉',
              'users': [
                {'id': 'user-2'},
              ],
              'count': 1,
            },
          ],
        },
      ],
    );
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    final longParent = List.generate(
      120,
      (line) => 'Line $line of a long prompt.',
    ).join('\n\n');

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ThreadPanel(
            channelId: 'channel-1',
            parentMessage: ChannelMessage.fromJson(_messageJson(longParent)),
            onClose: () {},
            onReactionTap: (_, _) {},
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));
    check(tester.takeException()).isNull();

    final reaction = find.widgetWithText(ActionChip, '🎉 1');
    final threadScrollable = find
        .descendant(
          of: find.byType(ThreadPanel),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      reaction,
      400,
      scrollable: threadScrollable,
    );
    // Reaching the reply can leave it under the floating composer, wherever
    // the last step landed; the end of the thread clears it.
    final position = tester.state<ScrollableState>(threadScrollable).position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();

    check(tester.takeException()).isNull();
    expect(reaction.hitTestable(), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  // The tablet panel stays mounted when another thread opens in it, and kept
  // the scroll offset of the one before.
  testWidgets('another thread opened in the panel starts at its top', (
    tester,
  ) async {
    final api = _ChannelApi(threadMessages: const []);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    final longParent = List.generate(
      120,
      (line) => 'Line $line of a long prompt.',
    ).join('\n\n');
    Widget panel(Map<String, dynamic> parent) => UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ThreadPanel(
          channelId: 'channel-1',
          parentMessage: ChannelMessage.fromJson(parent),
          onClose: () {},
          onReactionTap: (_, _) {},
        ),
      ),
    );
    ScrollPosition position() => tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(ThreadPanel),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;

    await tester.pumpWidget(panel(_messageJson(longParent)));
    await tester.pump(const Duration(milliseconds: 1));
    position().jumpTo(1500);
    await tester.pump();
    check(position().pixels).equals(1500);

    await tester.pumpWidget(
      panel({..._messageJson(longParent), 'id': 'message-2'}),
    );
    await tester.pump(const Duration(milliseconds: 1));

    check(position().pixels).equals(0);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  // Open WebUI 0.12.1 apps post with no user_id and name the app in `user`.
  testWidgets('back-to-back replies from two apps each name their app', (
    tester,
  ) async {
    Map<String, dynamic> appReply(String id, String appId, String name) => {
      'id': id,
      'channel_id': 'channel-1',
      'user_id': null,
      'app_id': appId,
      'content': 'Reply from $name',
      'user': {'id': appId, 'name': name, 'role': 'app'},
    };
    final api = _ChannelApi(
      messages: [
        appReply('message-3', 'app-2', 'Search App'),
        appReply('message-2', 'app-1', 'Helper App'),
      ],
    );
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        currentUserProvider.overrideWith((ref) async => null),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChannelPage(channelId: 'channel-1'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));

    expect(find.text('Helper App'), findsOneWidget);
    expect(find.text('Search App'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('back on a channel opens the chat list, then asks to close '
      '(#852)', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    debugChatBackIsAndroidOverride = true;
    addTearDown(() => debugChatBackIsAndroidOverride = null);
    final exits = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemNavigator.pop') exits.add('exit');
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final container = _appRigContainer(_ChannelApi());
    addTearDown(container.dispose);
    final chatList = GlobalKey<ResponsiveDrawerLayoutState>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ResponsiveDrawerLayout(
            key: chatList,
            maxFraction: 1.0,
            edgeFraction: 1.0,
            drawer: const Text('Chat list'),
            child: const ChannelPage(channelId: 'channel-1'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = lookupAppLocalizations(const Locale('en'));

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    check(chatList.currentState!.isOpen).isTrue();
    expect(find.text(l10n.endYourSession), findsNothing);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text(l10n.endYourSession), findsOneWidget);
    await tester.tap(find.text(l10n.confirm));
    await tester.pumpAndSettle();
    check(exits).deepEquals(['exit']);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  // Open WebUI 0.12.1 app cards and buttons (AppEmbed.svelte,
  // AppChannelReply.svelte).
  testWidgets('an app card shows its embed and buttons, and a button press '
      'shows the private reply', (tester) async {
    final api = _ChannelApi(
      messages: [_appCardMessageJson()],
      interactionResponse: {
        'type': 'message',
        'visibility': 'private',
        'title': 'Redeploy queued',
        'content': 'Only you can see this',
        'embeds': <Object>[],
        'actions': <Object>[],
      },
    );
    final container = _appRigContainer(api);
    addTearDown(container.dispose);
    await _pumpChannelPage(tester, container);

    // A card-only message is not an empty bubble.
    expect(find.text('Deploy Bot'), findsOneWidget);
    expect(find.text('App'), findsOneWidget);
    expect(find.text('Build 42'), findsOneWidget);
    expect(find.textContaining('All green', findRichText: true), findsWidgets);
    expect(find.text('Branch'), findsOneWidget);
    expect(find.text('took 3m'), findsOneWidget);
    expect(find.text('Redeploy'), findsOneWidget);
    expect(find.text('Open logs'), findsOneWidget);

    await tester.tap(find.text('Redeploy'));
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 1));

    check(api.interactions).deepEquals(['app-1|message-1|redeploy']);
    expect(find.text('Redeploy queued'), findsOneWidget);
    expect(
      find.textContaining('Only you can see this', findRichText: true),
      findsWidgets,
    );
    expect(find.text('Only visible to you'), findsOneWidget);

    await tester.tap(find.text('Dismiss'));
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.text('Only visible to you'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('a thread shows app cards and keeps their private replies', (
    tester,
  ) async {
    final api = _ChannelApi(
      threadMessages: [
        {..._appCardMessageJson(), 'id': 'reply-1', 'parent_id': 'message-1'},
      ],
      interactionResponse: {'type': 'error', 'visibility': 'private'},
    );
    final container = _appRigContainer(api);
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ThreadPanel(
            channelId: 'channel-1',
            parentMessage: ChannelMessage.fromJson(_messageJson('Parent')),
            onClose: () {},
            onReactionTap: (_, _) {},
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));

    expect(find.text('Build 42'), findsOneWidget);
    await tester.tap(find.text('Redeploy'));
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 1));

    check(api.interactions).deepEquals(['app-1|reply-1|redeploy']);
    // An error without text gets the web client's fallback.
    expect(
      find.text('The app could not complete this operation.'),
      findsOneWidget,
    );
    expect(find.text('Only visible to you'), findsOneWidget);
    // The reply belongs to this thread, not to the channel.
    check(
      container.read(channelAppRepliesProvider('channel-1', 'message-1')).keys,
    ).deepEquals(['reply-1:app-1']);
    check(container.read(channelAppRepliesProvider('channel-1', null)))
        .isEmpty();

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  // The list reuses its rows by position, so a card's button state must
  // follow its message when a newer one arrives above it.
  testWidgets('a failed press stays with its message when a new one arrives', (
    tester,
  ) async {
    final api = _ChannelApi(
      messages: [_appCardMessageJson()],
      interactionError: StateError('app unreachable'),
    );
    final container = _appRigContainer(api);
    addTearDown(container.dispose);
    await _pumpChannelPage(tester, container);
    const failed = 'Something went wrong. Please try again.';

    await tester.tap(find.text('Redeploy'));
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.text(failed), findsOneWidget);

    container
        .read(channelMessagesProvider('channel-1').notifier)
        .prependMessage(
          ChannelMessage.fromJson({
            ..._appCardMessageJson(),
            'id': 'message-2',
          }),
        );
    await tester.pump(const Duration(milliseconds: 1));

    final cards = find.ancestor(
      of: find.text(failed),
      matching: find.byType(ChannelAppMessageCards),
    );
    expect(cards, findsOneWidget);
    check(tester.widget<ChannelAppMessageCards>(cards).message.id)
        .equals('message-1');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('a channel reply to a button press is not shown in place', (
    tester,
  ) async {
    final api = _ChannelApi(
      messages: [_appCardMessageJson()],
      interactionResponse: {'type': 'message', 'visibility': 'channel'},
    );
    final container = _appRigContainer(api);
    addTearDown(container.dispose);
    await _pumpChannelPage(tester, container);

    await tester.tap(find.text('Redeploy'));
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 1));

    check(api.interactions).length.equals(1);
    // It arrives as a channel message over the socket instead.
    expect(find.text('Only visible to you'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  // routers/channels.py sends a failed app mention's error to the asker
  // alone as events:app.
  testWidgets('an events:app error shows under the message that asked', (
    tester,
  ) async {
    final socket = _AppSocket();
    final api = _ChannelApi(
      messages: [_messageJson('<@A:app-1|Deploy Bot> deploy')],
    );
    final container = _appRigContainer(api, socket: socket);
    addTearDown(container.dispose);
    await _pumpChannelPage(tester, container);
    await tester.pump(const Duration(milliseconds: 1));

    Map<String, dynamic> appEvent({String channelId = 'channel-1'}) => {
      'app_id': 'app-1',
      'app_name': 'Deploy Bot',
      'channel_id': channelId,
      'message_id': 'message-1',
      'parent_id': null,
      'reply': {'type': 'error', 'content': 'App error: App is inactive'},
    };
    socket.deliverApp(appEvent(channelId: 'channel-2'));
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.text('Only visible to you'), findsNothing);

    socket.deliverApp(appEvent());
    await tester.pump(const Duration(milliseconds: 1));

    expect(find.text('Only visible to you'), findsOneWidget);
    expect(find.text('Deploy Bot'), findsOneWidget);
    expect(
      find.textContaining('App is inactive', findRichText: true),
      findsWidgets,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('a reply to a card-only app message previews the card text', (
    tester,
  ) async {
    final api = _ChannelApi(
      messages: [
        {
          ..._messageJson('Thanks'),
          'id': 'message-2',
          'reply_to_id': 'message-1',
          // The slim reply preview keeps only the cards.
          'reply_to_message': {
            ..._appCardMessageJson(),
            'data': {
              'app': {
                'embeds': [
                  {'title': 'Build 42'},
                ],
              },
            },
          },
        },
      ],
    );
    final container = _appRigContainer(api);
    addTearDown(container.dispose);
    await _pumpChannelPage(tester, container);

    expect(find.text('Build 42'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('an app message is not editable while the user loads', (
    tester,
  ) async {
    final api = _ChannelApi(messages: [_appCardMessageJson()]);
    final userLoading = Completer<User?>();
    final container = _appRigContainer(api, user: userLoading.future);
    addTearDown(container.dispose);
    await _pumpChannelPage(tester, container);

    final labels = tester
        .widget<ConduitContextMenu>(find.byType(ConduitContextMenu).first)
        .actions
        .map((action) => action.label);
    check(labels).contains('Reply');
    check(labels).not((it) => it.contains('Edit'));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  // Open WebUI 0.12.1 ChannelMenu.svelte: All messages / Mentions only.
  testWidgets('the attachment button is a named button that opens its menu', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final container = _appRigContainer(_ChannelApi());
    addTearDown(container.dispose);
    await _pumpChannelPage(tester, container);
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(tester.element(find.byType(ChannelPage)))!;

    // The trigger is only an icon: assistive tech needs its name and action.
    final attach = find.bySemanticsLabel(l10n.attach);
    expect(
      tester.getSemantics(attach),
      isSemantics(label: l10n.attach, isButton: true, hasTapAction: true),
    );
    expect(find.text(l10n.camera), findsNothing);

    tester.semantics.tap(find.semantics.byLabel(l10n.attach));
    await tester.pumpAndSettle();
    // Named as the chat's attach panel names them: Files and Photos, as the
    // pickers they open are named.
    for (final item in [l10n.files, l10n.composerAttachPhotos, l10n.camera]) {
      expect(find.text(item), findsOneWidget);
    }
    expect(find.text(l10n.photo), findsNothing);
    semantics.dispose();
  });

  testWidgets('the channel menu sets notifications to mentions only', (
    tester,
  ) async {
    final api = _ChannelApi(
      channels: [
        {'id': 'channel-1', 'name': 'Initial channel'},
      ],
    );
    final container = _appRigContainer(api);
    addTearDown(container.dispose);
    await container.read(channelsListProvider.future);
    await _pumpChannelPage(tester, container);

    ConduitAdaptiveToolbarOverflowButton<String> menu() =>
        tester.widget<ConduitAdaptiveToolbarOverflowButton<String>>(
          find.byType(ConduitAdaptiveToolbarOverflowButton<String>),
        );
    Map<String, bool> checked() => {
      for (final item
          in menu().items.whereType<AdaptivePopupMenuItem<String>>())
        if (item.value!.startsWith('notify-')) item.value!: item.checked,
    };
    check(checked()).deepEquals({'notify-all': true, 'notify-mentions': false});

    menu().onSelected('notify-mentions');
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 1));

    check(api.muteRequests).deepEquals(['channel-1=true']);
    check(
      container.read(channelsListProvider).requireValue.single.isChannelMuted,
    ).isTrue();
    check(checked()).deepEquals({'notify-all': false, 'notify-mentions': true});

    // Choosing the current setting sends nothing.
    menu().onSelected('notify-mentions');
    await tester.pump(const Duration(milliseconds: 1));
    check(api.muteRequests).length.equals(1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  // The shell keeps a channel mounted out of sight once another page shows,
  // and a page pushed over it keeps it behind, so a slow Leave or Delete can
  // finish there.
  for (final action in ['leave', 'delete']) {
    for (final meanwhile in ['stays', 'switches', 'covers']) {
      testWidgets('a slow $action goes to the chat only from its channel '
          '(meanwhile the user $meanwhile)', (tester) async {
        final api = _HeldChannelApi(
          channels: [
            {'id': 'channel-1', 'name': 'Initial channel'},
          ],
        );
        final container = _appRigContainer(api);
        addTearDown(container.dispose);
        await container.read(channelsListProvider.future);
        final router = GoRouter(
          initialLocation: '/channel/channel-1',
          routes: [
            StatefulShellRoute.indexedStack(
              builder: (_, _, shell) => shell,
              branches: [
                StatefulShellBranch(
                  routes: [
                    GoRoute(
                      path: Routes.chat,
                      builder: (_, _) => const Scaffold(body: Text('Chat')),
                    ),
                    GoRoute(
                      path: Routes.channel,
                      name: RouteNames.channel,
                      builder: (_, state) =>
                          ChannelPage(channelId: state.pathParameters['id']!),
                    ),
                  ],
                ),
                StatefulShellBranch(
                  routes: [
                    GoRoute(
                      path: Routes.notes,
                      builder: (_, _) =>
                          const Scaffold(body: Text('Notes list')),
                    ),
                  ],
                ),
              ],
            ),
            GoRoute(
              path: Routes.profile,
              builder: (_, _) => const Scaffold(body: Text('Profile')),
            ),
          ],
        );
        addTearDown(router.dispose);
        NavigationService.attachRouter(router);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp.router(
              theme: AppTheme.light(TweakcnThemes.t3Chat),
              localizationsDelegates: conduitLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              routerConfig: router,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 1));

        tester
            .widget<ConduitAdaptiveToolbarOverflowButton<String>>(
              find.byType(ConduitAdaptiveToolbarOverflowButton<String>),
            )
            .onSelected(action);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        final l10n = AppLocalizations.of(
          tester.element(find.byType(ChannelPage)),
        )!;
        await tester.tap(find.text(l10n.confirm).last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        check(api.requests).deepEquals(['$action:channel-1']);

        switch (meanwhile) {
          case 'switches':
            router.go(Routes.notes);
          case 'covers':
            unawaited(router.push<void>(Routes.profile));
        }
        await tester.pumpAndSettle();
        api.held.complete();
        await tester.pump(const Duration(milliseconds: 1));
        await tester.pump(const Duration(milliseconds: 1));

        check(router.state.matchedLocation).equals(switch (meanwhile) {
          'switches' => Routes.notes,
          'covers' => Routes.profile,
          _ => Routes.chat,
        });
        // The channel is gone either way, and back no longer returns to it.
        check(container.read(channelsListProvider).requireValue).isEmpty();
        if (meanwhile == 'switches') {
          NavigationService.returnToPreviousPage(fallback: Routes.chat);
          await tester.pump(const Duration(milliseconds: 1));
          check(router.state.matchedLocation).equals(Routes.chat);
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      });
    }
  }

  testWidgets('channel route change clears the prior active channel', (
    tester,
  ) async {
    final secondResponse = Completer<Map<String, dynamic>>();
    final api = _RouteChangeChannelApi(secondResponse);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);

    Widget buildPage(String channelId) => UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ChannelPage(channelId: channelId),
      ),
    );

    await tester.pumpWidget(buildPage('channel-1'));
    await tester.pump(const Duration(milliseconds: 1));
    check(container.read(activeChannelProvider)?.name).equals('First channel');

    await tester.pumpWidget(buildPage('channel-2'));
    await tester.pump(const Duration(milliseconds: 1));
    check(container.read(activeChannelProvider)).isNull();

    secondResponse.complete({'id': 'channel-2', 'name': 'Second channel'});
    await tester.pump(const Duration(milliseconds: 1));
    check(container.read(activeChannelProvider)?.name).equals('Second channel');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
  testWidgets('the members button opens the searchable, pageable list with '
      'the opener\'s credentials', (tester) async {
    final api = _MemberChannelApi();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) => api.serverConfig),
        authTokenProvider3.overrideWithValue('token-a'),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChannelPage(channelId: 'channel-1'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));

    await tester.tap(find.byIcon(Icons.people_outline));
    await tester.pumpAndSettle();

    // The interactive sheet, not a first-page-only static one: it has search
    // and a way to reach the next page.
    expect(find.byKey(const Key('channel-members-list')), findsOneWidget);
    expect(find.byType(TextField), findsWidgets);
    expect(find.text('Members (65)'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.byKey(const Key('channel-members-load-more')),
      200,
      scrollable: find.descendant(
        of: find.byKey(const Key('channel-members-list')),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.tap(find.byKey(const Key('channel-members-load-more')));
    await tester.pumpAndSettle();
    check(api.memberReads.map((read) => read.page)).deepEquals([1, 2]);

    await tester.enterText(find.byType(TextField).last, 'Person 004');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    check(api.memberReads.last.query).equals('Person 004');
    check(api.memberReads.last.page).equals(1);

    // Every read was bound to the credentials captured when the sheet opened.
    check(api.memberReads.map((read) => read.snapshot))
        .every((it) => it.isNotNull());
  });

  testWidgets('the count refresh after removing a member is bound to the '
      'opener\'s credentials', (tester) async {
    final api = _MemberChannelApi();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        activeServerProvider.overrideWith((ref) => api.serverConfig),
        authTokenProvider3.overrideWithValue('token-a'),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'user-1',
            username: 'user-1',
            email: 'user-1@example.test',
            role: 'user',
          ),
        ),
        // Advanced stays off: removing a member does not depend on it.
        appSettingsProvider.overrideWith(_Settings.new),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const ChannelPage(channelId: 'channel-1'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));
    // The page's own load is an ordinary read.
    check(api.channelReadSnapshots).deepEquals([null]);

    // The members button names itself for VoiceOver and TalkBack.
    final semantics = tester.ensureSemantics();
    expect(find.bySemanticsLabel(RegExp(r'^Members \(\d+\)$')), findsWidgets);
    semantics.dispose();

    await tester.tap(find.byIcon(Icons.people_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('channel-member-remove-user-3')));
    await tester.pumpAndSettle();
    // Removing asks first.
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();

    check(api.removals.map((r) => r.userIds)).deepEquals([
      ['user-3'],
    ]);
    // The refresh that follows is the second channel read, and it carries the
    // snapshot captured when the sheet opened.
    check(api.channelReadSnapshots).length.equals(2);
    check(api.channelReadSnapshots.last).isNotNull();
    check(api.removals.single.snapshot).isNotNull();
  });
}

class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
}

const _initialChannel = {'id': 'channel-1', 'name': 'Initial channel'};

Map<String, dynamic> _channelJson(String name) =>
    {..._initialChannel, 'name': name, 'write_access': true};

Map<String, dynamic> _messageJson(String content) => {
  'id': 'message-1',
  'channel_id': 'channel-1',
  'user_id': 'user-1',
  'content': content,
  'user': {'id': 'user-1', 'name': 'Alice', 'email': 'alice@example.test'},
};

Map<String, dynamic> _appCardMessageJson() => {
  'id': 'message-1',
  'channel_id': 'channel-1',
  'user_id': null,
  'app_id': 'app-1',
  'content': '',
  'user': {'id': 'app-1', 'name': 'Deploy Bot', 'role': 'app'},
  'data': {
    'app': {
      'embeds': [
        {
          'title': 'Build 42',
          'description': 'All green',
          'footer': {'text': 'took 3m'},
          'fields': [
            {'name': 'Branch', 'value': 'main', 'inline': true},
          ],
        },
      ],
      'actions': [
        {'action_id': 'redeploy', 'label': 'Redeploy', 'context': {}},
        {'label': 'Open logs', 'url': 'https://ci.example/42/logs'},
      ],
    },
  },
};

ProviderContainer _appRigContainer(
  _ChannelApi api, {
  SocketService? socket,
  Future<User?>? user,
}) => ProviderContainer(
  overrides: [
    apiServiceProvider.overrideWithValue(api),
    currentUserProvider.overrideWith(
      (ref) =>
          user ??
          Future<User?>.value(
            const User(
              id: 'user-1',
              username: 'alice',
              email: 'alice@example.test',
              name: 'Alice',
              role: 'user',
            ),
          ),
    ),
    socketServiceProvider.overrideWithValue(socket),
    userPermissionsProvider.overrideWith(
      (ref) async => const <String, dynamic>{},
    ),
  ],
);

Future<void> _pumpChannelPage(
  WidgetTester tester,
  ProviderContainer container,
) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const ChannelPage(channelId: 'channel-1'),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 1));
}

/// A socket that delivers `events:app` to the page and takes the channel
/// subscription without delivering anything on it.
class _AppSocket implements SocketService {
  final List<SocketAppEventHandler> _appHandlers = [];

  // The server of [_ChannelApi], so chat providers see one owner.
  @override
  final ServerConfig serverConfig = const ServerConfig(
    id: 'test-server',
    name: 'Test Server',
    url: 'https://example.com',
  );

  @override
  bool get isConnected => false;

  void deliverApp(Map<String, dynamic> event) {
    for (final handler in List.of(_appHandlers)) {
      handler(event);
    }
  }

  @override
  SocketEventSubscription addAppEventHandler(SocketAppEventHandler handler) {
    _appHandlers.add(handler);
    return SocketEventSubscription(() => _appHandlers.remove(handler));
  }

  @override
  SocketEventSubscription addChannelEventHandler({
    String? conversationId,
    String? sessionId,
    bool requireFocus = true,
    required SocketChannelEventHandler handler,
  }) => SocketEventSubscription(() {});

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _MutableChannelApiOwner extends Notifier<ApiService?> {
  @override
  ApiService? build() => null;

  void set(ApiService? value) => state = value;
}

class _MutableChannelAuthEpoch extends Notifier<Object> {
  @override
  Object build() => Object();

  void rotate() => state = Object();

  void set(Object value) => state = value;
}

class _ChannelApi extends ApiService {
  _ChannelApi({
    this.firstResponse,
    this.sendResponse,
    this.channelName = 'Initial channel',
    this.messages = const [],
    this.threadMessages = const [],
    this.channels = const [_initialChannel],
    this.interactionResponse = const {'type': 'ack'},
    this.interactionError,
  }) : super(
         serverConfig: const ServerConfig(
           id: 'test-server',
           name: 'Test Server',
           url: 'https://example.com',
         ),
         workerManager: WorkerManager(),
       );

  final Completer<Map<String, dynamic>>? firstResponse;
  final Completer<Map<String, dynamic>>? sendResponse;
  final String channelName;
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> threadMessages;
  final List<Map<String, dynamic>> channels;
  final Map<String, dynamic> interactionResponse;
  final Object? interactionError;
  final List<String> reactedMessageIds = [];
  final List<String> interactions = [];
  final List<String> muteRequests = [];
  int getChannelCalls = 0;
  int postChannelMessageCalls = 0;
  int addMessageReactionCalls = 0;

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) {
    getChannelCalls += 1;
    return firstResponse?.future ??
        Future<Map<String, dynamic>>.value(_channelJson(channelName));
  }

  @override
  Future<List<Map<String, dynamic>>> getChannelMessages(
    String channelId, {
    int skip = 0,
    int limit = 50,
  }) async => messages;

  @override
  Future<List<Map<String, dynamic>>> getMessageThread(
    String channelId,
    String messageId, {
    int skip = 0,
    int limit = 50,
  }) async => threadMessages;

  @override
  Future<Map<String, dynamic>> postChannelMessage(
    String channelId, {
    required String content,
    String? tempId,
    String? replyToId,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) {
    postChannelMessageCalls += 1;
    return sendResponse?.future ??
        Future<Map<String, dynamic>>.value(_messageJson(content));
  }

  @override
  Future<bool> addMessageReaction(
    String channelId,
    String messageId,
    String name,
  ) async {
    addMessageReactionCalls += 1;
    reactedMessageIds.add(messageId);
    return true;
  }

  @override
  Future<(List<Map<String, dynamic>>, bool)> getChannels() async =>
      (channels, true);

  @override
  Future<Map<String, dynamic>> createAppInteraction(
    String appId, {
    required String messageId,
    required String actionId,
  }) async {
    interactions.add('$appId|$messageId|$actionId');
    if (interactionError case final error?) throw error;
    return interactionResponse;
  }

  @override
  Future<bool> updateMemberMuteStatus(
    String channelId, {
    required bool isChannelMuted,
  }) async {
    muteRequests.add('$channelId=$isChannelMuted');
    return isChannelMuted;
  }

  @override
  Future<Map<String, dynamic>> getUserPermissions({
    ApiAuthSnapshot? authSnapshot,
  }) async => const {};

  @override
  Future<Map<String, dynamic>> getUserSettings({
    ApiAuthSnapshot? authSnapshot,
  }) async => const {};
}

/// Holds Leave and Delete until [held] completes.
class _HeldChannelApi extends _ChannelApi {
  _HeldChannelApi({super.channels});

  final held = Completer<void>();
  final requests = <String>[];

  @override
  Future<void> deleteChannel(String channelId) {
    requests.add('delete:$channelId');
    return held.future;
  }

  @override
  Future<bool> updateMemberActiveStatus(
    String channelId, {
    required bool isActive,
  }) async {
    requests.add('leave:$channelId');
    await held.future;
    return true;
  }
}

class _RouteChangeChannelApi extends _ChannelApi {
  _RouteChangeChannelApi(this.secondResponse);

  final Completer<Map<String, dynamic>> secondResponse;

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) {
    if (channelId == 'channel-2') return secondResponse.future;
    return Future<Map<String, dynamic>>.value({
      'id': channelId,
      'name': 'First channel',
      'write_access': true,
    });
  }
}

class _MemberChannelApi extends _ChannelApi {
  _MemberChannelApi();

  final List<({int page, String? query, ApiAuthSnapshot? snapshot})>
  memberReads = [];

  final List<ApiAuthSnapshot?> channelReadSnapshots = [];
  final List<({List<String> userIds, ApiAuthSnapshot? snapshot})> removals = [];

  @override
  Future<Map<String, dynamic>> getChannel(
    String channelId, {
    ApiAuthSnapshot? authSnapshot,
  }) async {
    channelReadSnapshots.add(authSnapshot);
    return {
      'id': channelId,
      'name': 'Team',
      'type': 'group',
      'user_id': 'user-1',
      'is_manager': true,
      'user_count': 65,
    };
  }

  @override
  Future<void> removeChannelMembers(
    String channelId, {
    required List<String> userIds,
    ApiAuthSnapshot? authSnapshot,
  }) async => removals.add((userIds: userIds, snapshot: authSnapshot));

  @override
  Future<Map<String, dynamic>> getChannelMembers(
    String channelId, {
    String? query,
    String? orderBy,
    String? direction,
    int page = 1,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    memberReads.add((page: page, query: query, snapshot: authSnapshot));
    if (query != null) {
      return {
        'users': [_memberJson(4)],
        'total': 1,
      };
    }
    final first = (page - 1) * 30 + 1;
    return {
      'users': [
        for (var n = first; n < first + 30 && n <= 65; n++) _memberJson(n),
      ],
      'total': 65,
    };
  }
}

Map<String, dynamic> _memberJson(int n) => {
  'id': 'user-$n',
  'name': 'Person ${n.toString().padLeft(3, '0')}',
  'role': 'user',
};
