import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/librechat_memory_settings_pages.dart';
import 'package:conduit/features/settings/settings_page_module.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_capabilities.dart';
import 'package:conduit_core/features/librechat/models/librechat_prompts.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_memories_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final AppLocalizations _l10n = AppLocalizationsEn();

const _all = LibreChatCapabilities(
  memories: true,
  createMemories: true,
  updateMemories: true,
  optOutMemories: true,
);

final _work = '${libreChatMemoryPagePrefix}work';

void main() {
  testWidgets('the page shows the memories with their budget, and a new one '
      'saves by key', (tester) async {
    final rig = await _open(tester, {'work': 'Engineer'});

    final list = rig.page(libreChatMemoriesPageId);
    final manage = list.sections.last;
    expect(manage.footer, _l10n.libreChatMemoryUsage(5, 20));
    expect(manage.items.map((row) => row.title), ['Add Memory', 'work']);
    expect(manage.items.last.subtitle, 'Engineer');

    await rig.openPage(libreChatMemoryNewPageId);
    await rig.change(
      libreChatMemoryRowId('key', libreChatMemoryNewPageId),
      'tone',
    );
    await rig.change(
      libreChatMemoryRowId('value', libreChatMemoryNewPageId),
      'Concise',
    );
    await rig.change(
      libreChatMemoryRowId('save', libreChatMemoryNewPageId),
      true,
    );

    expect(rig.memories.saves.single, (
      originalKey: null,
      key: 'tone',
      value: 'Concise',
    ));
    expect(rig.closed, [libreChatMemoryNewPageId]);
  });

  testWidgets('a key is needed before anything is sent', (tester) async {
    final rig = await _open(tester, {});
    await rig.openPage(libreChatMemoryNewPageId);

    await rig.change(
      libreChatMemoryRowId('value', libreChatMemoryNewPageId),
      'Concise',
    );
    await rig.change(
      libreChatMemoryRowId('save', libreChatMemoryNewPageId),
      true,
    );

    expect(rig.memories.saves, isEmpty);
    expect(
      rig.rows(libreChatMemoryNewPageId).first.title,
      _l10n.libreChatMemoryKeyRequired,
    );
  });

  testWidgets('a memory saved closes its page at once; refused, that is told, '
      'and the page has the words and the reason again', (tester) async {
    for (final (page, key, value, reason) in [
      (_work, 'work', '', 'A memory needs a value.'),
      (_work, 'job', 'Engineer', 'Memory with this key already exists.'),
      (libreChatMemoryNewPageId, 'tone', 'Concise', 'Too many memories.'),
    ]) {
      final rig = await _open(tester, {'work': 'Engineer'}, refusal: reason);
      await rig.openPage(page);
      await rig.change(libreChatMemoryRowId('key', page), key);
      await rig.change(libreChatMemoryRowId('value', page), value);
      final gate = rig.memories.saveGate = Completer<void>();

      await rig.change(libreChatMemoryRowId('save', page), true);
      expect(rig.closed, [page]);
      expect(rig.said, isEmpty);

      gate.complete();
      await tester.pump();
      final told = 'A change wasn\'t saved.\nLibreChat says: "$reason"';
      expect(rig.said, [told]);
      expect(rig.memories.saves.single.value, value);

      await rig.openPage(libreChatMemoriesPageId);
      await rig.openPage(page);
      expect(rig.rows(page).first.title, told);
      Object? field(String name) => rig
          .rows(page)
          .singleWhere((row) => row.id == libreChatMemoryRowId(name, page))
          .value;
      expect((field('key'), field('value')), (key, value));
    }
  });

  testWidgets('a refusal that comes after something newer was asked of the memory '
      'leaves nothing on its page', (tester) async {
    for (final newer in ['save', 'delete']) {
      final rig = await _open(tester, {'work': 'Engineer'});
      await rig.openPage(_work);
      await rig.change(libreChatMemoryRowId('value', _work), 'Older');
      final older = rig.memories.saveGate = Completer<void>();
      await rig.change(libreChatMemoryRowId('save', _work), true);

      await rig.openPage(libreChatMemoriesPageId);
      await rig.openPage(_work);
      await rig.change(libreChatMemoryRowId('value', _work), 'Newer');
      rig.memories
        ..saveGate = null
        ..deleteGate = Completer<void>();
      await rig.change(libreChatMemoryRowId(newer, _work), true);
      older.completeError(
        const LibreChatApiException(message: 'No.', said: true),
      );
      await tester.pump();
      expect(rig.said, hasLength(1));

      for (final page in [_work, libreChatMemoryNewPageId]) {
        await rig.openPage(libreChatMemoriesPageId);
        await rig.openPage(page);
        final shown = rig.rows(page).map((row) => '${row.title} ${row.value}');
        expect(shown.join(), isNot(contains('Older')));
        expect(shown.join(), isNot(contains('No.')));
      }
    }
  });

  testWidgets('one that is deleted while it is still being added, or renamed, leaves '
      'nothing typed either', (tester) async {
    for (final (page, key) in [(libreChatMemoryNewPageId, 'tone'), (_work, 'job')]) {
      final rig = await _open(tester, {'work': 'Engineer'});
      rig.memories.showsAtOnce = true;
      await rig.openPage(page);
      await rig.change(libreChatMemoryRowId('key', page), key);
      await rig.change(libreChatMemoryRowId('value', page), 'Older');
      final saving = rig.memories.saveGate = Completer<void>();
      await rig.change(libreChatMemoryRowId('save', page), true);
      await rig.openPage(libreChatMemoriesPageId);
      final shown = '$libreChatMemoryPagePrefix$key';
      await rig.openPage(shown);
      await rig.change(libreChatMemoryRowId('delete', shown), true);
      expect(rig.memories.deleted, [key]);
      saving.completeError(
        const LibreChatApiException(message: 'No.', said: true),
      );
      await tester.pump();

      await rig.openPage(libreChatMemoriesPageId);
      await rig.openPage(page);
      final rows = rig.rows(page).map((row) => '${row.title} ${row.value}');
      expect(rows.join(), isNot(contains('Older')));
    }
  });

  testWidgets('a refusal is not told once another account came while the list was '
      'drawn', (tester) async {
    final rig = await _open(tester, {'work': 'Engineer'}, refusal: 'No.');
    await rig.openPage(_work);
    await rig.change(libreChatMemoryRowId('value', _work), 'Sailor');
    final answer = rig.memories.saveGate = Completer<void>();
    await rig.change(libreChatMemoryRowId('save', _work), true);
    (rig.container.read(settingsSurfaceProvider) as _Surface).drawing =
        rig.switchAccount;
    answer.complete();
    await tester.pump();
    expect(rig.said, isEmpty);
  });

  testWidgets('what was typed for a memory, or for a new one, and refused as its key is '
      'taken, outlasts the delete of the memory that has the key', (tester) async {
    for (final page in [_work, libreChatMemoryNewPageId]) {
      final rig = await _open(tester, {
        'work': 'Engineer',
        'job': 'Painter',
      }, refusal: 'Taken.');
      await rig.openPage(page);
      await rig.change(libreChatMemoryRowId('key', page), 'job');
      await rig.change(libreChatMemoryRowId('value', page), 'Sailor');
      await rig.change(libreChatMemoryRowId('save', page), true);
      await tester.pump();
      expect(rig.said, hasLength(1));

      const other = '${libreChatMemoryPagePrefix}job';
      await rig.openPage(libreChatMemoriesPageId);
      await rig.openPage(other);
      await rig.change(libreChatMemoryRowId('delete', other), true);
      await rig.openPage(libreChatMemoriesPageId);
      await rig.openPage(page);
      expect(
        rig.rows(page).map((row) => row.value),
        contains('Sailor'),
        reason: page,
      );
    }
  });

  testWidgets('two memories added one after the other, and both refused, are each '
      'there to add again', (tester) async {
    final rig = await _open(tester, {}, refusal: 'Too many memories.');
    const page = libreChatMemoryNewPageId;
    final gate = rig.memories.saveGate = Completer<void>();
    for (final key in ['tone', 'pace']) {
      await rig.openPage(libreChatMemoriesPageId);
      await rig.openPage(page);
      await rig.change(libreChatMemoryRowId('key', page), key);
      await rig.change(libreChatMemoryRowId('save', page), true);
    }
    gate.complete();
    await tester.pump();
    final again = <Object?>[];
    for (var i = 0; i < 2; i++) {
      await rig.openPage(libreChatMemoriesPageId);
      await rig.openPage(page);
      again.add(
        rig
            .rows(page)
            .singleWhere((row) => row.id == libreChatMemoryRowId('key', page))
            .value,
      );
    }
    expect(again, unorderedEquals(['tone', 'pace']));
  });

  testWidgets('what one account typed is on no page of the next', (
    tester,
  ) async {
    final rig = await _open(tester, {'work': 'Engineer'}, refusal: 'No.');
    await rig.openPage(_work);
    await rig.change(libreChatMemoryRowId('value', _work), 'Secret');
    await rig.change(libreChatMemoryRowId('save', _work), true);
    await tester.pump();
    expect(rig.said, hasLength(1));

    rig.switchAccount();
    await rig.openPage(libreChatMemoriesPageId);
    await rig.openPage(_work);
    expect(rig.rows(_work).map((row) => row.value), isNot(contains('Secret')));
  });

  testWidgets('the switch goes over at once with the words under it, and back '
      'with the reason where it is refused', (tester) async {
    final rig = await _open(tester, {'work': 'Engineer'});
    (Object?, String?) shown() {
      final section = rig
          .page(libreChatMemoriesPageId)
          .sections
          .singleWhere(
            (it) => it.items.any((row) => row.id == libreChatMemoriesEnabledId),
          );
      return (section.items.single.value, section.footer);
    }

    final answer = rig.memories.switching = Completer<bool>();
    await rig.change(libreChatMemoriesEnabledId, false);
    expect(shown(), (false, _l10n.memoryDisabledDescription));

    answer.completeError(
      const LibreChatApiException(message: 'Not for this role.', said: true),
    );
    await tester.pump();
    await tester.pump();
    expect(shown(), (true, _l10n.memoryEnabledDescription));
    expect(
      rig.rows(libreChatMemoriesPageId).first.title,
      contains('Not for this role.'),
    );
  });

  testWidgets('a page left open across an account switch says so and sends '
      'nothing', (tester) async {
    final rig = await _open(tester, {'work': 'Engineer'});
    await rig.openPage(_work);

    rig.switchAccount();
    await rig.change(libreChatMemoryRowId('save', _work), true);
    await rig.change(libreChatMemoryRowId('delete', _work), true);

    expect(
      rig.rows(_work).first.title,
      _l10n.personalizationMemoryAccountChanged,
    );
    expect(rig.memories.saves, isEmpty);
    expect(rig.memories.deleted, isEmpty);
  });

  testWidgets('Open WebUI taking charge while a page is open says so and '
      'sends nothing', (tester) async {
    final rig = await _open(tester, {'work': 'Engineer'});
    await rig.openPage(_work);

    rig.primary.use(PrimaryAccountKind.openWebUi);
    await rig.change(libreChatMemoryRowId('save', _work), true);

    expect(
      rig.rows(_work).first.title,
      _l10n.personalizationMemoryAccountChanged,
    );
    expect(rig.memories.saves, isEmpty);
  });

  testWidgets('a row drawn before Open WebUI took charge opens on no '
      'LibreChat memories', (tester) async {
    final rig = await _open(tester, {'work': 'Engineer'});
    final reads = rig.memories.reads;

    rig.primary.use(PrimaryAccountKind.openWebUi);
    await rig.openPage(libreChatMemoriesPageId);

    expect(rig.memories.reads, reads);
    final titles = rig.rows(libreChatMemoriesPageId).map((row) => row.title);
    expect(titles.first, _l10n.personalizationMemoryAccountChanged);
    expect(titles, isNot(contains('work')));
  });

  testWidgets('a save answered once its page is open again leaves the new visit '
      'alone', (tester) async {
    final rig = await _open(tester, {'work': 'Engineer'});
    const page = libreChatMemoryNewPageId;
    await rig.openPage(page);
    await rig.change(libreChatMemoryRowId('key', page), 'tone');
    await rig.change(libreChatMemoryRowId('value', page), 'Concise');
    final gate = rig.memories.saveGate = Completer<void>();
    await rig.change(libreChatMemoryRowId('save', page), true);
    expect(rig.closed, [page]);

    // Back on the list, then Add Memory again, before the save is answered.
    await rig.openPage(libreChatMemoriesPageId);
    await rig.openPage(page);
    gate.complete();
    await tester.pump();

    expect(rig.memories.saves, hasLength(1));
    expect(rig.closed, [page]);
  });

  testWidgets('delete asks first, then deletes and goes back', (tester) async {
    final rig = await _open(tester, {'work': 'Engineer'});
    await rig.openPage(_work);

    final delete = rig
        .rows(_work)
        .singleWhere((row) => row.id == libreChatMemoryRowId('delete', _work));
    expect(delete.confirmMessage, _l10n.deleteMemoryConfirm);
    await rig.change(delete.id, true);

    expect(rig.memories.deleted, ['work']);
    expect(rig.closed, [_work]);
  });

  testWidgets('a memory deleted leaves its page at once, and is said by name '
      'when that is refused', (tester) async {
    final rig = await _open(tester, {'work': 'Engineer'});
    await rig.openPage(_work);
    final answer = rig.memories.deleteGate = Completer<void>();

    await rig.change(libreChatMemoryRowId('delete', _work), true);
    expect(rig.closed, [_work]);
    expect(rig.said, isEmpty);
    Iterable<String?> listed() =>
        rig.rows(libreChatMemoriesPageId).map((row) => row.title);
    await rig.openPage(libreChatMemoriesPageId);
    expect(listed(), isNot(contains('work')));

    answer.completeError(
      const LibreChatApiException(message: 'Not for you.', said: true),
    );
    await tester.pump();
    expect(listed(), contains('work'));
    expect(rig.said.single, contains(_l10n.deleteRefused('work')));
    expect(rig.said.single, contains('Not for you.'));
  });

  testWidgets('a refused delete is not told to the account whose list was '
      'opened since', (tester) async {
    final rig = await _open(tester, {'work': 'Engineer'});
    await rig.openPage(_work);
    final answer = rig.memories.deleteGate = Completer<void>();
    await rig.change(libreChatMemoryRowId('delete', _work), true);
    rig.switchAccount();
    await rig.openPage(libreChatMemoriesPageId);

    answer.completeError(const LibreChatApiException(message: 'No.'));
    await tester.pump();
    expect(rig.said, isEmpty);
  });

  testWidgets('without leave to change memories, rows only read and the '
      'switch is a value', (tester) async {
    final rig = await _open(tester, {
      'work': 'Engineer',
    }, capabilities: const LibreChatCapabilities(memories: true));

    final rows = rig.rows(libreChatMemoriesPageId);
    expect(rows.map((row) => row.title), isNot(contains('Add Memory')));
    expect(
      rows.singleWhere((row) => row.title == 'work').kind,
      NativeSheetItemKind.info,
    );
    expect(
      rows.singleWhere((row) => row.id == libreChatMemoriesEnabledId).kind,
      NativeSheetItemKind.info,
    );
  });

  testWidgets('a stale editor cannot bypass read-only memory permissions', (
    tester,
  ) async {
    final rig = await _open(tester, {
      'work': 'Orchid',
    }, capabilities: const LibreChatCapabilities(memories: true));
    await rig.openPage(_work);
    await rig.change(libreChatMemoryRowId('save', _work), true);
    await rig.change(libreChatMemoryRowId('delete', _work), true);
    expect(rig.memories.saves, isEmpty);
    expect(rig.memories.deleted, isEmpty);
  });

  testWidgets('a server that offers no memories says so, and is not asked '
      'for them', (tester) async {
    final rig = await _open(
      tester,
      {},
      capabilities: const LibreChatCapabilities(),
    );

    expect(rig.rows(libreChatMemoriesPageId).map((row) => row.title), [
      _l10n.nativeSheetOptionUnavailable,
    ]);
    expect(rig.memories.reads, 0);
  });

  testWidgets('a failed read says so and offers Retry, which reads again', (
    tester,
  ) async {
    final rig = await _open(tester, {'work': 'Engineer'}, failedReads: 1);

    expect(rig.rows(libreChatMemoriesPageId).map((row) => row.id), [
      '$libreChatMemoriesPageId-notice',
      libreChatMemoriesRetryId,
    ]);

    await rig.change(libreChatMemoriesRetryId, true);
    // Retry reads again away from the row queue.
    await rig.until(
      () => rig
          .rows(libreChatMemoriesPageId)
          .any((row) => row.id == '${libreChatMemoryPagePrefix}work'),
    );
    expect(rig.memories.reads, 2);
  });
}

