import 'dart:convert';
import 'dart:ui' as ui;

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show cleanupTerminalAttachmentFile;
import 'package:conduit_core/utils/account_profile_form.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/profile_avatar.dart';
import 'package:flutter/services.dart' show TextCapitalization;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/services/native_sheet_hydration_service.dart';
import '../../../core/utils/native_sheet_utils.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/adaptive_date_time_picker.dart';
import '../../../shared/widgets/adaptive_selection_sheet.dart';
import '../../../shared/widgets/avatar_initials.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../chat/services/file_attachment_service.dart';
import '../settings_pages.dart';

/// The Profile page rows the Flutter Settings pages edit themselves, as the
/// native sheet draws its own editors for them.
const settingsProfileEditorIds = {
  'profile-photo',
  'profile-name',
  'profile-about',
  'profile-details',
};

/// Edits the field behind Profile row [rowId] and saves that field, with the
/// rest as the server has it ([AccountProfile.edit]); nothing once another
/// account has taken over.
///
/// The profile the page shows may be the copy kept from before a refresh
/// that is still running or failed; editing goes on from that copy, as long
/// as it belongs to the account signed in.
Future<void> editSettingsProfileField(
  BuildContext context,
  WidgetRef ref,
  String rowId,
) async {
  final l10n = AppLocalizations.of(context)!;
  final profiles = ref.read(accountProfileProvider.notifier);
  final session = profiles.session;
  final profile = _profileHeld(ref);
  if (profile == null) {
    UiUtils.showMessage(context, l10n.unableToLoadProfile, isError: true);
    return;
  }
  final surface = ref.read(settingsSurfaceProvider);
  // Words the server refused are in their editor again.
  final typed = profiles.refused?.on(profile) ?? profile;
  final edit = switch (rowId) {
    'profile-name' => _editName(context, l10n, typed),
    'profile-about' => _editAbout(context, l10n, typed),
    'profile-details' => _editDetails(context, l10n, typed, held: profile),
    'profile-photo' => _editPhoto(context, ref, l10n, profile),
    _ => Future<AccountProfileChange?>.value(),
  };
  final change = await edit;
  // What it opened with may have been on its way and refused since. A photo is picked
  // anew each time.
  final again =
      change != null &&
      context.mounted &&
      session == profiles.session &&
      (change.profileImageUrl != null || _inBoth(change, profiles.refused));
  final from = again ? _profileHeld(ref) ?? profile : profile;
  if (change == null || !_differs(change, from)) {
    // Left, or typed back to what the server has: refused words are let go of.
    if (session == profiles.session) {
      profiles.letGo(change ?? _fieldsOf(rowId));
    }
    return;
  }
  if (!context.mounted) return;
  // The edit is for the sign-in the editor opened in, or for none.
  if (session != profiles.session) {
    UiUtils.showMessage(context, l10n.unableToLoadProfile, isError: true);
    return;
  }
  // This page only: the native sheet's editors hold a profile of their own.
  void draw(AccountMetadata shown) => ref
      .read(settingsPagesProvider.notifier)
      .patch(
        detailId: NativeSheetRoutes.profile,
        title: nativeProfileTitle(l10n),
        items: const [],
        clearSubtitle: true,
        sections: buildNativeProfileDetailSections(
          l10n,
          displayName: shown.name,
          accountProfile: shown,
        ),
      );
  try {
    final edited = profiles.edit(change);
    draw(_profileHeld(ref) ?? profiles.withEdits(profile));
    final saved = profiles.withEdits(await edited);
    // Settings is gone, or another account took over while it was sent: its
    // Profile page is not this one's.
    if (!context.mounted || session != profiles.session) return;
    draw(saved);
    UiUtils.showMessage(context, l10n.profileUpdated);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'settings-profile-save-failed',
      scope: 'settings/profile',
      error: error,
      stackTrace: stackTrace,
    );
    if (session != profiles.session) return;
    // At once, each field for itself: reading the server again can take long.
    if (context.mounted) {
      draw(_profileHeld(ref) ?? profiles.withEdits(profile));
    }
    // Shown as saved until now: said also where Settings was left since.
    await surface.say(l10n, l10n.artifactSaveFailed, isError: true);
    if (!context.mounted || session != profiles.session) return;
    // What the server still has.
    await ref
        .read(nativeSheetHydrationServiceProvider)
        .hydrateFlutterProfileDetail(l10n);
  }
}

/// The fields that the editor behind Profile row [rowId] has.
AccountProfileChange _fieldsOf(String rowId) => switch (rowId) {
  'profile-name' => const AccountProfileChange(name: ''),
  'profile-about' => const AccountProfileChange(bio: ''),
  'profile-details' => const AccountProfileChange(gender: '', dateOfBirth: ''),
  _ => const AccountProfileChange(),
};

