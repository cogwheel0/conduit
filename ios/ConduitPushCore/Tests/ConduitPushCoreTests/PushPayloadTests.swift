import XCTest

@testable import ConduitPushCore

final class PushPayloadTests: XCTestCase {
  func testParsesEveryCP1Case() throws {
    for vector in try TestVectors.cp1().cases {
      let plaintext = try b64u(vector.plaintext)
      let payload = try PushPayload.parse(plaintext)

      XCTAssertEqual(payload.json, String(decoding: plaintext, as: UTF8.self), vector.name)
      XCTAssertEqual(payload.appDedupKey(scope: vector.scope), vector.app_dedup_key, vector.name)
      XCTAssertEqual(payload.replyTime, vector.reply_time, vector.name)
    }
  }

  func testParsesAnOpenWebUIReply() throws {
    let payload = try PushPayload.parse(b64u(TestVectors.cp1Case("owui_reply").plaintext))

    XCTAssertEqual(payload.kind, .reply)
    XCTAssertEqual(payload.source, "owui")
    XCTAssertEqual(payload.ids, ["chat": "4f1c2a7e", "msg": "b9d0e3f1"])
    XCTAssertEqual(payload.title, "Trip ideas")
    XCTAssertEqual(payload.body, "Here are three routes along the coast:")
    XCTAssertEqual(payload.timestamp, 1_760_000_000)
    XCTAssertEqual(payload.dedupKey, "chat:4f1c2a7e:b9d0e3f1")
    XCTAssertEqual(payload.group, "chat:4f1c2a7e")
    XCTAssertNil(payload.author)
    XCTAssertNil(payload.nonce)
  }

  func testParsesAChannelMessageWithUnicode() throws {
    let payload = try PushPayload.parse(b64u(TestVectors.cp1Case("owui_channel_unicode").plaintext))

    XCTAssertEqual(payload.kind, .channel)
    XCTAssertEqual(payload.title, "#général")
    XCTAssertEqual(payload.author, "Zoë 🦊")
    XCTAssertEqual(payload.body, "Réunion à 15 h 🗓️ — 会议改到下午三点")
  }

  func testParsesATestPush() throws {
    let payload = try PushPayload.parse(b64u(TestVectors.cp1Case("test").plaintext))

    XCTAssertEqual(payload.kind, .test)
    XCTAssertEqual(payload.nonce, "Nn3wq0Xk")
    XCTAssertEqual(payload.dedupKey, "test:Nn3wq0Xk")
    XCTAssertNil(payload.group)
    XCTAssertEqual(payload.ids, [:])
  }