/// Memories kept in the test, standing in for the server.
final class _FakeMemories extends LibreChatMemoriesController {
  _FakeMemories(this.saved, {this.refusal, this.failedReads = 0});

  final Map<String, String> saved;
  final String? refusal;

  /// Thrown by the next save in its place, when set.
  LibreChatApiException? failure;
  final List<({String? originalKey, String key, String value})> saves = [];

  /// Holds a save back until completed, when set.
  Completer<void>? saveGate;
  final List<String> deleted = [];

  /// Holds a delete back until completed, when set.
  Completer<void>? deleteGate;
  String? _leaving;

  /// How many reads fail before one succeeds.
  int failedReads;

  /// How many times the memories were read.
  int reads = 0;

  @override
  Future<LibreChatMemoryState> build() async {
    reads++;
    if (failedReads > 0) {
      failedReads--;
      throw const LibreChatApiException(message: 'Unavailable');
    }
    return _read();
  }

  LibreChatMemoryState _read() => LibreChatMemoryState(
    memories: LibreChatMemories(
      memories: [
        for (final entry in saved.entries)
          if (entry.key != _leaving)
            LibreChatMemory(key: entry.key, value: entry.value, tokenCount: 5),
      ],
      totalTokens: saved.length * 5,
      tokenLimit: 20,
    ),
    enabled: true,
  );

