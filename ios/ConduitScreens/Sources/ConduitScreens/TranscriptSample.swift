import Foundation

/// Invented text for measuring: the same answer on every run, about 32,000
/// characters of what the wire promises (CommonMark, GFM, `$` maths) as the
/// host sends it, prose dollars escaped. Nothing in it is real.
public enum TranscriptSample {
  public static let longAnswer: String = make(target: 32_000)

  static func make(target: Int) -> String {
    var random = Generator(seed: 20_261_209)
    let words = """
      harbor lantern meadow copper willow signal orbit pebble quartz river maple cinder \
      velvet comet thistle beacon prairie marble falcon ember glacier saffron tunnel \
      orchard canyon breeze parcel ledger compass atlas spindle kettle lattice meridian
      """.split(separator: " ").map(String.init)
    func sentence(_ count: Int) -> String {
      let picked = (0..<count).map { _ in words[random.next(words.count)] }
      let line = picked.joined(separator: " ")
      return line.prefix(1).uppercased() + line.dropFirst() + "."
    }
    var parts: [String] = []
    var length = 0
    var section = 0
    func add(_ text: String) {
      parts.append(text)
      length += text.utf16.count
    }
    while length < target {
      section += 1
      add("## Section \(section): the \(words[random.next(words.count)]) survey\n\n")
      add((0..<4).map { _ in sentence(8 + random.next(8)) }.joined(separator: " ") + "\n\n")
      add(
        "The kettle costs \\$\(10 + random.next(90)) and the orbit is $r = \\frac{GM}{v^2}$, "
          + "so **doubling** *v* quarters ~~the radius~~ it [\(section)](conduit-cite:\(section)) 🫖🌊.\n\n")
      add((1...4).map { _ in "- **\(words[random.next(words.count)])**: \(sentence(6))\n" }.joined())
      add("  - nested \(sentence(4))\n\n")
      if section % 2 == 0 {
        add(
          "```swift\nfunc survey\(section)(_ items: [String]) -> Int {\n"
            + "  items.reduce(0) { $0 + $1.count } * \(section)\n}\n```\n\n")
      }
      if section % 3 == 0 {
        add("| Item | Count | Note |\n|---|---:|---|\n")
        for _ in 0..<4 {
          add("| \(words[random.next(words.count)]) | \(random.next(999)) | \(sentence(3)) |\n")
        }
        add("\n")
      }
      if section % 4 == 0 {
        add("1. First \(sentence(5))\n2. Then \(sentence(5))\n\n- [x] done \(sentence(3))\n- [ ] open \(sentence(3))\n\n")
        add("$$\nT = 2\\pi\\sqrt{\\frac{r^3}{GM}}\n$$\n\n")
        add("> \(sentence(12))\n\nSee https://example.org/tides for more.\n\n")
      }
    }
    return parts.joined() + "End of the invented survey.\n"
  }

  /// A small deterministic generator (SplitMix64), so every run and every
  /// platform makes the same text.
  struct Generator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next(_ bound: Int) -> Int {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return Int((z ^ (z >> 31)) % UInt64(bound))
    }
  }
}
