import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';

/// [address] with an international host name in its network form
/// (`https://bücher.example` as `https://xn--bcher-kva.example`).
///
/// A server's address goes through here where it is typed and where a saved
/// one is read. `Uri` writes such a name with percent-escapes, which no name
/// lookup finds, while a web view asks for the network form.
///
/// Any other address comes back as it is, byte for byte: only letters
/// outside ASCII are rewritten. Nothing else of IDNA is applied
/// ([tailscaleHostKey]), so full-width letters or an ideographic full stop
/// make a name of their own, never the plain one.
String networkAddress(String address) {
  final uri = Uri.tryParse(address.trim());
  if (uri == null) return address;
  final host = uri.host;
  // An escaped ASCII character (an IPv6 zone's `%25` too) is no letter.
  if (!host.contains('%') || host.contains(_escapedAscii)) return address;
  // The key drops final dots, which can name another virtual host.
  final dots = _finalDots.stringMatch(host)!;
  return uri.replace(host: '${tailscaleHostKey(host)}$dots').toString();
}

final RegExp _escapedAscii = RegExp('%[0-7]');
final RegExp _finalDots = RegExp(r'\.*$');
