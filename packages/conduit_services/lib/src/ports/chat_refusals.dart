import 'package:conduit_core/models/chat_title.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/sync/refused_chat_changes.dart';
import 'package:conduit_core/sync/refused_folder_changes.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

import '../event_bus.dart';

/// How the core says that a server refused a change of a chat or a folder
/// (`hostChatChangeRefusedProvider`, `hostFolderChangeRefusedProvider`): the
/// windows are told, each refusal once. One no window heard waits for the first
/// that listens, as long as the session it belongs to lasts
/// ([chatRefusalOwnerProvider]).
final class ChatRefusalsPort {
  EventBus? _events;
  Object? Function() _inCharge = () => null;
  final List<(bool Function(EventBus events, [String? window]), Object?)>
  _owed = [];

  void attach(EventBus events, {required Object? Function() inCharge}) {
    _events = events;
    _inCharge = inCharge;
    // A window may listen already.
    _owed.removeWhere((owed) => owed.$2 == inCharge() && owed.$1(events));
  }

  void detach() => _events = null;

  void refused(
    ChatRefusal refusal,
    String? settingsOf,
    String title, {
    required Object? owner,
  }) =>
      _tell(
        ConduitEventSpecs.chatsChangeRefused,
        ChatChangeRefused(
          refusal: switch (refusal) {
            ChatRefusal.changed => ChatRefusalKind.changed,
            ChatRefusal.moved => ChatRefusalKind.moved,
            ChatRefusal.deleted => ChatRefusalKind.deleted,
            ChatRefusal.gone => ChatRefusalKind.gone,
          },
          title: shownChatNameOf(title),
          settingsOf: settingsOf,
        ),
        owner,
      );

  void folderRefused(FolderRefusal refusal, {required Object? owner}) {
    final data = refusal.data;
    final (prompt, models, files) = (
      data['system_prompt'],
      data['model_ids'],
      data['files'],
    );
    _tell(
      ConduitEventSpecs.foldersChangeRefused,
      FolderChangeRefused(
        name: refusal.name,
        change: FolderUpdate(
          id: refusal.folderId,
          systemPrompt: prompt is String ? prompt : null,
          modelIds: data.containsKey('model_ids')
              ? [...?(models as List?)?.whereType<String>()]
              : null,
          knowledge: files is List
              ? [
                  for (final entry in files)
                    if (FolderProjectFile.tryParse(entry) case final file?)
                      FolderKnowledgeItem(
                        type: file.type,
                        id: file.id,
                        name: file.name,
                      ),
                ]
              : null,
        ),
      ),
      owner,
    );
  }

  void _tell<T extends Object>(
    ConduitEventSpec<T> spec,
    T payload,
    Object? owner,
  ) {
    bool send(EventBus events, [String? window]) {
      if (window == null) return events.emit(spec, payload) > 0;
      if (!events.wantedBy(window, spec.name, null)) return false;
      events.emitTo(window, spec, payload);
      return true;
    }

    final events = _events;
    if (events == null || !send(events)) _owed.add((send, owner));
  }

  /// Tells [window], which listens now, what none has heard yet: nothing of a
  /// session that has ended or an account no longer in charge.
  void sendOwed(EventBus events, String window) {
    final owner = _inCharge();
    _owed.removeWhere((owed) => owed.$2 != owner || owed.$1(events, window));
  }
}
