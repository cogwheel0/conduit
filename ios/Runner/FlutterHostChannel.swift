// Only in a build with native screens: an App Store build holds no
// ConduitProtocol (docs/internals/phone-protocol-host.md).
#if CONDUIT_NATIVE_SCREENS
import ConduitProtocol
import Flutter

/// A channel of the in-app protocol host (`lib/platform/protocol_channel_host.dart`)
/// over Flutter, with the codec the Dart side uses for it.
///
/// Flutter calls a basic message channel's handlers and replies on the
/// platform thread, which is the main thread.
@MainActor
final class FlutterHostChannel<Message>: HostMessageChannel {
  private let channel: FlutterBasicMessageChannel
  private let encode: (Message) -> Any?
  private let decode: (Any?) -> Message?

  private init(
    name: String,
    messenger: FlutterBinaryMessenger,
    codec: FlutterMessageCodec & NSObjectProtocol,
    encode: @escaping (Message) -> Any?,
    decode: @escaping (Any?) -> Message?
  ) {
    channel = FlutterBasicMessageChannel(name: name, binaryMessenger: messenger, codec: codec)
    self.encode = encode
    self.decode = decode
  }

  func send(_ message: Message, reply: @escaping @MainActor (Message?) -> Void) {
    let decode = decode
    channel.sendMessage(encode(message)) { answer in
      MainActor.assumeIsolated { reply(decode(answer)) }
    }
  }

  func setMessageHandler(
    _ handler: (@MainActor (Message?, @escaping @MainActor (Message?) -> Void) -> Void)?
  ) {
    guard let handler else {
      channel.setMessageHandler(nil)
      return
    }
    let encode = encode
    let decode = decode
    channel.setMessageHandler { message, callback in
      MainActor.assumeIsolated {
        handler(decode(message)) { answer in callback(answer.flatMap(encode)) }
      }
    }
  }
}

extension FlutterHostChannel where Message == JSONValue {
  /// `conduit/protocol/control`: maps, on the standard codec.
  static func control(_ messenger: FlutterBinaryMessenger) -> FlutterHostChannel<JSONValue> {
    FlutterHostChannel(
      name: "conduit/protocol/control",
      messenger: messenger,
      codec: FlutterStandardMessageCodec.sharedInstance(),
      encode: { $0.standardCodecValue },
      decode: { JSONValue(standardCodecValue: $0) }
    )
  }
}

extension FlutterHostChannel where Message == String {
  /// `conduit/protocol/rpc`: `<session>\n<message>`, as strings.
  static func rpc(_ messenger: FlutterBinaryMessenger) -> FlutterHostChannel<String> {
    FlutterHostChannel(
      name: "conduit/protocol/rpc",
      messenger: messenger,
      codec: FlutterStringCodec.sharedInstance(),
      encode: { $0 },
      decode: { $0 as? String }
    )
  }
}

extension FlutterHostChannel where Message == Data {
  /// `conduit/protocol/bytes`: byte frames, on the binary codec.
  static func bytes(_ messenger: FlutterBinaryMessenger) -> FlutterHostChannel<Data> {
    FlutterHostChannel(
      name: "conduit/protocol/bytes",
      messenger: messenger,
      codec: FlutterBinaryCodec.sharedInstance(),
      encode: { $0 },
      decode: { $0 as? Data }
    )
  }
}

extension JSONValue {
  /// What the standard codec carries: nil, NSNumber, String, arrays and maps.
  fileprivate var standardCodecValue: Any {
    switch self {
    case .null: return NSNull()
    case .bool(let value): return NSNumber(value: value)
    case .int(let value): return NSNumber(value: value)
    case .double(let value): return NSNumber(value: value)
    case .string(let value): return value
    case .array(let values): return values.map(\.standardCodecValue)
    case .object(let values): return values.mapValues(\.standardCodecValue)
    }
  }

  /// A value the standard codec decoded, or nil for none or one JSON cannot
  /// hold.
  fileprivate init?(standardCodecValue value: Any?) {
    switch value {
    case nil, is NSNull:
      return nil
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        self = .bool(number.boolValue)
      } else if CFNumberIsFloatType(number) {
        self = .double(number.doubleValue)
      } else {
        self = .int(number.int64Value)
      }
    case let string as String:
      self = .string(string)
    case let array as [Any]:
      self = .array(array.map { JSONValue(standardCodecValue: $0) ?? .null })
    case let map as [AnyHashable: Any]:
      var object: [String: JSONValue] = [:]
      for (key, value) in map {
        guard let key = key.base as? String else { continue }
        object[key] = JSONValue(standardCodecValue: value) ?? .null
      }
      self = .object(object)
    default:
      return nil
    }
  }
}
#endif
