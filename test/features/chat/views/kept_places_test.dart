import 'package:checks/checks.dart';
import 'package:conduit/features/chat/views/kept_places.dart';
import 'package:conduit_core/database/models/chat_transcript_window.dart'
    show ChatScrollAnchor;
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show kHermesRowIdMeta;
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Two gateways can number their sessions, and the rows in them, alike.
  for (final (gateway, found) in [('home', 'again-2'), ('work', null)]) {
    test('a place kept on one gateway, opened on $gateway, is $found', () {
      Conversation chat(String read, String on) => Conversation(
        id: 'local:hermes_7',
        title: 'Tides',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        metadata: {kHermesConnectionIdentityMetadataKey: on},
        messages: [
          for (final row in [1, 2])
            ChatMessage(
              id: '$read-$row',
              role: row == 1 ? 'user' : 'assistant',
              content: 'Words.',
              timestamp: DateTime.utc(2026),
              metadata: {kHermesRowIdMeta: row},
            ),
        ],
      );
      final shown = chat('first', 'home');
      final places = KeptPlaces();
      check(places.opens(shown.id, shown)).isNull();
      places.shown = shown;
      places.keep(
        shown.id,
        const ChatScrollAnchor(messageId: 'first-2', offsetWithinMessage: -90),
        among: shown.messages,
      );
      places.opens(null, null);
      places.shown = null;
      final place = places.opens(shown.id, chat('again', gateway));
      check(place?.messageId).equals(found);
      check(place?.offsetWithinMessage).equals(found == null ? null : -90);
    });
  }
}
