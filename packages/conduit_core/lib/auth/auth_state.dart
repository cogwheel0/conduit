import 'package:meta/meta.dart';

import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/models/user.dart';

/// Comprehensive auth state representation
@immutable
class AuthState {
  const AuthState({
    required this.status,
    this.token,
    this.account,
    this.user,
    this.error,
    this.isLoading = false,
  });

  final AuthStatus status;
  final String? token;

  /// The id of the account [token] is the session of. A client takes the token
  /// only when it was made for that account ([ApiAuthTokenMirror.tokenFor]).
  final String? account;
  final User? user;
  final String? error;
  final bool isLoading;

  bool get isAuthenticated =>
      status == AuthStatus.authenticated && token != null;
  bool get hasValidToken => token != null && token!.isNotEmpty;
  bool get needsLogin =>
      status == AuthStatus.unauthenticated || status == AuthStatus.tokenExpired;

  AuthState copyWith({
    AuthStatus? status,
    String? token,
    String? account,
    User? user,
    String? error,
    bool? isLoading,
    bool clearToken = false,
    bool clearUser = false,
    bool clearError = false,
  }) {
    return AuthState(
      status: status ?? this.status,
      token: clearToken ? null : (token ?? this.token),
      account: clearToken
          ? null
          : token == null
          ? this.account
          : account,
      user: clearUser ? null : (user ?? this.user),
      error: clearError ? null : (error ?? this.error),
      isLoading: isLoading ?? this.isLoading,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is AuthState &&
        other.status == status &&
        other.token == token &&
        other.account == account &&
        other.user == user &&
        other.error == error &&
        other.isLoading == isLoading;
  }

  @override
  int get hashCode => Object.hash(status, token, account, user, error, isLoading);

  @override
  String toString() =>
      'AuthState(status: $status, hasToken: ${token != null}, hasUser: ${user != null}, error: $error, isLoading: $isLoading)';
}

enum AuthStatus {
  initial,
  loading,
  authenticated,
  unauthenticated,
  tokenExpired,
  error,
  credentialError, // Invalid credentials - need re-login
}

/// [next], keeping [current]'s token when [next]'s was issued before it for
/// the same session ([openWebUiTokenReplaces]): every publication of the
/// auth state goes through this, so a token read before a renewal and
/// published after it never undoes the renewal, whoever publishes it.
AuthState withoutEarlierSessionToken({
  required AuthState current,
  required AuthState next,
}) => openWebUiTokenReplaces(current.token, next.token)
    ? next
    : next.copyWith(token: current.token, account: current.account);
