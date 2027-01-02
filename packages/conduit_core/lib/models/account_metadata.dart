import 'package:meta/meta.dart';

/// Editable account metadata returned by OpenWebUI session endpoints.
@immutable
class AccountMetadata {
  const AccountMetadata({
    required this.id,
    required this.email,
    required this.name,
    required this.role,
    required this.isActive,
    this.username,
    this.profileImageUrl,
    this.bio,
    this.gender,
    this.dateOfBirth,
    this.timezone,
    this.statusEmoji,
    this.statusMessage,
    this.statusExpiresAt,
    this.info = const <String, dynamic>{},
  });

  final String id;
  final String email;
  final String name;
  final String role;
  final bool isActive;
  final String? username;
  final String? profileImageUrl;
  final String? bio;
  final String? gender;
  final String? dateOfBirth;
  final String? timezone;
  final String? statusEmoji;
  final String? statusMessage;
  final int? statusExpiresAt;
  final Map<String, dynamic> info;

  String get displayName {
    if (name.trim().isNotEmpty) {
      return name.trim();
    }
    final fallback = username?.trim();
    return fallback != null && fallback.isNotEmpty ? fallback : email;
  }

  bool get hasStatus =>
      (statusEmoji?.trim().isNotEmpty ?? false) ||
      (statusMessage?.trim().isNotEmpty ?? false);

  factory AccountMetadata.fromJson(
    Map<String, dynamic> json, {
    Map<String, dynamic>? info,
  }) {
    final mergedInfo = Map<String, dynamic>.unmodifiable(info ?? const {});

    return AccountMetadata(
      id: (json['id'] ?? '').toString(),
      email: (json['email'] ?? '').toString(),
      name: (json['name'] ?? json['username'] ?? '').toString(),
      role: (json['role'] ?? 'user').toString(),
      isActive: _coerceBool(json['is_active']) ?? true,
      username: _normalizeString(json['username']),
      profileImageUrl: _normalizeString(
        json['profile_image_url'] ?? json['profileImage'],
      ),
      bio: _normalizeString(json['bio']),
      gender: _normalizeString(json['gender']),
      dateOfBirth: _normalizeDate(json['date_of_birth']),
      timezone:
          _normalizeString(json['timezone']) ??
          _normalizeString(mergedInfo['timezone']),
      statusEmoji: _normalizeString(json['status_emoji']),
      statusMessage: _normalizeString(json['status_message']),
      statusExpiresAt: _coerceInt(json['status_expires_at']),
      info: mergedInfo,
    );
  }
}

String? _normalizeString(dynamic value) {
  if (value is! String) {
    return null;
  }
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

bool? _coerceBool(dynamic value) {
  if (value is bool) {
    return value;
  }
  if (value is num) {
    return value != 0;
  }
  if (value is String) {
    switch (value.trim().toLowerCase()) {
      case 'true':
      case '1':
      case 'yes':
        return true;
      case 'false':
      case '0':
      case 'no':
        return false;
    }
  }
  return null;
}

int? _coerceInt(dynamic value) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value);
  }
  return null;
}

String? _normalizeDate(dynamic value) {
  if (value == null) {
    return null;
  }
  if (value is DateTime) {
    return value.toIso8601String().split('T').first;
  }
  final raw = value.toString().trim();
  if (raw.isEmpty) {
    return null;
  }
  if (raw.contains('T')) {
    return raw.split('T').first;
  }
  return raw;
}

/// What one edit of the profile changes. A null field stays as the server has
/// it; an empty bio, gender or birth date is cleared.
@immutable
final class AccountProfileChange {
  const AccountProfileChange({
    this.name,
    this.profileImageUrl,
    this.bio,
    this.gender,
    this.dateOfBirth,
  });

  final String? name;
  final String? profileImageUrl;
  final String? bio;
  final String? gender;
  final String? dateOfBirth;

  bool get isEmpty =>
      (name ?? profileImageUrl ?? bio ?? gender ?? dateOfBirth) == null;

  /// What was typed in this of fields that [newer] doesn't change too. A photo is
  /// picked, not typed.
  AccountProfileChange typedWithout(AccountProfileChange newer) {
    String? kept(String? mine, String? theirs) => theirs == null ? mine : null;
    return AccountProfileChange(
      name: kept(name, newer.name),
      bio: kept(bio, newer.bio),
      gender: kept(gender, newer.gender),
      dateOfBirth: kept(dateOfBirth, newer.dateOfBirth),
    );
  }

  /// What was typed in this that [profile] has already.
  AccountProfileChange typedAsOn(AccountMetadata profile) {
    String? same(String? to, String? from) =>
        to != null && to.trim() == (from ?? '').trim() ? to : null;
    return AccountProfileChange(
      name: same(name, profile.name),
      bio: same(bio, profile.bio),
      gender: same(gender, profile.gender),
      dateOfBirth: same(dateOfBirth, profile.dateOfBirth),
    );
  }

  /// [newer] over this.
  AccountProfileChange then(AccountProfileChange newer) => AccountProfileChange(
    name: newer.name ?? name,
    profileImageUrl: newer.profileImageUrl ?? profileImageUrl,
    bio: newer.bio ?? bio,
    gender: newer.gender ?? gender,
    dateOfBirth: newer.dateOfBirth ?? dateOfBirth,
  );

  /// [profile] with this change made to it.
  AccountMetadata on(AccountMetadata profile) {
    String? changed(String? to, String? from) =>
        to == null ? from : _normalizeString(to);
    return AccountMetadata(
      id: profile.id,
      email: profile.email,
      name: name ?? profile.name,
      role: profile.role,
      isActive: profile.isActive,
      username: profile.username,
      profileImageUrl: changed(profileImageUrl, profile.profileImageUrl),
      bio: changed(bio, profile.bio),
      gender: changed(gender, profile.gender),
      dateOfBirth: changed(dateOfBirth, profile.dateOfBirth),
      timezone: profile.timezone,
      statusEmoji: profile.statusEmoji,
      statusMessage: profile.statusMessage,
      statusExpiresAt: profile.statusExpiresAt,
      info: profile.info,
    );
  }
}
