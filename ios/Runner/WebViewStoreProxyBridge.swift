// FLUTTER HOST ONLY. Carries the rule flutter_inappwebview sets on the
// default web view store, so it is not a `ConduitBridge`. The Flutter app
// delegate attaches it directly.

import Flutter
import ObjectiveC
import WebKit

/// Keeps every web view store of its own on the Tailscale rule the default
/// store holds (`tailscale_webview_proxy.dart`). The plugin sets that rule on
/// the default store, and on a `nonPersistent()` store made for the call and
/// used by no web view: each incognito embed, and the native embed sheet,
/// makes its own store, which would load with no rule and reach a server set
/// to Always on the ordinary network. A store of its own takes the rule when
/// it is made, before its first load, and again whenever the rule changes.
final class WebViewStoreProxyBridge {
  static let shared = WebViewStoreProxyBridge()

  private static let channelName = "app.cogwheel.conduit/webview_store_proxy"
  private let stores = NSHashTable<WKWebsiteDataStore>.weakObjects()
  private var channel: FlutterMethodChannel?

  private init() {}

  func configure(messenger: FlutterBinaryMessenger) {
    guard #available(iOS 17.0, *) else { return }
    if channel == nil { Self.followFromCreation() }
    let channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "follow" else { return result(FlutterMethodNotImplemented) }
      self?.follow()
      result(true)
    }
    self.channel = channel
  }

  @available(iOS 17.0, *)
  private func follow() {
    let rule = WKWebsiteDataStore.default().proxyConfigurations
    for store in stores.allObjects { store.proxyConfigurations = rule }
  }

  @available(iOS 17.0, *)
  private func adopt(_ store: WKWebsiteDataStore) {
    store.proxyConfigurations = WKWebsiteDataStore.default().proxyConfigurations
    stores.add(store)
  }

  /// `+[WKWebsiteDataStore nonPersistentDataStore]` hands each store it makes
  /// to `adopt` first. WebKit has no other moment a store is made, and the
  /// plugin gives no way to the store of a web view it made.
  @available(iOS 17.0, *)
  private static func followFromCreation() {
    let selector = #selector(WKWebsiteDataStore.nonPersistent)
    guard let method = class_getClassMethod(WKWebsiteDataStore.self, selector) else { return }
    typealias Make = @convention(c) (AnyClass, Selector) -> WKWebsiteDataStore
    let make = unsafeBitCast(method_getImplementation(method), to: Make.self)
    let made: @convention(block) (AnyClass) -> WKWebsiteDataStore = { type in
      let store = make(type, selector)
      WebViewStoreProxyBridge.shared.adopt(store)
      return store
    }
    method_setImplementation(method, imp_implementationWithBlock(made))
  }
}
