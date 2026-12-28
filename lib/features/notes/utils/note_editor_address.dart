import 'package:flutter/foundation.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/services/navigation_service.dart';

/// An editor on screen, for the address it is under.
abstract interface class AddressedNoteEditor {
  /// The key its page was built with.
  Key? get pageKey;

  /// The note its address names.
  String get addressId;

  /// Whether it shows note [id], or goes on as it.
  bool shows(String id);
}

final _open = <AddressedNoteEditor>[];
var _fresh = 0;

/// The key of the page for note [id]. An editor that went on in that note stays
/// as it is, words, caret and all; another note gets an editor of its own.
Key noteEditorKey(String id, {required bool fromChat}) {
  final here = NavigationService.locationUnderPushed == _path(id, fromChat);
  final key = ValueKey<String>(id);
  for (final editor in _open) {
    if (editor.shows(id) || here && editor.addressId == id) {
      return editor.pageKey ?? key;
    }
  }
  return _open.any((editor) => editor.pageKey == key)
      ? ValueKey<(String, int)>((id, ++_fresh))
      : key;
}

String _path(String id, bool fromChat) =>
    fromChat ? '${Routes.chat}/note/$id' : '/notes/$id';

/// Keeps the address of one editor on the note it shows.
final class NoteEditorAddress {
  NoteEditorAddress(this._editor, {required this.fromChat}) {
    _open.add(_editor);
  }

  final AddressedNoteEditor _editor;
  final bool fromChat;
  GoRouter? _waitsOn;
  String? _next;

  /// The editor goes on in note [id]: its address follows, and back goes where
  /// it went before. Under a page pushed over it, once that is closed.
  void moveTo(String id) {
    final from = _path(_editor.addressId, fromChat);
    final to = _path(id, fromChat);
    NavigationService.movedPath(from, to);
    _stopWaiting();
    _next = to;
    if (_look() || NavigationService.locationUnderPushed != from) return;
    _waitsOn = NavigationService.router
      ..routerDelegate.addListener(_look);
  }

  bool _look() {
    final next = _next;
    if (next == null ||
        NavigationService.topMatchedLocation !=
            _path(_editor.addressId, fromChat)) {
      return false;
    }
    _stopWaiting();
    NavigationService.router.go(next);
    return true;
  }

  void _stopWaiting() {
    _next = null;
    _waitsOn?.routerDelegate.removeListener(_look);
    _waitsOn = null;
  }

  void dispose() {
    _stopWaiting();
    _open.remove(_editor);
  }
}
