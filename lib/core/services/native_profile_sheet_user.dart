import 'dart:typed_data';

import 'package:conduit_core/models/account_metadata.dart';

class NativeProfileSheetUser {
  const NativeProfileSheetUser({
    required this.displayName,
    required this.email,
    required this.initials,
    this.avatarUrl,
    this.avatarBytes,
    this.avatarIsTemplate = false,
    this.avatarHeaders = const {},
    this.bio,
    this.gender,
    this.dateOfBirth,
    this.profileImageUrl,
    this.refused,
  });

  final String displayName;
  final String email;
  final String initials;
  final String? avatarUrl;
  final Uint8List? avatarBytes;
  final bool avatarIsTemplate;
  final Map<String, String> avatarHeaders;

  /// Account profile fields (parity with Flutter account settings).
  final String? bio;
  final String? gender;
  final String? dateOfBirth;

  /// Persisted profile image URL from the server (used when the user does not change the avatar).
  final String? profileImageUrl;

  /// What was typed in the editors and the server refused: they start from it.
  final AccountProfileChange? refused;

  Map<String, Object?> toMap() {
    return {
      'displayName': displayName,
      'email': email,
      'initials': initials,
      'avatarUrl': avatarUrl,
      'avatarBytes': avatarBytes,
      'avatarIsTemplate': avatarIsTemplate,
      'avatarHeaders': avatarHeaders,
      if (bio != null) 'bio': bio,
      if (gender != null) 'gender': gender,
      if (dateOfBirth != null) 'dateOfBirth': dateOfBirth,
      if (profileImageUrl != null) 'profileImageUrl': profileImageUrl,
      'refusedName': ?refused?.name,
      'refusedBio': ?refused?.bio,
      'refusedGender': ?refused?.gender,
      'refusedDateOfBirth': ?refused?.dateOfBirth,
    };
  }
}
