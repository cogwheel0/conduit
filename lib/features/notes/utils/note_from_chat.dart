import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/services/navigation_service.dart';
import '../views/note_editor_page.dart';
import 'note_editor_address.dart';

/// Opens note [id] over the open chat, which back returns to; where no chat is
/// on screen, as the notes list does.
void openNoteFromChat(String id) {
  final router = NavigationService.router;
  final overChat = router.state.matchedLocation == Routes.chat;
  router.goNamed(
    overChat ? RouteNames.chatNote : RouteNames.noteEditor,
    pathParameters: {'id': id},
  );
}

/// The page [openNoteFromChat] opens, as a child of the chat's route.
GoRoute chatNoteRoute(
  Page<void> Function(GoRouterState state, Widget child) page,
) => GoRoute(
  path: Routes.chatNote,
  name: RouteNames.chatNote,
  pageBuilder: (context, state) {
    final id = state.pathParameters['id']!;
    return page(
      state,
      NoteEditorPage(
        key: noteEditorKey(id, fromChat: true),
        noteId: id,
        fromChat: true,
      ),
    );
  },
);