  @override
  Future<void> save({
    String? originalKey,
    required String key,
    required String value,
  }) async {
    saves.add((originalKey: originalKey, key: key, value: value));
    final before = {...saved};
    if (showsAtOnce) _put(originalKey, key, value);
    try {
      await saveGate?.future;
    } catch (_) {
      if (showsAtOnce) {
        saved
          ..clear()
          ..addAll(before);
      }
      rethrow;
    }
    if (failure case final failure?) throw failure;
    final refusal = this.refusal;
    if (refusal != null) {
      throw LibreChatApiException(message: refusal, said: true);
    }
    _put(originalKey, key, value);
    ref.invalidateSelf();
  }

  /// Whether a save shows before it is answered.
  var showsAtOnce = false;

  void _put(String? originalKey, String key, String value) {
    saved
      ..remove(originalKey)
      ..[key] = value;
    state = AsyncData(_read());
  }

  /// What the switch is told, when set; it shows at once either way.
  Completer<bool>? switching;

  @override
  Future<bool> setEnabled(bool enabled) async {
    LibreChatMemoryState turned(bool on) =>
        LibreChatMemoryState(memories: _read().memories, enabled: on);
    state = AsyncData(turned(enabled));
    try {
      return await switching!.future;
    } catch (_) {
      state = AsyncData(turned(!enabled));
      rethrow;
    }
  }

