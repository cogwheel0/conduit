import 'package:freezed_annotation/freezed_annotation.dart';

import 'redacted.dart';

part 'tailscale.freezed.dart';
part 'tailscale.g.dart';

/// A machine visible on the user's tailnet.
@freezed
abstract class TailscalePeerDto with _$TailscalePeerDto {
  const factory TailscalePeerDto({
    required String id,
    @Default('') String hostName,
    @Default('') String dnsName,
    @Default(<String>[]) List<String> tailscaleIps,
    @Default('') String os,
    @Default(false) bool online,
    @Default(false) bool active,
    @Default(<String>[]) List<String> tags,

    /// Pre-filled server address (`https://<MagicDNS-FQDN>`, falling back to
    /// `http://<Tailscale-IP>`), or null when the peer has neither.
    String? preferredServerUrl,
  }) = _TailscalePeerDto;

  factory TailscalePeerDto.fromJson(Map<String, dynamic> json) =>
      _$TailscalePeerDtoFromJson(json);
}

/// Persisted (non-secret) settings for Conduit's inbuilt Tailscale node.
@freezed
abstract class TailscaleConfigDto with _$TailscaleConfigDto {
  const factory TailscaleConfigDto({
    @Default(false) bool enabled,
    @Default('') String controlUrl,
    @Default('') String hostname,
    @Default(false) bool hasAuthKey,

    /// Whether a node's keys are saved (as after a browser sign-in), so
    /// signing out can remove them while Tailscale is off.
    @Default(false) bool hasSavedNode,
  }) = _TailscaleConfigDto;

  factory TailscaleConfigDto.fromJson(Map<String, dynamic> json) =>
      _$TailscaleConfigDtoFromJson(json);
}

/// Live runtime status of Conduit's embedded Tailscale (`tsnet`) node.
@freezed
abstract class TailscaleStatusDto with _$TailscaleStatusDto {
  const factory TailscaleStatusDto({
    /// `disabled`, `starting`, `needs_login`, `connecting`, `connected`,
    /// `stopping`, `error`, or `unavailable`.
    @Default('disabled') String state,
    @Default('Stopped') String backendState,
    String? selfIp,
    @Default(<String>[]) List<String> selfIps,
    String? selfDnsName,
    String? selfHostName,
    String? tailnetName,
    String? magicDnsSuffix,
    String? authUrl,
    @Default(<TailscalePeerDto>[]) List<TailscalePeerDto> peers,
    String? errorMessage,
    @Default(true) bool nativeAvailable,
  }) = _TailscaleStatusDto;

  factory TailscaleStatusDto.fromJson(Map<String, dynamic> json) =>
      _$TailscaleStatusDtoFromJson(json);
}

/// Reply to `tailscale.*` methods and payload for `tailscale.changed`.
@freezed
abstract class TailscaleSnapshotDto with _$TailscaleSnapshotDto {
  const factory TailscaleSnapshotDto({
    required TailscaleConfigDto config,
    required TailscaleStatusDto status,
  }) = _TailscaleSnapshotDto;

  factory TailscaleSnapshotDto.fromJson(Map<String, dynamic> json) =>
      _$TailscaleSnapshotDtoFromJson(json);
}

/// Params for `tailscale.configure`. Null fields leave existing values alone.
@freezed
@redactedOutsideDart
abstract class TailscaleConfigPatchDto with _$TailscaleConfigPatchDto {
  const TailscaleConfigPatchDto._();

  const factory TailscaleConfigPatchDto({
    bool? enabled,
    String? controlUrl,
    String? hostname,
    String? authKey,
    @Default(false) bool clearAuthKey,
  }) = _TailscaleConfigPatchDto;

  factory TailscaleConfigPatchDto.fromJson(Map<String, dynamic> json) =>
      _$TailscaleConfigPatchDtoFromJson(json);

  @override
  String toString() => 'TailscaleConfigPatchDto';
}

/// Params for `tailscale.webviewProxy`.
///
/// [routing] (`auto`, `always` or `never`) is the routing of the server
/// [targetUrl] belongs to when it is not saved yet, as while it is being
/// added: the rule counts it as a saved server with that routing.
@freezed
abstract class TailscaleWebViewProxyRequest
    with _$TailscaleWebViewProxyRequest {
  const factory TailscaleWebViewProxyRequest({
    String? targetUrl,
    String? routing,
  }) = _TailscaleWebViewProxyRequest;

  factory TailscaleWebViewProxyRequest.fromJson(Map<String, dynamic> json) =>
      _$TailscaleWebViewProxyRequestFromJson(json);
}

/// Loopback HTTP CONNECT proxy settings for an in-app WebView (such as
/// Desktop's macOS 14+ WKWebView SSO window). Redacted outside Dart so
/// per-launch loopback credentials never appear in logs or diagnostics.
@freezed
@redactedOutsideDart
abstract class TailscaleWebViewProxyDto with _$TailscaleWebViewProxyDto {
  const TailscaleWebViewProxyDto._();

  const factory TailscaleWebViewProxyDto({
    @Default(false) bool enabled,
    @Default('127.0.0.1') String host,
    @Default(0) int port,
    @Default('') String username,
    @Default('') String password,
    @Default(<String>[]) List<String> matchDomains,
    @Default(<String>[]) List<String> excludedDomains,

    /// Runs in every frame before the page's own scripts: it keeps a page of
    /// a server set to Always off WebRTC, which the proxy doesn't carry.
    /// Empty when no server is.
    @Default('') String pageScript,

    /// The request's page is not shown because a list of saved servers could not
    /// be read, and for nothing else: the window says so.
    @Default(false) bool serversUnread,
  }) = _TailscaleWebViewProxyDto;

  factory TailscaleWebViewProxyDto.fromJson(Map<String, dynamic> json) =>
      _$TailscaleWebViewProxyDtoFromJson(json);

  @override
  String toString() => 'TailscaleWebViewProxyDto';
}
