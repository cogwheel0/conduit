import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The phone's networks for the inbuilt Tailscale node, as
/// `TailscaleNetworksPlugin.kt` writes them. Null off Android, where the node
/// reads them itself.
Stream<String>? androidTailscaleNetworks() =>
    defaultTargetPlatform == TargetPlatform.android
    ? const EventChannel('app.cogwheel.conduit/tailscale_networks')
          .receiveBroadcastStream()
          .cast<String>()
    : null;
