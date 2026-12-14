import 'package:freezed_annotation/freezed_annotation.dart';

import '../features/tailscale/models/tailscale_models.dart';
import 'backend_config.dart';
import 'browser_sign_in_config.dart';

part 'server_config.freezed.dart';
part 'server_config.g.dart';

/// Container for passing server and backend config during authentication flow.
@immutable
class AuthFlowConfig {
  const AuthFlowConfig({
    required this.serverConfig,
    this.backendConfig,
    this.browserSignIn,
  });

  /// The server configuration (URL, headers, etc.).
  final ServerConfig serverConfig;

  /// The backend configuration (auth methods, features, etc.).
  /// May be null if not yet fetched.
  final BackendConfig? backendConfig;

  /// Browser sign-in settings chosen while adding the server, saved on it by
  /// its first sign-in. Null to keep whatever the server has.
  final BrowserSignInConfig? browserSignIn;
}

@freezed
sealed class ServerConfig with _$ServerConfig {
  const factory ServerConfig({
    required String id,
    required String name,
    required String url,
    String? apiKey,
    @Default({}) Map<String, String> customHeaders,
    DateTime? lastConnected,
    @Default(false) bool isActive,

    /// Whether to trust self-signed TLS certificates for this server.
    @Default(false) bool allowSelfSignedCertificates,

    /// PEM-encoded client certificate chain used for mTLS authentication.
    String? mtlsCertificateChainPem,

    /// Display label for the selected mTLS certificate file.
    String? mtlsCertificateLabel,

    /// PEM-encoded private key paired with [mtlsCertificateChainPem].
    String? mtlsPrivateKeyPem,

    /// Display label for the selected mTLS private key file.
    String? mtlsPrivateKeyLabel,

    /// Optional passphrase for the selected mTLS private key.
    String? mtlsPrivateKeyPassword,

    /// Per-server routing override for Conduit's inbuilt Tailscale.
    @Default(ServerTailscaleRouting.auto)
    ServerTailscaleRouting tailscaleRouting,
  }) = _ServerConfig;

  factory ServerConfig.fromJson(Map<String, dynamic> json) =>
      _$ServerConfigFromJson(json);
}

extension ServerConfigTls on ServerConfig {
  /// Whether both client certificate inputs are present for mTLS.
  bool get hasMutualTlsCredentials {
    final certificate = mtlsCertificateChainPem?.trim();
    final privateKey = mtlsPrivateKeyPem?.trim();
    return certificate != null &&
        certificate.isNotEmpty &&
        privateKey != null &&
        privateKey.isNotEmpty;
  }

  /// Whether this server overrides the global inbuilt Tailscale routing rule.
  bool get hasTailscaleRoutingOverride =>
      tailscaleRouting != ServerTailscaleRouting.auto;

  /// Whether the configuration requires a custom `dart:io` TLS/transport client.
  bool get needsCustomTlsClient =>
      allowSelfSignedCertificates ||
      hasMutualTlsCredentials ||
      hasTailscaleRoutingOverride;

  /// Whether [other] reaches its server the same way: everything but the
  /// name and the bookkeeping of which account is active and when it last
  /// connected. A client built for one serves the other.
  bool sameConnectionAs(ServerConfig other) =>
      _connectionOnly(this) == _connectionOnly(other);
}

ServerConfig _connectionOnly(ServerConfig config) =>
    config.copyWith(name: '', isActive: false, lastConnected: null);