/// Whether [refused] has a field that [change] has.
bool _inBoth(AccountProfileChange change, AccountProfileChange? refused) =>
    (change.name != null && refused?.name != null) ||
    (change.bio != null && refused?.bio != null) ||
    (change.gender != null && refused?.gender != null) ||
    (change.dateOfBirth != null && refused?.dateOfBirth != null);

/// Whether [change] is more than what [profile] has.
bool _differs(AccountProfileChange change, AccountMetadata profile) {
  bool other(String? to, String? from) =>
      to != null && to != (from ?? '').trim();
  return other(change.name, profile.name) ||
      other(change.bio, profile.bio) ||
      other(change.gender, profile.gender) ||
      other(change.dateOfBirth, profile.dateOfBirth) ||
      other(
        change.profileImageUrl,
        normalizeProfileImageUrl(profile.profileImageUrl),
      );
}

/// The profile the app holds for the account signed in, with the edits on
/// their way. The copy kept from before a refresh counts, but never one left
/// from another account.
AccountMetadata? _profileHeld(WidgetRef ref) {
  final userId = ref.read(currentUserProvider2)?.id;
  final serverId = ref.read(apiServiceProvider)?.serverConfig.id;
  if (userId == null || serverId == null) return null;
  final profiles = ref.read(accountProfileProvider.notifier);
  final profile = profiles.profileOn(serverId);
  return profile?.id == userId ? profiles.withEdits(profile!) : null;
}

/// What was typed can't be saved, as its editor said: nothing is let go of for that.
const _notValid = AccountProfileChange();

Future<AccountProfileChange?> _editName(
  BuildContext context,
  AppLocalizations l10n,
  AccountMetadata profile,
) async {
  final name = await ThemedDialogs.promptTextInput(
    context,
    title: l10n.name,
    hintText: l10n.name,
    initialValue: profile.name,
    takesUnchanged: true,
    takesEmpty: true,
    textCapitalization: TextCapitalization.words,
  );
  if (name == null || !context.mounted) return null;
  if (name.trim().isEmpty) {
    UiUtils.showMessage(context, l10n.nameRequired);
    return _notValid;
  }
  return AccountProfileChange(name: name.trim());
}

Future<AccountProfileChange?> _editAbout(
  BuildContext context,
  AppLocalizations l10n,
  AccountMetadata profile,
) async {
  final bio = await ThemedDialogs.promptTextInput(
    context,
    title: l10n.bioLabel,
    hintText: l10n.bioHint,
    initialValue: profile.bio ?? '',
    takesUnchanged: true,
    takesEmpty: true,
  );
  if (bio == null) return null;
  return AccountProfileChange(bio: bio.trim());
}

/// Gender, then birthday: the two fields the Profile details row sums up. [held] is the
/// profile without the words in [profile] that the server refused.
Future<AccountProfileChange?> _editDetails(
  BuildContext context,
  AppLocalizations l10n,
  AccountMetadata profile, {
  required AccountMetadata held,
}) async {
  final current = splitProfileGender(profile.gender);
  final choice = await _pick(
    context,
    title: l10n.profileDetails,
    selected: null,
    options: [
      (id: 'gender', label: l10n.genderLabel),
      (id: 'birth', label: l10n.birthDateLabel),
    ],
  );
  if (choice == null || !context.mounted) return null;
  if (choice == 'birth') {
    // A saved date can be cleared, as the native editor's Clear does, and once more
    // where the server refused that.
    final typed = profile.dateOfBirth?.trim() ?? '';
    final saved = typed.isNotEmpty ? typed : held.dateOfBirth?.trim() ?? '';
    if (saved.isNotEmpty) {
      final action = await _pick(
        context,
        title: l10n.birthDateLabel,
        selected: null,
        options: [
          (id: 'select', label: l10n.selectBirthDate),
          (id: 'clear', label: l10n.clear),
        ],
      );
      if (action == null || !context.mounted) return null;
      if (action == 'clear') return const AccountProfileChange(dateOfBirth: '');
    }
    final initial = clampProfileBirthDate(
      parseProfileBirthDate(saved) ?? DateTime(1990),
    );
    final picked = await showAdaptiveDatePicker(
      context,
      initial: initial,
      first: kEarliestProfileBirthDate,
      last: DateTime.now(),
      title: l10n.birthDateLabel,
    );
    if (picked == null || !context.mounted) return null;
    return AccountProfileChange(dateOfBirth: formatProfileBirthDate(picked));
  }
  final gender = await _pick(
    context,
    title: l10n.genderLabel,
    selected: current.choice,
    options: [
      (id: '', label: l10n.genderPreferNotToSay),
      (id: 'male', label: l10n.genderMale),
      (id: 'female', label: l10n.genderFemale),
      (id: 'custom', label: l10n.genderCustom),
    ],
  );
  if (gender == null || !context.mounted) return null;
  if (gender.isEmpty) return const AccountProfileChange(gender: '');
  if (gender != 'custom') return AccountProfileChange(gender: gender);
  final custom = await ThemedDialogs.promptTextInput(
    context,
    title: l10n.customGenderLabel,
    hintText: l10n.customGenderHint,
    initialValue: current.custom,
    takesUnchanged: true,
    takesEmpty: true,
  );
  if (custom == null || !context.mounted) return null;
  if (custom.trim().isEmpty) {
    UiUtils.showMessage(context, l10n.customGenderRequired);
    return _notValid;
  }
  return AccountProfileChange(gender: resolveProfileGender('custom', custom));
}

