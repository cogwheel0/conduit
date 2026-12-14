@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

void main() {
  final table = jsonDecode(
    File('test/fixtures/outbox_coalescing.json').readAsStringSync(),
  ) as _Json;
  final ops = table['ops'] as _Json;
  final cases = (table['cases'] as List).cast<_Json>();

  ({OutboxKind kind, String? id, _Json payload}) operation(String name) {
    final fields = ops[name] as List;
    return (
      kind: OutboxKind.values.byName(fields[0] as String),
      id: fields[1] as String?,
      payload: fields.length == 3
          ? fields[2] as _Json
          : const <String, dynamic>{},
    );
  }

  test('the shared table enqueues every persisted op kind', () {
    expect({
      for (final trace in cases)
        for (final name in (trace['enqueue'] as List).cast<String>())
          operation(name).kind,
    }, OutboxKind.values.toSet());
  });

  for (final trace in cases) {
    test(trace['case'] as String, () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final dao = db.outboxDao;
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'local:x',
              title: 'Current',
              createdAt: 1,
              updatedAt: 1,
            ),
          );
      for (final id in ['local:x', 'x']) {
        await db
            .into(db.notes)
            .insert(
              NotesCompanion.insert(
                id: id,
                title: 'Current',
                createdAt: 1,
                updatedAt: 1,
                dirtyData: Value(trace['dirtyData'] != false),
              ),
            );
      }

      final returns = <int>[];
      final busy = (trace['busy'] as List? ?? []).cast<String>().toSet();
      Future<int?> claim() async => (await dao.claimNextRunnable(
        nowEpochSeconds: 100,
        busyChatIds: busy,
      ))?.seq;
      for (final name in (trace['enqueue'] as List).cast<String>()) {
        final op = operation(name);
        final seq = await db.transaction(
          () => dao.enqueue(
            kind: op.kind,
            chatId: op.id,
            payload: op.payload,
            contentHash: switch (op.kind) {
              OutboxKind.createChat || OutboxKind.noteCreate => 'old',
              _ => null,
            },
          ),
        );
        returns.add(seq);
        if (returns.length == 1) {
          switch (trace['head']) {
            case 'inFlight':
              expect(await claim(), seq);
            case 'failed':
              await dao.markParked(seq, error: 'parked');
            case 'deferred':
              await dao.markDeferred(seq, error: 'waiting', nextAttemptAt: 200);
            case null:
              break;
            default:
              fail('Unknown head state');
          }
        }
      }
      expect(returns, trace['returns']);
      final rows = await (db.select(
        db.outboxOps,
      )..orderBy([(t) => OrderingTerm.asc(t.seq)])).get();
      final expected = (trace['rows'] as List).cast<List>();
      expect(rows.map((r) => r.seq), expected.map((r) => r.first));
      for (final (index, row) in rows.indexed) {
        final op = operation(expected[index][1] as String);
        expect(row.kind, op.kind.name);
        expect(row.chatId, op.id);
        expect(jsonDecode(row.payload), op.payload);
        final head = row.seq == 1 ? trace['head'] : null;
        expect(row.status, switch (head) {
          'failed' || 'inFlight' => head,
          _ => 'pending',
        });
        expect(row.nextAttemptAt, head == 'deferred' ? 200 : null);
        final refresh = (trace['refresh'] as List?)?.contains(row.seq) ?? false;
        final hash = switch (op.kind) {
          OutboxKind.createChat =>
            refresh
                ? createChatContentHash(
                    chatRowsFromDb((await db.chatsDao.getChat(op.id!))!, []),
                  )
                : 'old',
          OutboxKind.noteCreate =>
            refresh
                ? noteCreateContentHashFromRow(
                    (await db.notesDao.getNote(op.id!))!,
                  )
                : 'old',
          _ => null,
        };
        expect(row.contentHash, hash);
      }
      for (final seq in trace['claims'] as List) {
        expect(await claim(), seq);
      }
      expect(await claim(), isNull);
    });
  }
}