  @override
  Future<void> delete(String key) async {
    deleted.add(key);
    _leaving = key;
    state = AsyncData(_read());
    try {
      await deleteGate?.future;
      saved.remove(key);
    } finally {
      _leaving = null;
      state = AsyncData(_read());
    }
  }
}

/// Keeps what Settings says over its pages.
final class _Surface extends SettingsSurface {
  _Surface(super.ref);

  final said = <String>[];

  @override
  Future<void> say(
    AppLocalizations l10n,
    String message, {
    bool isError = false,
    bool foreignWords = false,
    bool Function()? whileMeant,
  }) async {
    if (whileMeant?.call() ?? true) said.add(message);
  }

  /// Runs while a page is being drawn.
  void Function()? drawing;

  @override
  Future<bool> applyDetail(
    NativeSheetDetailConfig detail, {
    List<NativeSheetDetailConfig> detailSheets = const [],
  }) async {
    final drawn = await super.applyDetail(detail, detailSheets: detailSheets);
    drawing?.call();
    return drawn;
  }
}

/// Which kind of account is primary, swapped by a test.
final class _Primary extends Notifier<PrimaryAccountKind> {
  @override
  PrimaryAccountKind build() => PrimaryAccountKind.libreChat;

  void use(PrimaryAccountKind kind) => state = kind;
}