Future<AccountProfileChange?> _editPhoto(
  BuildContext context,
  WidgetRef ref,
  AppLocalizations l10n,
  AccountMetadata profile,
) async {
  final choice = await _pick(
    context,
    title: l10n.editPhoto,
    selected: null,
    options: [
      (id: 'upload', label: l10n.uploadFromDevice),
      (id: 'initials', label: l10n.useInitials),
      (id: 'remove', label: l10n.removeAvatar),
    ],
  );
  if (choice == null || !context.mounted) return null;
  switch (choice) {
    case 'remove':
      return const AccountProfileChange(
        profileImageUrl: kDefaultProfileImagePath,
      );
    case 'initials':
      return AccountProfileChange(
        profileImageUrl: await _initialsAvatarDataUrl(profile.name),
      );
  }
  final service = ref.read(fileAttachmentServiceProvider);
  try {
    final attachment = await service?.pickImage() as LocalAttachment?;
    if (attachment == null) return null;
    final String? dataUrl;
    try {
      dataUrl = service is FileAttachmentService
          ? await service.convertImageToDataUrl(
              attachment.file,
              enableCompression: true,
              maxWidth: 250,
              maxHeight: 250,
            )
          : await convertImageFileToDataUrl(attachment.file);
    } finally {
      // The app's own copy of what was picked, whatever it is.
      await cleanupTerminalAttachmentFile(attachment.file.path);
    }
    if (dataUrl == null || dataUrl.isEmpty) {
      if (context.mounted) {
        UiUtils.showMessage(context, l10n.avatarUploadFailed, isError: true);
      }
      return null;
    }
    return AccountProfileChange(profileImageUrl: dataUrl);
  } catch (_) {
    if (context.mounted) {
      UiUtils.showMessage(
        context,
        l10n.avatarUploadFailed,
        isError: true,
      );
    }
    return null;
  }
}

Future<String?> _pick(
  BuildContext context, {
  required String title,
  required String? selected,
  required List<({String id, String label})> options,
}) {
  return showAdaptiveSelectionSheet<String>(
    context: context,
    builder: (sheetContext) => AdaptiveSelectionSheet(
      title: title,
      itemCount: options.length,
      initialChildSize: 0.42,
      minChildSize: 0.3,
      maxChildSize: 0.68,
      itemBuilder: (context, index) {
        final option = options[index];
        return AdaptiveSelectionTile(
          title: option.label,
          selected: option.id == selected,
          onTap: () => Navigator.of(sheetContext).pop(option.id),
        );
      },
    ),
  );
}

/// A round picture of [name]'s initials, as a PNG data URL, the way the
/// account's own profile editor draws one.
Future<String> _initialsAvatarDataUrl(String name) async {
  const dimension = 250;
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  const center = Offset(dimension / 2, dimension / 2);
  canvas.drawCircle(
    center,
    dimension / 2,
    Paint()..color = Color(initialsAvatarColorValue(name)),
  );
  paintAvatarInitials(
    canvas,
    Rect.fromCircle(center: center, radius: dimension / 2),
    extractAvatarInitials(name),
    const TextStyle(
      color: Color(0xFFFFFFFF),
      fontSize: 88,
      fontWeight: FontWeight.w700,
      letterSpacing: 1.5,
    ),
  );
  final image = await recorder.endRecording().toImage(dimension, dimension);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  final bytes = data?.buffer.asUint8List();
  if (bytes == null) return kDefaultProfileImagePath;
  return 'data:image/png;base64,${base64Encode(bytes)}';
}
