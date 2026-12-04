import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/auth/openwebui_account_security.dart';
import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/models/server_about_info.dart';
import 'package:conduit_core/utils/account_profile_form.dart';
import 'package:conduit_core/utils/emoji_shortcodes.dart';
import 'package:conduit_core/utils/profile_avatar.dart';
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

  /// Still the account [session] and [api] were read in.
  void _stillIn(Object session, ApiService api) {
    if (!identical(session, _session()) ||
        !identical(api, _container.read(apiServiceProvider))) {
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

  /// Signs out of every saved account, the inactive ones first, each as
  /// `accounts.remove` does. A reply being written in the active one stops
  /// it unless [SignOutAll.force].
  Future<AccountChangeResult> signOutAll(SignOutAll request) async {
    final accounts =
        _accounts ??
        (throw const RpcError(
          code: ConduitErrorCodes.daemonUnavailable,
          debugMessage: 'the core is not up yet',
        ));
    final list = await accounts.list();
    final ordered = <AccountSummary>[
      ...list.accounts.where((a) => a.id != list.activeAccountId),
      ...list.accounts.where((a) => a.id == list.activeAccountId),
    ];
    var result = AccountChangeResult(
      outcome: AccountChangeOutcome.done,
      accounts: list,
    );
    for (final account in ordered) {
      result = await accounts.remove(
        AccountRef(accountId: account.id, force: request.force),
      );
      if (result.outcome == AccountChangeOutcome.blockedByActiveReply) {
        return result;
      }
    }
    return result;
  }

  // ---------------------------------------------------------------------
  // The API key and two-step verification (Open WebUI's Settings ›
  // Account). An API key, a setup key, a code or a recovery code is never
  // logged, kept or put in an error: each goes out in a reply and nowhere
  // else, and an error says only what kind of failure it was.
  //
  // A change names the account it was asked for, and is refused, with
  // nothing sent, unless that account is the one in use. Its outcome follows
  // core's one rule ([openWebUiChangeOutcome]): made, refused, or not known
  // (`connectionFailed` with `reason: outcomeUnknown`), which the window
  // settles by reading the state again.
  // ---------------------------------------------------------------------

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
        permissions = null;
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
  /// value is read and dropped), and two-step verification.
  Future<AccountSecurityDto> security() async {
    final session = _session();
    final api = _api();
    var offered = await _apiKeysOffered(api, session);
    var hasKey = false;
    if (offered) {
      try {
        hasKey = await api.getApiKey() != null;
      } on OpenWebUiAccountSecurityException catch (error) {
        _stillIn(session, api);
        if (error.failure != OpenWebUiAccountSecurityFailure.refused) {
          throw await _apiKeyError(error.failure, api);
        }
        offered = false;
      }
      _stillIn(session, api);
    }
    TwoStepStatusDto? twoStep;
    try {
      final status = await api.getTwoStepStatus();
      twoStep = TwoStepStatusDto(
        enabled: status.enabled,
        required: status.required,
        recoveryCodesRemaining: status.recoveryCodesRemaining,
      );
    } on OpenWebUiTwoStepException catch (error) {
      _stillIn(session, api);
      switch (error.failure) {
        // A session that cannot manage two-step verification (Open WebUI
        // refuses one signed in with an API key: "A human session is
        // required."): nothing to show.
        case OpenWebUiTwoStepFailure.expired:
          twoStep = null;
        // The session itself was refused.
        case OpenWebUiTwoStepFailure.reauthenticationRequired ||
            OpenWebUiTwoStepFailure.invalidCode:
          throw await _apiKeyError(
            OpenWebUiAccountSecurityFailure.sessionExpired,
            api,
          );
        // Not read: told, so the window offers Try Again rather than
        // hiding the section.
        case _:
          throw const RpcError(code: ConduitErrorCodes.serverError);
      }
    }
    _stillIn(session, api);
    return AccountSecurityDto(
      apiKeyOffered: offered,
      hasApiKey: hasKey,
      twoStep: twoStep,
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

  /// `profile.apiKey.get`: the key, to show or copy it.
  Future<ApiKeyValue> apiKey() async {
    final session = _session();
    final api = _api();
    await _requireApiKeys(session, api);
    final String? key;
    try {
      key = await api.getApiKey();
    } on OpenWebUiAccountSecurityException catch (error) {
      _stillIn(session, api);
      throw await _apiKeyError(error.failure, api);
    }
    _stillIn(session, api);
    return ApiKeyValue(
      key:
          key ??
          (throw const RpcError(
            code: ConduitErrorCodes.notFound,
            debugMessage: 'the account has no API key',
          )),
    );
  }

  /// `profile.apiKey.create`: a new key, in place of any the account had,
  /// as the web's Create New Key makes one. The window reads it back.
  Future<OkResult> createApiKey(AccountChangeRef ref) {
    final session = _session();
    return _oneAtATime(() async {
      final api = _apiFor(ref.accountId);
      _stillIn(session, api);
      await _requireApiKeys(session, api);
      try {
        await api.createApiKey();
      } on OpenWebUiAccountSecurityException catch (error) {
        throw await _apiKeyError(error.failure, api);
      }
      return const OkResult(ok: true);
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
        throw await _apiKeyError(error.failure, api);
      }
      return const OkResult(ok: true);
    });
  }

  /// [failure] as the window is told it. A 401 is the session, not a
  /// permission: the account's own sign-in read is asked once, which takes
  /// the app's ordinary session-expired path when the server really ended
  /// the session.
  Future<RpcError> _apiKeyError(
    OpenWebUiAccountSecurityFailure failure,
    ApiService api,
  ) async {
    switch (failure) {
      case OpenWebUiAccountSecurityFailure.refused:
        return const RpcError(
          code: ConduitErrorCodes.unsupported,
          debugMessage: 'the server refused the API key request',
        );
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

  /// A replacement of the authenticator under way: the account session
  /// and client it began in, and the server's step. Held here, as a
  /// sign-in's step is; the challenge token never leaves.
  _Replacement? _replacement;

  /// Moves on with every start, cancel and confirm of a replacement: a
  /// start answered after its replacement was cancelled or superseded is
  /// never kept.
  int _replacements = 0;

  /// The account's email or username, which labels the authenticator.
  String _accountLabel() {
    final user = _container.read(currentUserProvider2);
    if (user == null) return '';
    return user.email.isNotEmpty ? user.email : user.username;
  }

  /// `profile.twoStep.replace`: checks a current code and starts replacing
  /// the authenticator. Nothing changes until it is confirmed.
  Future<OkResult> replaceTwoStep(AccountTwoStepCode params) async {
    final session = _session();
    final api = _apiFor(params.accountId);
    if (params.code.trim().isEmpty) {
      throw const RpcError(code: ConduitErrorCodes.twoStepInvalidCode);
    }
    _replacement = null;
    final ticket = ++_replacements;
    final OpenWebUiTwoStepChallenge challenge;
    try {
      challenge = await api.startTwoStepReplacement(
        params.code,
        recovery: params.recovery,
      );
    } on Object catch (error) {
      _stillIn(session, api);
      throw _twoStepError(error);
    }
    _stillIn(session, api);
    if (ticket != _replacements) {
      throw const RpcError(
        code: ConduitErrorCodes.twoStepExpired,
        args: <String, String>{'reason': 'superseded'},
      );
    }
    _replacement = _Replacement(session, api, challenge, _accountLabel());
    return const OkResult(ok: true);
  }

  /// The replacement under way, if it is still this account session's.
  _Replacement _currentReplacement() {
    final replacement = _replacement;
    if (replacement == null ||
        !identical(replacement.session, _session()) ||
        !identical(replacement.api, _container.read(apiServiceProvider))) {
      _replacement = null;
      throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
    }
    return replacement;
  }

  /// `profile.twoStep.setup`: what to add to the new authenticator app.
  Future<TwoStepSetup> twoStepSetup() async {
    final replacement = _currentReplacement();
    final OpenWebUiTwoStepSetup setup;
    try {
      setup = await replacement.api.startTwoStepEnrollment(
        replacement.challenge.challengeToken,
      );
    } on Object catch (error) {
      throw _twoStepError(error);
    }
    // Cancelled, or another account, meanwhile: not this one's key.
    if (!identical(_replacement, replacement)) {
      throw const RpcError(code: ConduitErrorCodes.twoStepExpired);
    }
    _stillIn(replacement.session, replacement.api);
    return TwoStepSetup(
      manualKey: setup.manualKey,
      qrSvg: setup.qrSvg,
      authenticatorUri: setup
          .authenticatorUri(account: replacement.account)
          .toString(),
    );
  }

  /// `profile.twoStep.confirm`: a code from the new authenticator replaces
  /// the old one. The server signs every session of the account out; this
  /// one's session ends too, and the sign-in shows the new recovery codes.
  Future<OkResult> confirmTwoStep(AccountTwoStepCode params) async {
    _apiFor(params.accountId);
    final replacement = _currentReplacement();
    if (params.code.trim().isEmpty) {
      throw const RpcError(code: ConduitErrorCodes.twoStepInvalidCode);
    }
    final List<String> codes;
    try {
      codes = await replacement.api.confirmTwoStepReplacement(
        replacement.challenge.challengeToken,
        params.code,
      );
    } on Object catch (error) {
      final failure = error is OpenWebUiTwoStepException ? error.failure : null;
      // An answer lost after the server may have replaced it: the step is
      // spent either way.
      if (failure == OpenWebUiTwoStepFailure.outcomeUnknown &&
          identical(_replacement, replacement)) {
        _replacement = null;
        _replacements++;
      }
      throw _twoStepError(error);
    }
    if (identical(_replacement, replacement)) {
      _replacement = null;
      _replacements++;
    }
    await _endSessionShowing(codes, replacement.session, replacement.api);
    return const OkResult(ok: true);
  }

  /// `profile.twoStep.cancel`: abandons a replacement, started or still
  /// starting, for [ref]'s account.
  OkResult cancelTwoStep(AccountChangeRef ref) {
    // The replacement held for [ref]'s account goes, even once another
    // account is in use; one another account started is left alone.
    if (_replacement?.api.serverConfig.id == ref.accountId) {
      _replacement = null;
    }
    final api = _container.read(apiServiceProvider);
    if (api == null || api.serverConfig.id == ref.accountId) {
      _replacements++;
    }
    return const OkResult(ok: true);
  }

  /// `profile.twoStep.regenerate`: new recovery codes, checked with a
  /// current code. The server signs every session of the account out;
  /// this one's session ends too, and the sign-in shows the codes.
  Future<OkResult> regenerateTwoStep(AccountTwoStepCode params) async {
    final session = _session();
    final api = _apiFor(params.accountId);
    if (params.code.trim().isEmpty) {
      throw const RpcError(code: ConduitErrorCodes.twoStepInvalidCode);
    }
    _replacement = null;
    _replacements++;
    final List<String> codes;
    try {
      codes = await api.regenerateTwoStepRecoveryCodes(
        params.code,
        recovery: params.recovery,
      );
    } on Object catch (error) {
      throw _twoStepError(error);
    }
    await _endSessionShowing(codes, session, api);
    return const OkResult(ok: true);
  }

  /// Ends this account's session once the server signed it out, keeping
  /// everything stored for it here, and hands [codes] (none when the
  /// server's answer carried none this app can read) to the sign-in. Codes
  /// for an account no longer in use are dropped unseen.
  Future<void> _endSessionShowing(
    List<String> codes,
    Object session,
    ApiService api,
  ) async {
    _stillIn(session, api);
    final auth =
        _auth ??
        (throw const RpcError(
          code: ConduitErrorCodes.daemonUnavailable,
          debugMessage: 'the core is not up yet',
        ));
    await auth.endSessionShowingRecoveryCodes(codes, account: _accountLabel());
  }

  /// `profile.signInAgain`: ends the account's session to sign in again,
  /// keeping everything stored for it here.
  Future<OkResult> signInAgain(AccountChangeRef ref) async {
    final session = _session();
    final api = _apiFor(ref.accountId);
    _replacement = null;
    _replacements++;
    _stillIn(session, api);
    final auth =
        _auth ??
        (throw const RpcError(
          code: ConduitErrorCodes.daemonUnavailable,
          debugMessage: 'the core is not up yet',
        ));
    await auth.endSessionToSignInAgain();
    return const OkResult(ok: true);
  }

  static RpcError _twoStepError(Object error) {
    if (error is RpcError) return error;
    final failure = error is OpenWebUiTwoStepException
        ? error.failure
        : OpenWebUiTwoStepFailure.failed;
    return switch (failure) {
      OpenWebUiTwoStepFailure.invalidCode => const RpcError(
        code: ConduitErrorCodes.twoStepInvalidCode,
      ),
      OpenWebUiTwoStepFailure.expired => const RpcError(
        code: ConduitErrorCodes.twoStepExpired,
      ),
      OpenWebUiTwoStepFailure.tooManyAttempts => const RpcError(
        code: ConduitErrorCodes.twoStepTooManyAttempts,
      ),
      OpenWebUiTwoStepFailure.reauthenticationRequired => const RpcError(
        code: ConduitErrorCodes.twoStepReauthenticate,
      ),
      OpenWebUiTwoStepFailure.outcomeUnknown => const RpcError(
        code: ConduitErrorCodes.connectionFailed,
        args: <String, String>{'reason': 'outcomeUnknown'},
      ),
      OpenWebUiTwoStepFailure.failed => const RpcError(
        code: ConduitErrorCodes.twoStepFailed,
      ),
    };
  }
}

/// A replacement of the authenticator under way (see
/// [ProfileService.replaceTwoStep]).
final class _Replacement {
  _Replacement(this.session, this.api, this.challenge, this.account);

  final Object session;
  final ApiService api;
  final OpenWebUiTwoStepChallenge challenge;
  final String account;

  @override
  String toString() => '_Replacement(<redacted>)';
}