  func testOnlyWhatIsReadHasAReplyTime() throws {
    func replyTime(_ kind: PushPayload.Kind, _ ts: String) throws -> Int? {
      let json = #"{"v":1,"k":"\#(kind.rawValue)","dk":"x"\#(ts)}"#
      return try PushPayload.parse(Data(json.utf8)).replyTime
    }
    for kind in PushPayload.Kind.allCases {
      let isRead = [.reply, .replyFailed, .channel].contains(kind)
      XCTAssertEqual(try replyTime(kind, #","ts":1760000000"#), isRead ? 1_760_000_000 : nil)
    }
    XCTAssertNil(try replyTime(.reply, ""))
    XCTAssertNil(try replyTime(.reply, #","ts":0"#))
  }

  func testParsesEveryKind() throws {
    for kind in PushPayload.Kind.allCases {
      let json = #"{"v":1,"k":"\#(kind.rawValue)","dk":"x"}"#
      XCTAssertEqual(try PushPayload.parse(Data(json.utf8)).kind, kind)
    }
  }

  func testRejectsEveryPayloadRejectVector() throws {
    let expected: [String: PushPayloadError] = [
      "version_2": .unsupportedVersion,
      "unknown_kind": .unknownKind,
      "missing_dk": .missingDedupKey,
      "not_an_object": .notAnObject,
      "not_json": .notJSON,
    ]
    let vectors = try TestVectors.cp1().payload_reject
    XCTAssertEqual(Set(vectors.map(\.name)), Set(expected.keys), "update the expected errors")

    for vector in vectors {
      XCTAssertThrowsError(try PushPayload.parse(Data(vector.plaintext.utf8)), vector.name) { error in
        XCTAssertEqual(error as? PushPayloadError, expected[vector.name], vector.name)
      }
    }
  }

  func testRejectsOtherMalformedFields() {
    let cases: [String: PushPayloadError] = [
      #"{"k":"reply","dk":"x"}"#: .unsupportedVersion,
      #"{"v":true,"k":"reply","dk":"x"}"#: .unsupportedVersion,
      #"{"v":"1","k":"reply","dk":"x"}"#: .unsupportedVersion,
      #"{"v":1.5,"k":"reply","dk":"x"}"#: .unsupportedVersion,
      #"{"v":1,"dk":"x"}"#: .unknownKind,
      #"{"v":1,"k":"reply","dk":""}"#: .missingDedupKey,
      #"{"v":1,"k":"reply","dk":7}"#: .missingDedupKey,
      #""reply""#: .notAnObject,
      "": .notJSON,
    ]
    for (json, error) in cases {
      XCTAssertThrowsError(try PushPayload.parse(Data(json.utf8)), json) {
        XCTAssertEqual($0 as? PushPayloadError, error, json)
      }
    }
    XCTAssertThrowsError(try PushPayload.parse(Data([0xFF, 0xFE]))) {
      XCTAssertEqual($0 as? PushPayloadError, .notJSON)
    }
  }

  func testIgnoresUnknownKeysAndBadOptionalFields() throws {
    let json = #"{"v":1,"k":"cron","dk":"cron:j:r","future":{"x":1},"t":5,"ids":{"job":"j","run":7},"g":""}"#
    let payload = try PushPayload.parse(Data(json.utf8))

    XCTAssertEqual(payload.title, "")
    XCTAssertEqual(payload.body, "")
    XCTAssertEqual(payload.ids, ["job": "j"])
    XCTAssertNil(payload.group)
    XCTAssertNil(payload.timestamp)
  }

  func testReadsTheRelayEnvelope() throws {
    let vector = try TestVectors.cp1Case("test")
    let userInfo: [AnyHashable: Any] = [
      "aps": ["mutable-content": 1],
      "cp": ["v": 1, "s": vector.sid, "d": vector.body],
    ]

    let envelope = try XCTUnwrap(PushEnvelope(userInfo: userInfo))

    XCTAssertEqual(envelope.sid, vector.sid)
    XCTAssertEqual(envelope.body, try b64u(vector.body))
    XCTAssertEqual(PushEnvelope.sid(in: userInfo), vector.sid)
  }

  func testRefusesMalformedEnvelopes() {
    let bad: [[AnyHashable: Any]] = [
      [:],
      ["cp": "x"],
      ["cp": ["v": 2, "s": "sid", "d": "AAAA"]],
      ["cp": ["v": 1, "s": "", "d": "AAAA"]],
      ["cp": ["v": 1, "d": "AAAA"]],
      ["cp": ["v": 1, "s": "sid", "d": "not base64!"]],
    ]
    for userInfo in bad {
      XCTAssertNil(PushEnvelope(userInfo: userInfo), "\(userInfo)")
    }
    // Only a different version is unsupported rather than malformed.
    XCTAssertEqual(bad.filter(PushEnvelope.hasOtherVersion).count, 1)
    XCTAssertTrue(PushEnvelope.hasOtherVersion(["cp": ["v": 2]]))
  }

  func testATapOpensOnlyWithTheExtensionsSignature() throws {
    let key = try PushTapKey.load(storage: MemorySecretStorage())
    let tap = PushTap(scope: "owui:acct-1", payloadJSON: #"{"v":1}"#)
    let signed = tap.userInfoValue(signedWith: key)

    XCTAssertEqual(PushTap(userInfo: [PushUserInfoKey.tap: signed], key: key), tap)

    // Unsigned, as a push the extension never saw could carry it.
    var unsigned = signed
    unsigned.removeValue(forKey: "sig")
    XCTAssertNil(PushTap(userInfo: [PushUserInfoKey.tap: unsigned], key: key))
    // Signed by another install.
    let other = try PushTapKey.load(storage: MemorySecretStorage())
    XCTAssertNil(PushTap(userInfo: [PushUserInfoKey.tap: tap.userInfoValue(signedWith: other)], key: key))
    // Another scope or payload under the same signature.
    for (field, value) in [("scope", "owui:acct-2"), ("payload", #"{"v":2}"#), ("sig", "AAAA")] {
      var changed = signed
      changed[field] = value
      XCTAssertNil(PushTap(userInfo: [PushUserInfoKey.tap: changed], key: key), field)
    }
    // The scope and payload can't trade bytes.
    let shifted = PushTap(scope: "owui:acct-1{", payloadJSON: #""v":1}"#)
    var swapped = shifted.userInfoValue(signedWith: key)
    swapped["sig"] = signed["sig"]
    XCTAssertNil(PushTap(userInfo: [PushUserInfoKey.tap: swapped], key: key))

    XCTAssertNil(PushTap(userInfo: [:], key: key))
    XCTAssertNil(PushTap(userInfo: [PushUserInfoKey.tap: ["scope": "x"]], key: key))
  }

  private func delivery() throws -> PushDelivery {
    let payload = try PushPayload.parse(Data(#"{"v":1,"k":"reply","dk":"chat:c:m"}"#.utf8))
    return PushDelivery(
      sid: "sid-1", scope: "owui:acct-1", payload: payload,
      presentation: PushPresentation.make(payload: payload, scope: "owui:acct-1", config: .default),
      replacesLocalNotificationId: nil)
  }

  func testADecryptedNotificationCarriesItsScopeAndASignedTap() throws {
    let key = try PushTapKey.load(storage: MemorySecretStorage())
    // Whatever the push itself carried under Conduit's keys is replaced.
    let original: [AnyHashable: Any] = [
      "aps": ["mutable-content": 1],
      PushUserInfoKey.envelope: ["v": 1, "s": "sid-1", "d": "ciphertext"],
      PushUserInfoKey.tap: ["scope": "owui:evil", "payload": "{}", "sig": "AAAA"],
      PushUserInfoKey.scope: "owui:evil",
      PushUserInfoKey.repeated: true,
    ]

    let userInfo = PushNotificationUserInfo.decrypted(
      original, delivery: try delivery(), tapKey: key, repeated: false)

    XCTAssertNotNil(userInfo["aps"])
    XCTAssertEqual(userInfo[PushUserInfoKey.envelope] as? [String: AnyHashable], ["v": 1, "s": "sid-1"])
    XCTAssertEqual(userInfo[PushUserInfoKey.scope] as? String, "owui:acct-1")
    XCTAssertNil(userInfo[PushUserInfoKey.repeated])
    XCTAssertEqual(
      PushTap(userInfo: userInfo, key: key),
      PushTap(scope: "owui:acct-1", payloadJSON: #"{"v":1,"k":"reply","dk":"chat:c:m"}"#))

    let again = PushNotificationUserInfo.decrypted(
      original, delivery: try delivery(), tapKey: key, repeated: true)
    XCTAssertEqual(again[PushUserInfoKey.repeated] as? Bool, true)
    XCTAssertNotNil(PushTap(userInfo: again, key: key))

    // Without the key there is no tap to open.
    let keyless = PushNotificationUserInfo.decrypted(
      original, delivery: try delivery(), tapKey: nil, repeated: false)
    XCTAssertNil(keyless[PushUserInfoKey.tap])
    XCTAssertEqual(keyless[PushUserInfoKey.scope] as? String, "owui:acct-1")
  }

  func testAGenericNotificationKeepsOnlyItsScope() {
    let original: [AnyHashable: Any] = [
      "aps": ["mutable-content": 1],
      PushUserInfoKey.tap: ["scope": "owui:evil", "payload": "{}", "sig": "AAAA"],
      PushUserInfoKey.scope: "owui:evil",
      PushUserInfoKey.repeated: true,
    ]

    let known = PushNotificationUserInfo.generic(original, scope: "hermes:conn")
    XCTAssertEqual(known[PushUserInfoKey.scope] as? String, "hermes:conn")
    XCTAssertNil(known[PushUserInfoKey.tap])
    XCTAssertNil(known[PushUserInfoKey.repeated])
    XCTAssertNotNil(known["aps"])

    XCTAssertNil(PushNotificationUserInfo.generic(original, scope: nil)[PushUserInfoKey.scope])
  }

  /// A finished or failed Hermes reply takes the chat's waiting notifications
  /// away: pushes and the app's own, of that connection and session only.
  func testAReplyEndsItsSessionsWaitingNotifications() throws {
    func payload(_ kind: String, _ key: String, source: String = "hermes") throws -> PushPayload {
      let json = #"{"v":1,"k":"\#(kind)","src":"\#(source)","dk":"\#(key)","g":"hermes:s1"}"#
      return try PushPayload.parse(Data(json.utf8))
    }
    func pushed(_ payload: PushPayload) -> [AnyHashable: Any] {
      ["conduit_tap": ["scope": "hermes:c1", "payload": payload.json, "sig": "x"]]
    }
    let waiting = pushed(try payload("waiting", "hermes:s1:waiting:r1"))
    let own: [AnyHashable: Any] = ["payload": #"{"v":2,"kind":"chat_waiting","sourceId":"s1"}"#]
    let shown: [(id: String, thread: String, userInfo: [AnyHashable: Any])] = [
      ("waiting", "hermes:c1|hermes:s1", waiting),
      ("own", "hermes:c1|hermes:s1", own),
      ("another session", "hermes:c1|hermes:s2", waiting),
      ("another connection", "hermes:c2|hermes:s1", waiting),
      ("earlier reply", "hermes:c1|hermes:s1", pushed(try payload("reply", "hermes:s1:t0"))),
      ("generic", "hermes:c1|hermes:s1", [:]),
    ]
    for (kind, source, gone) in [
      ("reply", "hermes", ["waiting", "own"]), ("reply_failed", "hermes", ["waiting", "own"]),
      ("waiting", "hermes", []), ("cron", "hermes", []), ("reply", "owui", []),
    ] {
      let answered = try payload(kind, "hermes:s1:t1", source: source)
      XCTAssertEqual(answered.endedWaiting(among: shown, scope: "hermes:c1"), gone, "\(kind) \(source)")
    }

    // A reply's push that comes late: asked since is a question of the next turn.
    func asked(_ time: String) throws -> [AnyHashable: Any] {
      let json = #"{"v":1,"k":"waiting","src":"hermes","dk":"w","g":"hermes:s1"\#(time)}"#
      return pushed(try PushPayload.parse(Data(json.utf8)))
    }
    let times = try [
      ("before", asked(#","ts":100"#)), ("since", asked(#","ts":300"#)), ("no time", asked("")), ("own", own),
    ].map { (id: $0.0, thread: "hermes:c1|hermes:s1", userInfo: $0.1) }
    for (time, gone) in [
      (#","ts":200"#, ["before", "no time", "own"]), ("", ["before", "since", "no time", "own"]),
    ] {
      let json = #"{"v":1,"k":"reply","src":"hermes","dk":"hermes:s1:t1","g":"hermes:s1"\#(time)}"#
      let reply = try PushPayload.parse(Data(json.utf8))
      XCTAssertEqual(reply.endedWaiting(among: times, scope: "hermes:c1"), gone, time)
    }
  }
}
