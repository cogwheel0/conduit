import 'dart:io';

import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// What the web views' store may hold that the next auth web view must clear
/// first, by how much clearing it takes.
enum SignInStoreDebt {
  /// Nothing.
  none,

  /// A sign-in window's data: its own wipe, once it worked, settles it.
  window,

  /// Something only a full clear settles: a wipe that failed, a full clear
  /// that failed, or the record an earlier build kept for those.
  full,
}

/// The store's debt, kept in a small file the app writes and syncs to disk
/// before a sign-in window may load. A preference cannot hold it: on iOS
/// `UserDefaults` acknowledges a write before it is on disk, and an app
/// stopped right then would lose it. The file's write returns only once the
/// operating system has it, which an app that stops at any moment after
/// keeps.
///
/// Read once per run, synchronously, as every write is: a sign-in page's
/// start, and widget tests' fake time, wait on no I/O of their own.
abstract final class SignInStoreMark {
  static const _name = 'sign_in_store_in_use';

  /// Where the file lives, in tests.
  @visibleForTesting
  static Directory? debugDirectory;

  static Directory? _directory;
  static SignInStoreDebt? _known;

  /// The debt as last read or written in this run; null before the first
  /// read.
  static SignInStoreDebt? get known => _known;

  static Future<File> _file() async {
    final directory =
        debugDirectory ??
        (_directory ??= await getApplicationSupportDirectory());
    return File('${directory.path}/$_name');
  }

  /// The debt on disk, read once per run. The record an earlier build kept
  /// for a failed wipe counts as a full clear owed. A file that cannot be
  /// read counts as one too.
  static Future<SignInStoreDebt> read() async {
    final known = _known;
    if (known != null) return known;
    var debt = SignInStoreDebt.none;
    try {
      final file = await _file();
      if (file.existsSync()) {
        debt = file.readAsStringSync().trim() == SignInStoreDebt.window.name
            ? SignInStoreDebt.window
            : SignInStoreDebt.full;
      }
    } catch (error) {
      _log('read', error);
      debt = SignInStoreDebt.full;
    }
    if (PreferencesStore.getBool(PreferenceKeys.webViewFullClearOwed) == true) {
      debt = SignInStoreDebt.full;
    }
    return _known = debt;
  }

  /// Records [debt] on disk, synced, and returns whether it is there. A full
  /// debt is never lowered to a window's.
  static Future<bool> write(SignInStoreDebt debt) async {
    final current = await read();
    if (current == debt || current == SignInStoreDebt.full) return true;
    try {
      final file = await _file();
      file.parent.createSync(recursive: true);
      final open = file.openSync(mode: FileMode.write);
      try {
        open.writeStringSync(debt.name);
        open.flushSync();
      } finally {
        open.closeSync();
      }
      _known = debt;
      return true;
    } catch (error) {
      _log('write', error);
      return false;
    }
  }

  /// A clean-up worked: a full clear ([full]) settles any debt, a wipe only
  /// a window's. A file left behind costs one purge more.
  static Future<void> settle({required bool full}) async {
    final current = await read();
    if (current == SignInStoreDebt.none ||
        (current == SignInStoreDebt.full && !full)) {
      return;
    }
    try {
      final file = await _file();
      if (file.existsSync()) file.deleteSync();
      if (full &&
          PreferencesStore.getBool(PreferenceKeys.webViewFullClearOwed) ==
              true) {
        await PreferencesStore.put(PreferenceKeys.webViewFullClearOwed, false);
      }
      _known = SignInStoreDebt.none;
    } catch (error) {
      _log('settle', error);
    }
  }

  /// A restart, in tests (`resetWebViewCookieHelperForTesting`): what this
  /// run knew is forgotten; the disk is not.
  static void debugForget() {
    _known = null;
    _directory = null;
  }

  static void _log(String step, Object error) => DebugLogger.warning(
    'sign-in-store-mark-$step-failed',
    scope: 'auth/webview',
    data: {'errorType': error.runtimeType.toString()},
  );
}
