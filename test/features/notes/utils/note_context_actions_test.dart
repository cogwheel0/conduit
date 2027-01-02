import 'dart:convert';

import 'package:conduit/features/notes/utils/note_context_actions.dart';
import 'package:conduit/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit/features/workspace/providers/workspace_capabilities_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/utils/conversation_context_menu.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/models/note.dart';
import 'package:conduit_core/models/user.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _me = User(
  id: 'me',
  username: 'me',
  email: 'me@example.com',
  role: 'user',
);

Note _note({String owner = 'me', bool? writeAccess, String? ownerName}) => Note(
  id: 'note-1',
  userId: owner,
  title: 'Plan',
  createdAt: 0,
  updatedAt: 0,
  writeAccess: writeAccess,
  user: ownerName == null ? null : NoteUser(id: owner, name: ownerName),
);

/// The note menu as the list builds it, for the signed-in account.
Future<List<ConduitContextMenuAction>> _actions(
  WidgetTester tester,
  Note note,
) async {
  late List<ConduitContextMenuAction> actions;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        currentUserProvider2.overrideWithValue(_me),
        workspaceCapabilitiesProvider.overrideWith(
          (ref) async => WorkspaceCapabilities.all,
        ),
      ],
      child: MaterialApp(
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Consumer(
          builder: (context, ref, _) {
            ref.watch(workspaceCapabilitiesProvider);
            actions = buildNoteContextMenuActions(
              context: context,
              ref: ref,
              note: note,
              onEdit: (_) async {},
              onTogglePin: (_) async {},
              onDelete: (_) async {},
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return actions;
}

void main() {
  testWidgets('your own note can be edited, shared and deleted, with Delete '
      'last', (tester) async {
    final labels = [
      for (final action in await _actions(tester, _note())) action.label,
    ];

    expect(labels.first, 'Edit');
    expect(labels, contains('Share Note'));
    expect(labels.last, 'Delete');
  });

  testWidgets('a note shared read-only opens rather than edits and offers no '
      'Delete', (tester) async {
    final actions = await _actions(
      tester,
      _note(owner: 'casey', writeAccess: false, ownerName: 'Casey'),
    );
    final labels = [for (final action in actions) action.label];

    expect(labels.first, 'Open');
    expect(labels, isNot(contains('Edit')));
    expect(labels, isNot(contains('Delete')));
    expect(labels, isNot(contains('Share Note')));
    expect(actions.any((action) => action.destructive), isFalse);
  });

  /// What Copy puts on the clipboard.
  List<Object?> clipboardOf(WidgetTester tester) {
    final copied = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text']);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    return copied;
  }

  testWidgets('Copy without the whole text copies nothing and says so, and a '
      "note only this device has isn't asked for", (tester) async {
    final copied = clipboardOf(tester);
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    Future<void> store(String id, String text, {bool deleted = false}) => db
        .into(db.notes)
        .insert(
          NotesCompanion.insert(
            id: id,
            title: 'Plan',
            createdAt: 1,
            updatedAt: 1,
            data: Value(
              jsonEncode({
                'content': {'md': text},
              }),
            ),
            rawExtra: Value(jsonEncode({'user_id': _me.id})),
            deleted: Value(deleted),
          ),
        );
    final asked = <String>[];
    late BuildContext context;
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        retry: (_, _) => null,
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          currentUserProvider2.overrideWithValue(_me),
          noteByIdProvider.overrideWith((ref, id) async {
            asked.add(id);
            if (id == 'gone') return null;
            throw Exception('refused');
          }),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (c, r, _) {
                context = c;
                ref = r;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );
    final l10n = AppLocalizations.of(context)!;
    Future<void> copy(String id) async {
      if (!context.mounted) return;
      await copyNoteMarkdown(
        context,
        ref,
        _note().copyWith(
          id: id,
          meta: const {kNoteListPreviewMarkdownMetaKey: 'High at six'},
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
    }

    for (final id in ['failed', 'gone', 'deleted']) {
      if (id == 'deleted') await store(id, 'Old text', deleted: true);
      await copy(id);
      expect(copied, isEmpty, reason: id);
      expect(find.text(l10n.namedActionFailed(l10n.copy)), findsOneWidget, reason: id);
      expect(find.text(l10n.noteCopiedToClipboard), findsNothing, reason: id);
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
    }

    asked.clear();
    await store('stored', 'High at six, low at noon');
    await store('local:1', 'Only here');
    await copy('stored');
    await copy('local:1');
    expect(copied, ['High at six, low at noon', 'Only here']);
    expect(asked, ['stored']);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });

  testWidgets('Copy asks for the whole note again after it could not be read', (
    tester,
  ) async {
    final copied = clipboardOf(tester);
    var reached = false;
    var text = 'High at six, low at noon';
    late BuildContext context;
    late WidgetRef ref;
    await tester.pumpWidget(
      ProviderScope(
        retry: (_, _) => null,
        overrides: [
          noteByIdProvider.overrideWith((ref, id) async {
            if (!reached) throw Exception('not reached');
            return _note().copyWith(
              data: NoteData(content: NoteContent(md: text)),
            );
          }),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (c, r, _) {
                context = c;
                ref = r;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );
    final listed = _note().copyWith(
      meta: const {kNoteListPreviewMarkdownMetaKey: 'High at six'},
    );

    await copyNoteMarkdown(context, ref, listed);
    reached = true;
    if (!context.mounted) return;
    await copyNoteMarkdown(context, ref, listed);

    expect(copied.last, 'High at six, low at noon');

    // Changed elsewhere since.
    text = 'High at seven, low at one';
    if (!context.mounted) return;
    await copyNoteMarkdown(context, ref, listed);
    expect(copied.last, text);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });

  test('the owner is named only on someone else\'s note', () {
    expect(noteSharedOwner(_note(ownerName: 'Me'), accountId: 'me'), isNull);
    expect(
      noteSharedOwner(
        _note(owner: 'casey', ownerName: 'Casey'),
        accountId: 'me',
      )?.name,
      'Casey',
    );
    // An owner the note does not name is not shown by id.
    expect(noteSharedOwner(_note(owner: 'casey'), accountId: 'me'), isNull);
  });
}
