import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/machine_id.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

final _loom = [
  TerminalServerInfo(
    kind: TerminalServerKind.system,
    selectionId: 'loom',
    systemServerId: 'loom',
    baseUrl: Uri.parse('https://terminals.example.test'),
    name: 'Loom room',
  ),
];

/// A list of terminals that comes, or fails, as the test says.
final class _Terminals extends Fake implements TerminalService {
  _Terminals(this.list);

  final Future<List<TerminalServerInfo>> Function() list;
  var reads = 0;

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() {
    reads++;
    return list();
  }
}

/// A chat on the terminal `loom`.
(ComposerService, ProviderContainer) _composer(
  _Terminals terminals,
  void Function(String chatId) terminalKnown,
) {
  final container = ProviderContainer(
    overrides: [
      apiServiceProvider.overrideWithValue(null),
      isAuthenticatedProvider2.overrideWithValue(false),
      chatsHaveTheirOwnTerminalProvider.overrideWithValue(true),
      terminalServiceProvider.overrideWithValue(terminals),
      modelsProvider.overrideWith(_Models.new),
      toolsListProvider.overrideWith(_NoTools.new),
    ],
  );
  addTearDown(container.dispose);
  final composer = ComposerService(
    container,
    terminalKnown: terminalKnown,
    readChat: (id) async => Conversation(
      id: id,
      title: 'Tides',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      metadata: const {kChatMachineMetadataKey: 'loom'},
    ),
    modelNow: (_) async => 'tide',
  );
  return (composer, container);
}

class _NoTools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const [];
}

class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [Model(id: 'tide', name: 'Tide')];
}

void main() {
  const query = ComposerOptionsQuery(chatId: 'tides', modelId: 'tide');

  for (final comes in [true, false]) {
    test('a window is told when the list that its chat\'s terminal waited for '
        '${comes ? 'is here after all' : 'failed after all, but not'}', () {
      fakeAsync((async) {
        final listed = Completer<List<TerminalServerInfo>>();
        final told = <String>[];
        final (composer, _) = _composer(
          _Terminals(() => listed.future),
          told.add,
        );
        ChatTerminal? ticked() {
          ComposerOptions? options;
          composer.options(query).then((it) => options = it);
          async.elapse(const Duration(seconds: 20));
          return options!.chatTerminal;
        }

        check(ticked()).equals(const ChatTerminal());
        check(told).isEmpty();
        comes
            ? listed.complete(_loom)
            : listed.completeError(StateError('offline'));
        async.flushMicrotasks();
        check(told).deepEquals([if (comes) 'tides']);
        check(ticked()).equals(ChatTerminal(id: comes ? 'loom' : null));
        check(told).length.equals(comes ? 1 : 0);
      });
    });
  }

  for (final windows in [1, 2]) {
    test('a list that is late every time: $windows with the chat open ask once more, '
        'and it is ticked', () {
      fakeAsync((async) {
        var reads = 0;
        final terminals = _Terminals(
          // The second read begins as the first ends, as the account's reads do.
          () => Future.delayed(
            Duration(seconds: 4 * ++reads),
            () => _loom,
          ),
        );
        final ticked = List<ChatTerminal?>.filled(windows, null);
        var asked = 0, told = 0;
        late final ComposerService composer;
        void ask() {
          for (var window = 0; window < windows; window++) {
            asked++;
            composer
                .options(query)
                .then((options) => ticked[window] = options.chatTerminal);
          }
        }

        composer = _composer(terminals, (_) {
          told++;
          if (told < 20) ask();
        }).$1;
        ask();
        async.elapse(const Duration(seconds: 3));
        check(ticked).every((it) => it.equals(const ChatTerminal()));
        async.elapse(const Duration(minutes: 2));
        check(ticked).every((it) => it.equals(const ChatTerminal(id: 'loom')));
        // Each window's own question was late; they are told once, and ask once more.
        check(told).equals(1);
        check(terminals.reads).equals(windows);
        check(asked).equals(windows * 2);
      });
    });
  }

  for (final later in const [
    Duration(seconds: 2),
    Duration(milliseconds: 3500),
  ]) {
    test('a window that asks ${later.inMilliseconds} ms after another, and doesn\'t '
        'hear the news before it is answered, has the tick as well', () {
      fakeAsync((async) {
        var reads = 0;
        final terminals = _Terminals(
          () => Future.delayed(Duration(seconds: 4 * ++reads), () => _loom),
        );
        final ticked = <ChatTerminal?>[null, null];
        var asked = 0, told = 0;
        late final ComposerService composer;
        void ask(int window) {
          asked++;
          composer
              .options(query)
              .then((options) => ticked[window] = options.chatTerminal);
        }

        composer = _composer(terminals, (_) {
          told++;
          // As the Mac's window does (`ComposerStore::chats_changed`).
          for (final (window, shown) in ticked.indexed) {
            if (shown != null && told < 20) ask(window);
          }
        }).$1;
        ask(0);
        async.elapse(later);
        ask(1);
        async.elapse(const Duration(seconds: 20));
        check(ticked).every((it) => it.equals(const ChatTerminal(id: 'loom')));
        final before = (told, asked, terminals.reads);
        check(before).equals((1, 3, 2));
        async.elapse(const Duration(minutes: 2));
        check((told, asked, terminals.reads)).equals(before);
      });
    });
  }

  test('the list that came late is for the question asked then, and for the account '
      'that read it', () {
    for (final (wait, signsIn, reads) in [
      (Duration.zero, false, 1),
      (Duration.zero, true, 2),
      (const Duration(minutes: 2), false, 2),
    ]) {
      fakeAsync((async) {
        final terminals = _Terminals(
          () => Future.delayed(const Duration(seconds: 4), () => _loom),
        );
        final (composer, container) = _composer(terminals, (_) {});
        void ask() {
          composer.options(query).ignore();
          async.elapse(const Duration(seconds: 10));
        }

        ask();
        if (signsIn) container.invalidate(openWebUiAuthSessionEpochProvider);
        async.elapse(wait);
        ask();
        check(terminals.reads).equals(reads);
        ask();
        check(terminals.reads).equals(reads + (reads == 1 ? 1 : 0));
      });
    }
  });
}
