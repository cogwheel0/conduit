import 'dart:io';

import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// What the web views' store may hold that the next auth web view must clear
/// first, weakest first, by how much clearing it takes.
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
/// Two things are kept apart: what is owed ([owed]), which a failed write or
/// an unknown file only raises, and what is confirmed on disk, which alone
/// lets a sign-in window load.
///
/// With nothing owed, the file may name the one account whose sign-in at a
/// proxy the store holds ([nameAccount]). No name is no known account.
///
/// Read once per run, synchronously, as every write is: a sign-in page's
/// start, and widget tests' fake time, wait on no I/O of their own.
abstract final class SignInStoreMark {
  static const _name = 'sign_in_store_in_use';
  static const _accountPrefix = 'account:';

  /// Where the file lives, in tests.
  @visibleForTesting
  static Directory? debugDirectory;

  static Directory? _directory;
  static SignInStoreDebt? _owed;

  /// What the file is known to hold, from a read, a write or a removal that
  /// worked in this run; null while unknown.
  static SignInStoreDebt? _onDisk;

  /// The account the file names; [_onDisk] stays null beside it, so that the
  /// next write or [settle] takes the name off the disk.
  static String? _account;

  /// The debt in this run; null before the first [read].
  static SignInStoreDebt? get owed => _owed;

  static Future<File> _file() async {
    final directory =
        debugDirectory ??
        (_directory ??= await getApplicationSupportDirectory());
    return File('${directory.path}/$_name');
  }

  /// The debt, read from disk once per run. The record an earlier build kept
  /// for a failed wipe counts as a full clear owed, and so does a file that
  /// cannot be found or read.
  static Future<SignInStoreDebt> read() async {
    if (_owed case final owed?) return owed;
    SignInStoreDebt? onDisk;
    try {
      final file = await _file();
      final held = file.existsSync() ? file.readAsStringSync().trim() : null;
      if (held?.startsWith(_accountPrefix) ?? false) {
        _account = held!.substring(_accountPrefix.length);
      } else {
        onDisk = held == null
            ? SignInStoreDebt.none
            : held == SignInStoreDebt.window.name
            ? SignInStoreDebt.window
            : SignInStoreDebt.full;
      }
    } catch (error) {
      _log('read', error);
    }
    _onDisk = onDisk;
    final earlierRecord =
        PreferencesStore.getBool(PreferenceKeys.webViewFullClearOwed) == true;
    if (_account != null && !earlierRecord) return _owed = SignInStoreDebt.none;
    return _owed = earlierRecord
        ? SignInStoreDebt.full
        : onDisk ?? SignInStoreDebt.full;
  }

  /// Records [debt], and returns whether the disk is known to hold it or a
  /// stronger one. A full debt is owed in this run even when the disk does
  /// not take it, and is never lowered to a window's.
  static Future<bool> write(SignInStoreDebt debt) async {
    final owed = _stronger(await read(), debt);
    if (debt == SignInStoreDebt.full) _owed = owed;
    final onDisk = _onDisk;
    if (onDisk == null || onDisk.index < debt.index) {
      if (!await _put(owed.name)) return false;
      _account = null;
      _onDisk = owed;
    }
    _owed = owed;
    return true;
  }

  static Future<bool> _put(String text) async {
    _onDisk = null;
    try {
      final file = await _file();
      file.parent.createSync(recursive: true);
      // Cut short, it holds no whole name, which reads as a full debt.
      final open = file.openSync(mode: FileMode.write);
      try {
        open.writeStringSync(text);
        open.flushSync();
      } finally {
        open.closeSync();
      }
      return true;
    } catch (error) {
      _log('write', error);
      return false;
    }
  }

  /// Names [id] as the account the store holds, unless something is owed.
  static Future<void> nameAccount(String id) async {
    if (await read() == SignInStoreDebt.none &&
        await _put('$_accountPrefix$id')) {
      _account = id;
    }
  }

  /// Takes the name away, and returns it: none while something is owed.
  static Future<String?> takeAccount() async {
    await read();
    final account = _account;
    _account = null;
    if (account == null || _owed != SignInStoreDebt.none) return null;
    await settle(full: true);
    return account;
  }

  /// A clean-up worked: a full clear ([full]) settles any debt, a wipe only
  /// a window's. A file or record left behind costs one purge more, after a
  /// restart.
  static Future<void> settle({required bool full}) async {
    if (await read() == SignInStoreDebt.full && !full) return;
    _owed = SignInStoreDebt.none;
    if (_onDisk != SignInStoreDebt.none) {
      _onDisk = null;
      try {
        final file = await _file();
        if (file.existsSync()) file.deleteSync();
        _onDisk = SignInStoreDebt.none;
      } catch (error) {
        _log('settle', error);
      }
    }
    if (PreferencesStore.getBool(PreferenceKeys.webViewFullClearOwed) == true) {
      try {
        await PreferencesStore.put(PreferenceKeys.webViewFullClearOwed, false);
      } catch (error) {
        _log('settle', error);
      }
    }
  }

  static SignInStoreDebt _stronger(SignInStoreDebt a, SignInStoreDebt b) =>
      a.index >= b.index ? a : b;

  /// A restart, in tests (`resetWebViewCookieHelperForTesting`): what this
  /// run knew is forgotten; the disk is not.
  static void debugForget() {
    _owed = null;
    _onDisk = null;
    _account = null;
    _directory = null;
  }

  static void _log(String step, Object error) => DebugLogger.warning(
    'sign-in-store-mark-$step-failed',
    scope: 'auth/webview',
    data: {'errorType': error.runtimeType.toString()},
  );
}
