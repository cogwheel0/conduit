import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/auth/openwebui_account_security.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/auth/openwebui_user_variables.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/models/server_about_info.dart';
import 'package:conduit_core/utils/account_profile_form.dart';
import 'package:conduit_core/utils/emoji_shortcodes.dart';
import 'package:conduit_core/utils/profile_avatar.dart';
import 'package:conduit_core/utils/server_version_compat.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'accounts_service.dart';
import 'auth_service.dart';
import 'settled.dart';

/// `profile.*`: the signed-in Open WebUI account's profile, as the phone's
/// Settings › Profile edits it, through core's `AccountProfile`.
///
/// The photo travels as the phone sends it: a `data:` URL in the profile's
/// `profile_image_url` (an upload scaled to fit 250 px, or a picture of the
/// initials), and the server's stock `/user.png` when it is removed.
final class ProfileService {
  ProfileService(
    this._container, {
    AccountsService? accounts,
    AuthService? auth,
  }) : _accounts = accounts,
       _auth = auth;

  final ProviderContainer _container;
  final AccountsService? _accounts;
  final AuthService? _auth;

  /// The largest image file `profile.setImage` reads.
  static const int maxImageBytes = 32 * 1024 * 1024;

  ApiService _api() =>
      _container.read(apiServiceProvider) ??
      (throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'no Open WebUI account is in use',
      ));

  /// The account session a change starts in: read before its first await,
  /// and checked before anything is written ([_save]).
  Object _session() => _container.read(openWebUiAuthSessionEpochProvider);

  Future<AccountMetadata> _metadata() async {
    _api();
    final metadata = await readSettled(
      _container,
      accountProfileProvider.future,
    );
    return metadata ??
        (throw const RpcError(
          code: ConduitErrorCodes.unauthenticated,
          debugMessage: 'no profile for this account',
        ));
  }

  Future<ProfileDto> get() async {
    // The account the profile is read for: its client fetches the photo,
    // and another account in use by then gets nothing of it.
    final session = _session();
    final api = _api();
    return _dto(await _metadata(), session, api);
  }

  /// Whether the account in use is still the one [session] and [api] were
  /// read in.
  bool _isIn(Object session, ApiService api) =>
      identical(session, _session()) &&
      identical(api, _container.read(apiServiceProvider));

  /// Still the account [session] and [api] were read in.
  void _stillIn(Object session, ApiService api) {
    if (!_isIn(session, api)) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the account changed while the profile was read',
      );
    }
  }

  Future<ProfileDto> _dto(
    AccountMetadata m,
    Object session,
    ApiService api,
  ) async {
    final about = await _about();
    // As the phone: the form shows unless the server says otherwise.
    final passwordChange = about?.enablePasswordChangeForm ?? true;
    _stillIn(session, api);
    final image = await _image(m.profileImageUrl, api);
    _stillIn(session, api);
    return ProfileDto(
      id: m.id,
      name: m.name,
      email: m.email,
      role: m.role,
      username: m.username,
      image: image,
      bio: m.bio,
      gender: m.gender,
      dateOfBirth: m.dateOfBirth,
      statusEmoji: switch (m.statusEmoji) {
        final code? => emojiForShortcode(code) ?? code,
        null => null,
      },
      statusMessage: m.statusMessage,
      statusEditable: about?.enableUserStatus ?? false,
      isActive: m.isActive,
      passwordChangeAllowed: passwordChange,
    );
  }

  /// The server's About, or null when it cannot be read in time.
  Future<ServerAboutInfo?> _about() async {
    try {
      return await readSettled(
        _container,
        serverAboutInfoProvider.future,
      ).timeout(const Duration(seconds: 5));
    } on Object {
      return null;
    }
  }

  /// The photo as a `data:` URL, or null for the initials: no photo, the
  /// server's stock one, or one that will not load.
  ///
  /// The URL is the server's to set, and the account's client carries its
  /// token, headers and client certificate: only a path on the account's
  /// own server is fetched. Another origin (another host, scheme or port,
  /// a local address) shows the initials instead.
  Future<String?> _image(String? url, ApiService api) async {
    if (isDefaultProfileImageUrl(url)) return null;
    final value = url!.trim();
    if (value.startsWith('data:')) return value;
    final uri = avatarUri(api.serverConfig.url, value);
    if (uri == null) return null;
    try {
      // The absolute address checked above, never the reference itself:
      // Dio would join that to the server's address on its own terms.
      final response = await api.dio.getUri<List<int>>(
        uri,
        options: Options(responseType: ResponseType.bytes),
      );
      final bytes = response.data;
      if (bytes == null || bytes.isEmpty) return null;
      final type =
          response.headers.value(Headers.contentTypeHeader)?.split(';').first ??
          'image/png';
      if (!type.startsWith('image/') || type.contains('svg')) return null;
      return 'data:$type;base64,${base64Encode(bytes)}';
    } on Object {
      return null;
    }
  }

  /// The absolute address of the photo [url] names, resolved against
  /// [server]'s address (its sub-path kept, as for every other request),
  /// or null unless it is on the server's own scheme, host and port.
  ///
  /// Anything that could name another host on the way is refused before
  /// resolving: user info (`@`), backslashes, a scheme-relative `//`, their
  /// percent-encoded forms, and spaces or control characters.
  static Uri? avatarUri(String server, String url) {
    final lower = url.toLowerCase();
    const refused = <String>['@', r'\', '%40', '%5c', '%2f%2f', '/%2f', '%2f/'];
    if (refused.any(lower.contains) ||
        lower.startsWith('//') ||
        url.runes.any((r) => r <= 0x20 || r == 0x7f)) {
      return null;
    }
    final base = Uri.tryParse(server.trim());
    final ref = Uri.tryParse(url);
    if (base == null ||
        ref == null ||
        !(base.isScheme('http') || base.isScheme('https')) ||
        base.host.isEmpty) {
      return null;
    }
    // A trailing slash keeps the server's sub-path for a path reference.
    final root = base.path.endsWith('/')
        ? base
        : base.replace(path: '${base.path}/');
    final relative = !ref.hasScheme && !ref.hasAuthority && url.startsWith('/')
        ? Uri.tryParse(url.substring(1))
        : ref;
    if (relative == null) return null;
    final resolved = root.resolveUri(relative);
    final same =
        resolved.scheme == base.scheme &&
        resolved.host.toLowerCase() == base.host.toLowerCase() &&
        resolved.port == base.port &&
        resolved.userInfo.isEmpty;
    return same ? resolved.removeFragment() : null;
  }

  /// The last profile change: each waits for the one before, so a photo
  /// change never puts back details another change just saved.
  Future<void> _changes = Future<void>.value();

  Future<T> _oneAtATime<T>(Future<T> Function() change) {
    final done = Completer<void>();
    final previous = _changes;
    _changes = done.future;
    return previous.then((_) => change()).whenComplete(done.complete);
  }

  // Each change captures the account session when asked, before it waits
  // its turn: one asked under another account writes nothing.
  Future<ProfileDto> update(ProfileEdit edit) {
    final session = _session();
    return _oneAtATime(() => _update(edit, session));
  }

  Future<ProfileDto> _update(ProfileEdit edit, Object session) async {
    // Named by the window: refused, with nothing saved, unless that account
    // is the one in use.
    if (edit.accountId case final accountId?) {
      _stillIn(session, _apiFor(accountId));
    }
    final m = await _metadata();
    final clear = edit.clear.toSet();
    for (final field in clear) {
      if (!const <String>{'bio', 'gender', 'dateOfBirth'}.contains(field)) {
        throw RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'cannot clear "$field"',
        );
      }
    }
    final name = (edit.name ?? m.name).trim();
    if (name.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'the name cannot be empty',
      );
    }
    String? pick(String field, String? edited, String? stored) =>
        clear.contains(field) ? null : (edited ?? stored);
    final birth = pick('dateOfBirth', edit.dateOfBirth, m.dateOfBirth);
    if (birth != null && birth.trim().isNotEmpty) {
      final parsed = parseProfileBirthDate(birth);
      // A day or month past its end ("2020-01-42") parses as another date:
      // refused rather than saved as that one.
      if (parsed == null ||
          !birth.trim().startsWith(formatProfileBirthDate(parsed))) {
        throw RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'not a date: $birth',
        );
      }
    }
    return _save(
      m,
      session,
      name: name,
      keep: false,
      bio: pick('bio', edit.bio, m.bio),
      gender: pick('gender', edit.gender, m.gender),
      dateOfBirth: birth == null || birth.trim().isEmpty
          ? null
          : formatProfileBirthDate(
              clampProfileBirthDate(parseProfileBirthDate(birth)!),
            ),
    );
  }

  Future<ProfileDto> setImage(ProfileImageEdit edit) {
    final session = _session();
    return _oneAtATime(() => _setImage(edit, session));
  }

  Future<ProfileDto> _setImage(ProfileImageEdit edit, Object session) async {
    final m = await _metadata();
    final String image;
    if (edit.initials) {
      image = initialsAvatarDataUrl(m.displayName);
    } else {
      final path = edit.path;
      if (path == null || path.isEmpty) {
        throw const RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'a path or initials',
        );
      }
      final file = File(path);
      if (!file.existsSync() || file.lengthSync() > maxImageBytes) {
        throw RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'no image file at $path, or it is too large',
        );
      }
      final Uint8List bytes = await file.readAsBytes();
      image =
          profileImageDataUrlFromBytes(bytes) ??
          (throw const RpcError(
            code: ConduitErrorCodes.unsupported,
            debugMessage: 'not an image this app can read',
          ));
    }
    return _save(m, session, image: image);
  }

  /// Sets the account's status, or clears it when both are empty. The
  /// emoji is saved as Open WebUI's shortcode for it, as its own picker
  /// saves it; one it does not know is saved as typed.
  Future<ProfileDto> setStatus(ProfileStatusEdit edit) {
    final session = _session();
    return _oneAtATime(() => _setStatus(edit, session));
  }

  Future<ProfileDto> _setStatus(ProfileStatusEdit edit, Object session) async {
    final api = _api();
    final about = await _about();
    _stillIn(session, api);
    if (about?.enableUserStatus != true) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'this server does not let accounts set a status',
      );
    }
    final emoji = edit.emoji.trim();
    await api.updateUserStatus(
      emoji: emoji.isEmpty ? '' : (shortcodeForEmoji(emoji) ?? emoji),
      message: edit.message.trim(),
    );
    _stillIn(session, api);
    _container.invalidate(accountProfileProvider);
    return _dto(await _metadata(), session, api);
  }

  Future<ProfileDto> removeImage() {
    final session = _session();
    return _oneAtATime(
      () async =>
          _save(await _metadata(), session, image: kDefaultProfileImagePath),
    );
  }

  /// Saves the profile with [name], [image] and the details given, each
  /// left as it is stored when not given ([keep] details on a photo
  /// change). [m] was read in [session]: once another account (or a new
  /// sign-in) is in use, nothing is written.
  Future<ProfileDto> _save(
    AccountMetadata m,
    Object session, {
    String? name,
    String? image,
    bool keep = true,
    String? bio,
    String? gender,
    String? dateOfBirth,
  }) async {
    if (!identical(session, _session())) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the account changed',
      );
    }
    // Core refreshes the account's sign-in after saving (a new session
    // epoch, the same account): what is shown after it is checked against
    // the account, its server and the signed-in user, not the epoch.
    final accountId = currentPreferenceAccountId();
    final server = _api().serverConfig.id;
    final userId = _container.read(currentUserProvider2)?.id;
    final updated = await _container
        .read(accountProfileProvider.notifier)
        .save(
          name: name ?? m.name,
          profileImageUrl: image ?? normalizeProfileImageUrl(m.profileImageUrl),
          bio: keep ? m.bio : bio,
          gender: keep ? m.gender : gender,
          dateOfBirth: keep ? m.dateOfBirth : dateOfBirth,
        );
    final api = _container.read(apiServiceProvider);
    if (accountId != currentPreferenceAccountId() ||
        api == null ||
        api.serverConfig.id != server ||
        userId == null ||
        _container.read(currentUserProvider2)?.id != userId) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'the account changed while the profile was saved',
      );
    }
    return _dto(updated, _session(), api);
  }

  /// As the phone: on success the account is signed out, to sign in again
  /// with the new password.
  Future<PasswordChangeResult> changePassword(PasswordChange change) async {
    _api();
    if (change.currentPassword.isEmpty || change.newPassword.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'both passwords are needed',
      );
    }
    try {
      await _container
          .read(accountProfileProvider.notifier)
          .updatePassword(
            password: change.currentPassword,
            newPassword: change.newPassword,
          );
      return const PasswordChangeResult();
    } on PasswordNeedsHttps {
      return const PasswordChangeResult(failure: 'refused');
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 400 || status == 401 || status == 403) {
        // Open WebUI answers a current password that does not match with
        // 400 "Incorrect password".
        final detail = '${error.response?.data}'.toLowerCase();
        return PasswordChangeResult(
          failure: detail.contains('password') && !detail.contains('new')
              ? 'wrongPassword'
              : 'refused',
        );
      }
      if (status != null && status >= 400 && status < 500) {
        return const PasswordChangeResult(failure: 'refused');
      }
      return const PasswordChangeResult(failure: 'failed');
    }
  }

  /// Signs out of every saved account, the one in charge of the chats last,
  /// each as `accounts.remove` does: LibreChat's too, and those of them that
  /// can't be read. A reply being written in the one in charge stops it unless
  /// [SignOutAll.force].
  Future<AccountChangeResult> signOutAll(SignOutAll request) async {
    final accounts =
        _accounts ??
        (throw const RpcError(
          code: ConduitErrorCodes.daemonUnavailable,
          debugMessage: 'the core is not up yet',
        ));
    final list = await accounts.list();
    final inCharge = list.primary == PrimaryAccount.libreChat
        ? list.activeLibreChatAccountId
        : list.activeAccountId;
    final ids = [
      for (final account in list.accounts) account.id,
      for (final account in list.libreChatAccounts) account.id,
      for (final entry in list.unreadLibreChatAccounts) entry.id,
    ];
    final ordered = [
      ...ids.where((id) => id != inCharge),
      ...ids.where((id) => id == inCharge),
    ];
    var result = AccountChangeResult(
      outcome: AccountChangeOutcome.done,
      accounts: list,
    );
    for (final id in ordered) {
      result = await accounts.remove(
        AccountRef(accountId: id, force: request.force),
      );
      if (result.outcome == AccountChangeOutcome.blockedByActiveReply) {
        return result;
      }
    }
    return result;
  }

  // ---------------------------------------------------------------------
  // The API key (Open WebUI's Settings › Account). The key is never logged,
  // kept or put in an error: it goes out in a reply and nowhere else, and an
  // error says only what kind of failure it was.
  //
  // A change names the account it was asked for, and is refused, with
  // nothing sent, unless that account is the one in use. Its outcome follows
  // core's one rule ([openWebUiChangeOutcome]): made, refused, or not known
  // (`connectionFailed` with `reason: outcomeUnknown`), which the window
  // settles by reading the state again.
  //
  // A server from [ServerVersionCompat.apiKeyShownOnceVersion] shows a key
  // once, in the answer that makes it, and answers a read with a hint of it.
  // ---------------------------------------------------------------------

  /// Whether the server shows an API key once, or null when its version
  /// cannot be read. What a read of the key answers then tells by its shape
  /// ([_isKeyHint]), for the section and for the value alike, and a key
  /// just made is told as one shown once.
  bool? _apiKeyShownOnce(ServerAboutInfo? about) =>
      ServerVersionCompat.knownAtLeast(
        about?.version,
        ServerVersionCompat.apiKeyShownOnceVersion,
      );

  /// Whether [value] is the hint Open WebUI 0.14.0 keeps of a key: its
  /// first three characters, an ellipsis, and its last four. A key has no
  /// ellipsis.
  static bool _isKeyHint(String value) => value.contains('…');

  /// Refused unless [accountId] is the account whose client is in use.
  ApiService _apiFor(String accountId) {
    final api = _api();
    if (api.serverConfig.id != accountId) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'another account is in use',
      );
    }
    return api;
  }

  /// Whether this account may make an API key ([openWebUiApiKeysOffered]),
  /// read for [api]: the server's flag, the role and the permissions.
  ///
  /// Permissions that could not be read are a failed read, never "not
  /// offered": the section would otherwise go for an account that may have a
  /// key. The failed answer is dropped, so the next call asks the server
  /// again (the provider keeps a failure for its session otherwise).
  Future<bool> _apiKeysOffered(ApiService api, Object session) async {
    final about = await _about();
    _stillIn(session, api);
    final role = _container.read(currentUserProvider2)?.role;
    Map<String, dynamic>? permissions;
    if (role != 'admin') {
      try {
        permissions = await readSettled(
          _container,
          userPermissionsProvider.future,
        );
      } on Object {
        _stillIn(session, api);
        _container.invalidate(userPermissionsProvider);
        throw const RpcError(
          code: ConduitErrorCodes.serverError,
          debugMessage: 'the permissions could not be read',
        );
      }
      _stillIn(session, api);
    }
    return openWebUiApiKeysOffered(
      enableApiKeys: about?.enableApiKeys,
      role: role,
      permissions: permissions,
    );
  }

  /// `profile.security`: whether the API key is offered and exists (its
  /// value is read and dropped), and the two-step status.
  Future<AccountSecurityDto> security() async {
    final session = _session();
    final api = _api();
    var offered = await _apiKeysOffered(api, session);
    var hasKey = false;
    var keyIsHint = false;
    if (offered) {
      try {
        final key = await api.getApiKey();
        hasKey = key != null;
        keyIsHint = key != null && _isKeyHint(key);
      } on OpenWebUiAccountSecurityException catch (error) {
        _stillIn(session, api);
        if (error.failure != OpenWebUiAccountSecurityFailure.refused) {
          throw await _accountError(error.failure, api);
        }
        offered = false;
      }
      _stillIn(session, api);
    }
    TwoStepStatusDto? twoStep;
    var twoStepUnread = false;
    final about = await _about();
    _stillIn(session, api);
    // A server known to be older has no two-step verification; one whose
    // version cannot be read is asked.
    final twoStepServer = ServerVersionCompat.knownAtLeast(
      about?.version,
      ServerVersionCompat.twoStepVersion,
    );
    try {
      if (twoStepServer != false) {
        final status = await api.getTwoStepStatus();
        twoStep = TwoStepStatusDto(
          enabled: status.enabled,
          required: status.required,
          recoveryCodesRemaining: status.recoveryCodesRemaining,
        );
      }
    } on OpenWebUiAccountSecurityException catch (error) {
      _stillIn(session, api);
      switch (error.failure) {
        // A session that cannot manage two-step verification (one signed
        // in with an API key): nothing to show.
        case OpenWebUiAccountSecurityFailure.refused ||
            OpenWebUiAccountSecurityFailure.signInTooOld:
          break;
        case OpenWebUiAccountSecurityFailure.sessionExpired:
          throw await _accountError(error.failure, api);
        // Not read: told on its own row, never as no two-step at all; the
        // key section keeps what it read.
        case OpenWebUiAccountSecurityFailure.failed ||
            OpenWebUiAccountSecurityFailure.outcomeUnknown:
          twoStepUnread = true;
      }
    }
    _stillIn(session, api);
    return AccountSecurityDto(
      apiKeyOffered: offered,
      hasApiKey: hasKey,
      apiKeyShownOnce: _apiKeyShownOnce(about) ?? keyIsHint,
      twoStep: twoStep,
      twoStepUnread: twoStepUnread,
    );
  }

  /// Refused unless the account may make an API key: the same rule as the
  /// offer.
  Future<void> _requireApiKeys(Object session, ApiService api) async {
    if (!await _apiKeysOffered(api, session)) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'this account may not make an API key',
      );
    }
  }

  /// `profile.apiKey.get`: the key, to show or copy it, or the hint a server
  /// that shows a key once answers in its place.
  Future<ApiKeyValue> apiKey() async {
    final session = _session();
    final api = _api();
    await _requireApiKeys(session, api);
    final shownOnce = _apiKeyShownOnce(await _about());
    _stillIn(session, api);
    final String? key;
    try {
      key = await api.getApiKey();
    } on OpenWebUiAccountSecurityException catch (error) {
      _stillIn(session, api);
      throw await _accountError(error.failure, api);
    }
    _stillIn(session, api);
    if (key == null) {
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'the account has no API key',
      );
    }
    return ApiKeyValue(key: key, hint: shownOnce ?? _isKeyHint(key));
  }

  /// `profile.apiKey.create`: a new key, in place of any the account had,
  /// as the web's Create New Key makes one, with the key its answer
  /// carried. Made is made, whoever is signed in when the answer lands; the
  /// key is handed only to the session that asked for it.
  Future<ApiKeyCreated> createApiKey(AccountChangeRef ref) {
    final session = _session();
    return _oneAtATime(() async {
      final api = _apiFor(ref.accountId);
      _stillIn(session, api);
      await _requireApiKeys(session, api);
      // Told to copy it now unless the server is known to show it again.
      final shownOnce = _apiKeyShownOnce(await _about()) != false;
      _stillIn(session, api);
      final String? key;
      try {
        key = await api.createApiKey();
      } on OpenWebUiAccountSecurityException catch (error) {
        throw await _accountError(error.failure, api);
      }
      return ApiKeyCreated(
        key: _isIn(session, api) ? key : null,
        shownOnce: shownOnce,
      );
    });
  }

  /// `profile.apiKey.delete`. The window reads the state back.
  Future<OkResult> deleteApiKey(AccountChangeRef ref) {
    final session = _session();
    return _oneAtATime(() async {
      final api = _apiFor(ref.accountId);
      _stillIn(session, api);
      await _requireApiKeys(session, api);
      try {
        await api.deleteApiKey();
      } on OpenWebUiAccountSecurityException catch (error) {
        throw await _accountError(error.failure, api);
      }
      return const OkResult(ok: true);
    });
  }

  // ---------------------------------------------------------------------
  // Two-step verification (Open WebUI's Settings › Account): new recovery
  // codes, and signing in again first. A code typed, and the codes made, are
  // never logged, kept here or put in an error: the codes go to the
  // sign-in's own step ([AuthService.endSessionShowingRecoveryCodes]).
  // ---------------------------------------------------------------------

  /// `profile.twoStep.regenerate`: new recovery codes in place of the old
  /// ones, checked with a current code, as the web's Generate. Made, the
  /// server has signed out every session of the account, so this one ends
  /// too, and the sign-in shows the codes once. Not known, it ends all the
  /// same (whichever it was, the session may be gone), and the sign-in says
  /// the codes may have been replaced; nothing is sent again by itself.
  /// An answer that lands after another account took charge shows nothing
  /// and ends nothing here: the change was that account's.
  Future<OkResult> regenerateTwoStep(AccountTwoStepCode request) async {
    final session = _session();
    // New codes end the session: a replacement of this account under way
    // ends with it. One asked for an account no longer in use touches
    // nothing.
    _apiFor(request.accountId);
    _dropReplacement();
    return _oneAtATime(() async {
      final auth =
          _auth ??
          (throw const RpcError(
            code: ConduitErrorCodes.daemonUnavailable,
            debugMessage: 'the core is not up yet',
          ));
      final api = _apiFor(request.accountId);
      _stillIn(session, api);
      final code = request.code.trim();
      if (code.isEmpty) {
        throw const RpcError(code: ConduitErrorCodes.twoStepInvalidCode);
      }
      // Read before sending: an answer that lands once another account or
      // a newer sign-in owns the session ends nothing and hands nothing on.
      final owner = auth.owner;
      List<String> codes;
      try {
        codes = await api.regenerateTwoStepRecoveryCodes(
          code,
          recovery: request.recovery,
        );
      } on OpenWebUiTwoStepChangeException catch (error) {
        if (error.failure == OpenWebUiTwoStepChangeFailure.outcomeUnknown) {
          await _stillAccount(request.accountId);
        } else {
          _stillIn(session, api);
        }
        switch (error.failure) {
          case OpenWebUiTwoStepChangeFailure.outcomeUnknown:
            await _endSession(auth, const <String>[], owner, request.accountId);
            throw const RpcError(
              code: ConduitErrorCodes.connectionFailed,
              args: <String, String>{'reason': 'outcomeUnknown'},
            );
          default:
            throw await _twoStepChangeError(error.failure, api);
        }
      }
      await _stillAccount(request.accountId);
      await _endSession(auth, codes, owner, request.accountId);
      return const OkResult(ok: true);
    });
  }

  /// A two-step change refused by the server (never `outcomeUnknown`, which
  /// each change settles itself).
  Future<RpcError> _twoStepChangeError(
    OpenWebUiTwoStepChangeFailure failure,
    ApiService api,
  ) async => switch (failure) {
    OpenWebUiTwoStepChangeFailure.invalidCode => const RpcError(
      code: ConduitErrorCodes.twoStepInvalidCode,
    ),
    OpenWebUiTwoStepChangeFailure.tooManyAttempts => const RpcError(
      code: ConduitErrorCodes.twoStepTooManyAttempts,
    ),
    OpenWebUiTwoStepChangeFailure.signInFirst => const RpcError(
      code: ConduitErrorCodes.twoStepSignInFirst,
    ),
    OpenWebUiTwoStepChangeFailure.expired => const RpcError(
      code: ConduitErrorCodes.twoStepExpired,
    ),
    OpenWebUiTwoStepChangeFailure.refused => const RpcError(
      code: ConduitErrorCodes.unsupported,
      debugMessage: 'the server refused the request',
    ),
    OpenWebUiTwoStepChangeFailure.sessionExpired => await _accountError(
      OpenWebUiAccountSecurityFailure.sessionExpired,
      api,
    ),
    OpenWebUiTwoStepChangeFailure.outcomeUnknown => const RpcError(
      code: ConduitErrorCodes.connectionFailed,
      args: <String, String>{'reason': 'outcomeUnknown'},
    ),
  };

  // Replacing the authenticator, as the web's Replace: a current code starts
  // it (nothing is revoked yet), the new authenticator's key is read, and a
  // code from it confirms it. The server's step stays in the daemon; the
  // key, the codes typed and the codes made are never logged or kept here.

  /// The replacement under way, if any.
  _Replacement? _replacement;

  /// Moves on with every start, cancel, confirm and end of a replacement:
  /// a start answered after its replacement was cancelled or superseded
  /// keeps nothing.
  int _replacements = 0;

  /// The account the latest start was asked for: a Cancel for it stops that
  /// start, a Cancel for another account does not.
  String? _startingFor;

  void _dropReplacement() {
    _replacement = null;
    _startingFor = null;
    _replacements++;
  }

  /// `profile.twoStep.replace`: checks a current code and starts replacing
  /// the authenticator. Nothing is revoked on the server until it is
  /// confirmed, so an answer that is lost, or carries no step, is told as
  /// failed and ends nothing.
  Future<OkResult> replaceTwoStep(AccountTwoStepCode request) async {
    final session = _session();
    // Asked for an account no longer in use: refused before anything is
    // dropped.
    _apiFor(request.accountId);
    _replacement = null;
    final ticket = ++_replacements;
    _startingFor = request.accountId;
    return _oneAtATime(() async {
      final api = _apiFor(request.accountId);
      _stillIn(session, api);
      final code = request.code.trim();
      if (code.isEmpty) {
        throw const RpcError(code: ConduitErrorCodes.twoStepInvalidCode);
      }
      if (ticket != _replacements) {
        throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
      }
      final OpenWebUiTwoStepChallenge challenge;
      try {
        challenge = await api.startTwoStepReplacement(
          code,
          recovery: request.recovery,
        );
      } on OpenWebUiTwoStepChangeException catch (error) {
        _stillIn(session, api);
        if (error.failure == OpenWebUiTwoStepChangeFailure.outcomeUnknown) {
          throw const RpcError(code: ConduitErrorCodes.twoStepFailed);
        }
        throw await _twoStepChangeError(error.failure, api);
      }
      _stillIn(session, api);
      // Cancelled or superseded while it was out: nothing is kept.
      if (ticket != _replacements) {
        throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
      }
      _startingFor = null;
      _replacement = _Replacement(
        accountId: request.accountId,
        session: session,
        api: api,
        challenge: challenge,
        label: _accountLabel(),
      );
      return const OkResult(ok: true);
    });
  }

  /// The replacement under way for [accountId], if it is still that
  /// account's session; refused as expired otherwise.
  _Replacement _currentReplacement(String accountId) {
    final replacement = _replacement;
    if (replacement == null ||
        replacement.accountId != accountId ||
        !identical(replacement.session, _session()) ||
        !identical(replacement.api, _container.read(apiServiceProvider))) {
      if (replacement?.accountId == accountId) _dropReplacement();
      throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
    }
    return replacement;
  }

  /// `profile.twoStep.setup`: what to add to the new authenticator app.
  Future<TwoStepSetup> twoStepSetup(AccountChangeRef ref) async {
    final replacement = _currentReplacement(ref.accountId);
    final OpenWebUiTwoStepSetup setup;
    try {
      setup = await replacement.api.startTwoStepEnrollment(
        replacement.challenge.challengeToken,
      );
    } on OpenWebUiTwoStepException catch (error) {
      if (error.failure == OpenWebUiTwoStepFailure.expired &&
          identical(_replacement, replacement)) {
        _dropReplacement();
      }
      throw RpcError(
        code: switch (error.failure) {
          OpenWebUiTwoStepFailure.expired => ConduitErrorCodes.twoStepExpired,
          OpenWebUiTwoStepFailure.tooManyAttempts =>
            ConduitErrorCodes.twoStepTooManyAttempts,
          OpenWebUiTwoStepFailure.invalidCode ||
          OpenWebUiTwoStepFailure.failed => ConduitErrorCodes.twoStepFailed,
        },
      );
    }
    // Cancelled, superseded or another account meanwhile: not its key.
    if (!identical(_replacement, replacement)) {
      throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
    }
    _stillIn(replacement.session, replacement.api);
    return TwoStepSetup(
      manualKey: setup.manualKey,
      qrSvg: setup.qrSvg,
      authenticatorUri: setup
          .authenticatorUri(account: replacement.label)
          .toString(),
    );
  }

  /// `profile.twoStep.confirm`: a code from the new authenticator replaces
  /// the old one. Made, every session of the account is signed out, this
  /// one ends too, and the sign-in shows the new codes once; not known, it
  /// ends all the same and the sign-in says the codes may have been
  /// replaced, as after Generate Recovery Codes. A wrong code keeps the step
  /// for another try; an expired one is gone.
  Future<OkResult> confirmTwoStep(AccountTwoStepCode request) {
    final session = _session();
    // The step the user saw when they confirmed: one a newer start replaced
    // before this confirm's turn is not this code's.
    final askedFor = _replacement;
    return _oneAtATime(() async {
      final auth =
          _auth ??
          (throw const RpcError(
            code: ConduitErrorCodes.daemonUnavailable,
            debugMessage: 'the core is not up yet',
          ));
      final api = _apiFor(request.accountId);
      _stillIn(session, api);
      final replacement = _currentReplacement(request.accountId);
      if (!identical(replacement, askedFor)) {
        throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
      }
      final code = request.code.trim();
      if (code.isEmpty) {
        throw const RpcError(code: ConduitErrorCodes.twoStepInvalidCode);
      }
      final owner = auth.owner;
      List<String> codes;
      try {
        codes = await replacement.api.confirmTwoStepReplacement(
          replacement.challenge.challengeToken,
          code,
        );
      } on OpenWebUiTwoStepChangeException catch (error) {
        final retry =
            error.failure == OpenWebUiTwoStepChangeFailure.invalidCode ||
            error.failure == OpenWebUiTwoStepChangeFailure.tooManyAttempts;
        if (!retry && identical(_replacement, replacement)) {
          _dropReplacement();
        }
        if (error.failure == OpenWebUiTwoStepChangeFailure.outcomeUnknown) {
          await _stillAccount(request.accountId);
          await _endSession(auth, const <String>[], owner, request.accountId);
          throw const RpcError(
            code: ConduitErrorCodes.connectionFailed,
            args: <String, String>{'reason': 'outcomeUnknown'},
          );
        }
        _stillIn(session, api);
        // Any other refusal (Open WebUI's 409 "Authentication changed in
        // another request" or "is busy") ended the step here: told as
        // expired, so the window drops the key and starts from a current
        // code again.
        if (error.failure == OpenWebUiTwoStepChangeFailure.refused) {
          throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
        }
        throw await _twoStepChangeError(error.failure, api);
      }
      if (identical(_replacement, replacement)) _dropReplacement();
      await _stillAccount(request.accountId);
      await _endSession(auth, codes, owner, request.accountId);
      return const OkResult(ok: true);
    });
  }

  /// `profile.twoStep.cancel`: abandons the replacement [ref]'s account has
  /// under way, kept or still starting, even once another account is in
  /// use; one another account started is left alone. Nothing is sent.
  OkResult cancelTwoStep(AccountChangeRef ref) {
    if (_replacement?.accountId == ref.accountId) _replacement = null;
    if (_startingFor == ref.accountId) {
      _startingFor = null;
      _replacements++;
    }
    return const OkResult(ok: true);
  }

  /// The account's email or username, which labels the new authenticator.
  String _accountLabel() {
    final user = _container.read(currentUserProvider2);
    if (user == null) return '';
    return user.email.isNotEmpty ? user.email : user.username;
  }

  /// The session ends and the sign-in shows [codes] (or the notice), unless
  /// another owner took over since [owner] was read: then the codes, made
  /// on the server, are lost, and the call is refused as the session's
  /// (`auth.sessionExpired`), as a change for an account no longer in use.
  Future<void> _endSession(
    AuthService auth,
    List<String> codes,
    int owner,
    String accountId,
  ) async {
    if (!await auth.endSessionShowingRecoveryCodes(
      codes,
      owner: owner,
      accountId: accountId,
    )) {
      // The server made (or may have made) the codes: told, so a pane that
      // is still this account's can say they may have been replaced.
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'codesNotShown'},
        debugMessage: 'another account or a newer sign-in took over',
      );
    }
  }

  /// After a change the server made (or may have made): the account is still
  /// the one in use. Its session may already be ending, as the server cut
  /// its sockets before it answered, so only the account is checked.
  Future<void> _stillAccount(String accountId) async {
    final active = await readSettled(_container, activeServerProvider.future);
    if (active?.id != accountId) {
      // After the server answered: the codes may have been made.
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        args: <String, String>{'reason': 'codesNotShown'},
        debugMessage: 'another account is in use',
      );
    }
  }

  /// `profile.signInAgain`: ends the account's session so it can sign in
  /// again, as a two-step change needs a sign-in less than five minutes old.
  /// Signs out as the account menu does, keeping what is stored for it.
  Future<OkResult> signInAgain(AccountChangeRef ref) async {
    _apiFor(ref.accountId);
    _dropReplacement();
    final auth =
        _auth ??
        (throw const RpcError(
          code: ConduitErrorCodes.daemonUnavailable,
          debugMessage: 'the core is not up yet',
        ));
    final session = _session();
    final api = _apiFor(ref.accountId);
    _stillIn(session, api);
    if (!await auth.endSessionToSignInAgain(ref.accountId)) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'another account is in use',
      );
    }
    return const OkResult(ok: true);
  }

  // ---------------------------------------------------------------------
  // User variables (Open WebUI's Settings › Account). The server fills
  // `{{user.variables.<name>}}` in model system prompts with them, so a value
  // is never logged, kept here or put in an error: only names, row numbers
  // and the kind of failure.
  // ---------------------------------------------------------------------

  /// `profile.variables`: the account's user variables, in the server's
  /// order. Read after every change asked before it (the window's read-back,
  /// and a first read while a save is out, wait for it): a read never
  /// answers with the set from before a save that can still commit.
  Future<UserVariablesDto> variables() {
    final asked = _account();
    return _oneAtATime(() => _variables(asked));
  }

  /// Who the account in use is: its preference scope, its client's server
  /// and its signed-in user. A details save refreshes the sign-in (a new
  /// session, the same account), so a read queued behind it is checked
  /// against this, not against the session it was asked in.
  (String?, String?, String?) _account() => (
    currentPreferenceAccountId(),
    _container.read(apiServiceProvider)?.serverConfig.id,
    _container.read(currentUserProvider2)?.id,
  );

  Future<UserVariablesDto> _variables((String?, String?, String?) asked) async {
    if (_account() != asked) {
      throw const RpcError(
        code: ConduitErrorCodes.sessionExpired,
        debugMessage: 'another account is in use',
      );
    }
    final session = _session();
    final api = _api();
    final List<OpenWebUiUserVariable> variables;
    try {
      variables = await api.getUserVariables();
    } on OpenWebUiAccountSecurityException catch (error) {
      _stillIn(session, api);
      throw await _accountError(error.failure, api);
    }
    _stillIn(session, api);
    return UserVariablesDto(
      variables: [
        for (final v in variables)
          UserVariableDto(name: v.name, value: v.value),
      ],
    );
  }

  /// `profile.variables.update`: the rows as typed, checked as the web
  /// checks them before anything is sent ([openWebUiUserVariablesPayload]),
  /// then saved for [UserVariablesEdit.accountId] only. The window reads
  /// them back.
  Future<OkResult> updateVariables(UserVariablesEdit edit) {
    final session = _session();
    return _oneAtATime(() async {
      final api = _apiFor(edit.accountId);
      _stillIn(session, api);
      List<OpenWebUiUserVariable> rows(List<UserVariableDto> dtos) => [
        for (final row in dtos) OpenWebUiUserVariable(row.name, row.value),
      ];
      final Map<String, String> payload;
      try {
        payload = openWebUiUserVariablesPayload(rows(edit.variables));
        if (edit.saved case final saved?
            when openWebUiUserVariablesUnchanged(
              rows(edit.variables),
              rows(saved),
            )) {
          return const OkResult(ok: true);
        }
      } on OpenWebUiUserVariablesProblem catch (problem) {
        throw RpcError(
          code: ConduitErrorCodes.invalidParams,
          args: <String, String>{
            'reason': problem.kind.name,
            if (problem.row case final row?) 'row': '$row',
          },
          debugMessage: 'user variables: ${problem.kind.name}',
        );
      }
      try {
        await api.updateUserVariables(payload);
      } on OpenWebUiAccountSecurityException catch (error) {
        // Another account in charge by now hears nothing of this one's
        // outcome, and its window saves nothing after it.
        _stillIn(session, api);
        throw await _accountError(error.failure, api);
      }
      _stillIn(session, api);
      return const OkResult(ok: true);
    });
  }

  /// [failure] as the window is told it. A 401 is the session, not a
  /// permission: the account's own sign-in read is asked once, which takes
  /// the app's ordinary session-expired path when the server really ended
  /// the session.
  Future<RpcError> _accountError(
    OpenWebUiAccountSecurityFailure failure,
    ApiService api,
  ) async {
    switch (failure) {
      case OpenWebUiAccountSecurityFailure.refused:
        return const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'the server refused the request',
        );
      case OpenWebUiAccountSecurityFailure.signInTooOld:
        return const RpcError(code: ConduitErrorCodes.signInTooOld);
      case OpenWebUiAccountSecurityFailure.sessionExpired:
        try {
          await api.getCurrentUser();
        } on Object {
          // The interceptor has reported the ended session.
        }
        return const RpcError(code: ConduitErrorCodes.sessionExpired);
      case OpenWebUiAccountSecurityFailure.outcomeUnknown:
        return const RpcError(
          code: ConduitErrorCodes.connectionFailed,
          args: <String, String>{'reason': 'outcomeUnknown'},
        );
      case OpenWebUiAccountSecurityFailure.failed:
        return const RpcError(code: ConduitErrorCodes.serverError);
    }
  }
}

/// A replacement of an account's authenticator under way: the account, the
/// account session and client it began in, the server's step (whose token
/// never leaves the daemon) and the label for the new authenticator.
final class _Replacement {
  const _Replacement({
    required this.accountId,
    required this.session,
    required this.api,
    required this.challenge,
    required this.label,
  });

  final String accountId;
  final Object session;
  final ApiService api;
  final OpenWebUiTwoStepChallenge challenge;
  final String label;
}