/// The LibreChat account in charge, swapped by a test.
final class _InCharge extends Notifier<LibreChatAccount?> {
  _InCharge(this.initial);

  final LibreChatAccount? initial;

  @override
  LibreChatAccount? build() => initial;

  void use(LibreChatAccount? account) => state = account;
}

LibreChatAccount _account(String id) => LibreChatAccount.forUser(
  const LibreChatServer(baseUrl: 'https://chat.example.com'),
  LibreChatUser(id: id, name: id),
);

final class _Rig {
  _Rig(
    this.tester,
    this.container,
    this.memories,
    this.inCharge,
    this.primaryKind,
  );

  final WidgetTester tester;
  final ProviderContainer container;
  final _FakeMemories memories;
  final NotifierProvider<_InCharge, LibreChatAccount?> inCharge;
  final NotifierProvider<_Primary, PrimaryAccountKind> primaryKind;

  _Primary get primary => container.read(primaryKind.notifier);

  SettingsPageModule get module => container
      .read(settingsPageModulesProvider)
      .whereType<LibreChatMemorySettingsPages>()
      .single;

  NativeSheetDetailConfig page(String id) =>
      container.read(settingsPagesProvider)[id]!;

  List<NativeSheetItemConfig> rows(String id) {
    final detail = page(id);
    return [...detail.items, for (final s in detail.sections) ...s.items];
  }

