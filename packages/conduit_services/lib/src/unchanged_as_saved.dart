import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

/// [form] with what it holds as the window was [filled] taken from [saved]
/// instead: the user did not change it, but another window may have since.
/// Before anything is asked of the server, as the address may be set to
/// Always now. Only for an address that stays on the saved origin: what was
/// set elsewhere was meant for that one.
ServerAddressForm unchangedAsSaved(
  ServerAddressForm form,
  ServerAddressForm filled,
  OpenWebUiEndpoint saved,
) {
  Set<String> names(Iterable<String> all) => {
    for (final name in all) name.trim().toLowerCase(),
  };
  final before = names(filled.headers.map((h) => h.name));
  final now = names(form.headers.map((h) => h.name));
  final stored = names(saved.customHeaders.keys);
  return form.copyWith(
    url: _kept(form.url, filled.url, saved.url),
    label: _kept(form.label, filled.label, saved.label ?? ''),
    allowSelfSignedCertificates: _kept(
      form.allowSelfSignedCertificates,
      filled.allowSelfSignedCertificates,
      saved.allowSelfSignedCertificates,
    ),
    tailscaleRouting: _kept(
      form.tailscaleRouting,
      filled.tailscaleRouting,
      saved.tailscaleRouting.storageValue,
    ),
    headers: [
      // Without one removed elsewhere, and with those added there.
      for (final header in form.headers)
        if (header.value != null ||
            !before.contains(header.name.trim().toLowerCase()) ||
            stored.contains(header.name.trim().toLowerCase()))
          header,
      for (final name in saved.customHeaders.keys)
        if (!before.contains(name.toLowerCase()) &&
            !now.contains(name.toLowerCase()))
          ServerAddressHeader(name: name),
    ],
  );
}

T _kept<T>(T now, T before, T stored) => now == before ? stored : now;
