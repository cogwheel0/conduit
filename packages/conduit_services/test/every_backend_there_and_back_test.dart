@TestOn('vm')
library;

import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/every_backend.dart';

/// Where a message goes, and with what, after another service's chat was open: as the
/// servers of all of them see it.
void main() {
  for (final directHere in [true, false]) {
    final kept = directHere ? 'on this device' : 'in the account';
    group('with chats of Direct connections $kept,', () {
      late EveryBackend all;
      late Map<Backend, WalkChat> chats;
      late Map<Backend, int> before;
      var number = 0;

      Future<void> start({required bool mac}) async {
        all = await EveryBackend.start(directHere: directHere, mac: mac);
        chats = {for (final it in Backend.values) it: WalkChat(it, 1)};
        for (final chat in chats.values) {
          await all.begin(chat);
          if (mac) continue;
          await all.press('${chat.mark} q0');
          await all.answered();
          chat.last = all.shown;
        }
      }

      void mark() => before = {
        for (final MapEntry(:key, :value) in all.received.entries)
          key: value.length,
      };

      /// What was asked since [mark] is [count] requests to the service of [chat], on
      /// its model and with nothing of any other chat.
      void wentTo(WalkChat chat, String text, {required String how}) {
        final asked = {
          for (final MapEntry(:key, :value) in all.received.entries)
            if (value.length > before[key]!) key: value.skip(before[key]!),
        };
        check(because: how, asked.keys).deepEquals([chat.backend]);
        final body = asked[chat.backend]!.single;
        check(because: how, body).contains(text);
        for (final other in chats.values) {
          if (identical(other, chat)) continue;
          check(because: how, body)
            ..not((it) => it.contains(other.mark))
            ..not((it) => it.contains(other.rules));
        }
        if (all.owuis.containsKey(chat.backend)) {
          final sent = jsonDecode(body) as Map;
          check(because: how, sent['model']).equals(all.models[chat.backend]);
          check(because: how, sent['chat_id']).equals(chat.last!.id);
          check(because: how, body).contains(chat.rules);
        }
      }

      test('on the phones a chat that was left for any other, and come back to, goes '
          'on with its own', () async {
        await start(mac: false);
        var byId = false;
        for (final from in chats.values) {
          for (final to in chats.values) {
            if (identical(from, to)) continue;
            byId = !byId;
            await all.open(from, byId: byId);
            await all.open(to, byId: byId);
            await all.open(from);
            final text = '${from.mark} q${++number}';
            mark();
            await all.press(text);
            await all.answered();
            await syncAtRest(all.runtime);
            wentTo(from, text, how: '$from, left for $to');
          }
        }

        // The same for what goes on in a chat, each after the one before it here.
        for (final again in [false, true]) {
          if (again) await all.restart();
          for (final chat in chats.values) {
            await all.open(chat, byId: true);
            final asked = '${chat.mark} q${++number}';
            mark();
            await all.press(asked);
            await all.answered();
            await syncAtRest(all.runtime);
            wentTo(chat, asked, how: '$chat, sent${again ? ' after a start' : ''}');

            mark();
            await all.app.read(regenerateLastMessageProvider)();
            await all.answered();
            await syncAtRest(all.runtime);
            wentTo(chat, chat.mark, how: '$chat, answered again');

            final text = '${chat.mark} q${++number} edited';
            mark();
            await resendEditedUserMessage(
              all.app,
              messageId: all.app
                  .read(chatMessagesProvider)
                  .lastWhere((it) => it.role == 'user')
                  .id,
              newText: text,
            );
            await all.answered();
            await syncAtRest(all.runtime);
            wentTo(chat, text, how: '$chat, edited');
          }
        }
      }, timeout: const Timeout(Duration(seconds: 90)));

      test('on the Mac a chat goes on with its own, whatever is the Default Model and '
          'was picked last', () async {
        await start(mac: true);
        for (final chat in chats.values) {
          final id = chat.last!.id;
          for (final it in [Backend.hermes, Backend.pier, Backend.openWebUi]) {
            final other = chats[it]!;
            if (identical(other, chat)) continue;
            final model = all.models[other.backend]!;
            await all.switchTo(other.backend);
            await all.app
                .read(appSettingsProvider.notifier)
                .setDefaultModel(model);
            await all.ask(ConduitMethods.modelsSelect, SelectModel(id: model));
            await all.switchTo(chat.backend);
            final how = '$chat, with $other';
            check(
              because: how,
              ModelList.fromJson(
                await all.ask(
                  ConduitMethods.modelsList,
                  ModelListQuery(chatId: id),
                ),
              ).selectedId,
            ).equals(all.models[chat.backend]);

            Future<void> asks(String text, String method, Object turn) async {
              mark();
              await all.ask(method, turn);
              await all.quiet(id);
              await syncAtRest(all.runtime);
              wentTo(chat, text, how: '$how: $method');
            }

            final text = '${chat.mark} q${++number}';
            await asks(
              text,
              ConduitMethods.turnsSend,
              SendTurn(chatId: id, text: text),
            );
            // Once is enough: they take the chat's model in the same way.
            if (other.backend == Backend.openWebUi ||
                other.backend == Backend.pier ||
                chat.backend == Backend.libreChat) {
              continue;
            }
            final shown = (await all.turns.readChat(id)).messages;
            await asks(
              chat.mark,
              ConduitMethods.turnsRegenerate,
              RegenerateTurn(
                chatId: id,
                messageId: shown.lastWhere((it) => it.role == 'assistant').id,
              ),
            );
            final edited = '$text edited';
            await asks(
              edited,
              ConduitMethods.turnsEdit,
              EditTurn(
                chatId: id,
                messageId: shown.lastWhere((it) => it.role == 'user').id,
                text: edited,
              ),
            );
          }
        }
      }, timeout: const Timeout(Duration(seconds: 90)));
    });
  }
}