  List<String> get said =>
      (container.read(settingsSurfaceProvider) as _Surface).said;

  List<String> get closed => [
    for (final MapEntry(:key, :value)
        in container.read(settingsPagesProvider).closeRequests.entries)
      for (var i = 0; i < value; i++) key,
  ];

  void switchAccount() => container.read(inCharge.notifier).use(_account('u2'));

  Future<void> openPage(String id) => _settle(module.hydrate(id, _l10n));

  Future<void> change(String id, Object? value) =>
      _settle(module.handleChange(id, value, _l10n));

  /// Moves the test clock until [done], as work the module started without
  /// waiting for it finishes.
  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 500 && !done(); i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  Future<void> _settle(Future<Object?> work) async {
    var done = false;
    unawaited(work.whenComplete(() => done = true));
    while (!done) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    await work;
  }
}

/// Opens the memories page, as the root's Personalization row does.
Future<_Rig> _open(
  WidgetTester tester,
  Map<String, String> saved, {
  String? refusal,
  LibreChatCapabilities capabilities = _all,
  int failedReads = 0,
}) async {
  final memories = _FakeMemories(
    saved,
    refusal: refusal,
    failedReads: failedReads,
  );
  final inCharge = NotifierProvider<_InCharge, LibreChatAccount?>(
    () => _InCharge(_account('u1')),
  );
  final primaryKind = NotifierProvider<_Primary, PrimaryAccountKind>(
    _Primary.new,
  );
  final container = ProviderContainer(
    // A failed read stays failed, rather than retried by Riverpod, so the
    // page's own handling of it shows.
    retry: (_, _) => null,
    overrides: [
      settingsSurfaceProvider.overrideWith(_Surface.new),
      libreChatCapabilitiesProvider.overrideWith((ref) async => capabilities),
      libreChatMemoriesProvider.overrideWith(() => memories),
      activeLibreChatAccountProvider.overrideWith((ref) => ref.watch(inCharge)),
      primaryAccountKindProvider.overrideWith((ref) => ref.watch(primaryKind)),
    ],
  );
  addTearDown(container.dispose);
  container.read(settingsPagesProvider.notifier).register([
    NativeSheetDetailConfig(id: libreChatMemoriesPageId, title: ''),
  ]);
  final rig = _Rig(tester, container, memories, inCharge, primaryKind);
  await rig.openPage(libreChatMemoriesPageId);
  return rig;
}
