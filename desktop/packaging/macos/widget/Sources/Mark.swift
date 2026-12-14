// The brand mark: Material Symbols' "hub" (Apache-2.0), the glyph on the
// app icons. `pathData` is the `d` of the app's own
// desktop/crates/components/assets/brand/mark.svg (viewBox 0 -960 960 960),
// which the widget can't load; keep the two the same.

import SwiftUI

struct ConduitMark: View {
    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let scale = side / 960
            let transform = CGAffineTransform(
                translationX: (size.width - side) / 2, y: (size.height - side) / 2
            )
            .scaledBy(x: scale, y: scale)
            .translatedBy(x: 0, y: 960)
            context.fill(Path(Self.glyph).applying(transform), with: .foreground)
        }
        .accessibilityHidden(true)
    }

    static let pathData =
        "M240-40q-50 0-85-35t-35-85q0-50 35-85t85-35q14 0 26 3t23 8l57-71q-28-31-39-70t-5-78l-81-27q-17 25-43 40t-58 15q-50 0-85-35T0-580q0-50 35-85t85-35q50 0 85 35t35 85v8l81 28q20-36 53.5-61t75.5-32v-87q-39-11-64.5-42.5T360-840q0-50 35-85t85-35q50 0 85 35t35 85q0 42-26 73.5T510-724v87q42 7 75.5 32t53.5 61l81-28v-8q0-50 35-85t85-35q50 0 85 35t35 85q0 50-35 85t-85 35q-32 0-58.5-15T739-515l-81 27q6 39-5 77.5T614-340l57 70q11-5 23-7.5t26-2.5q50 0 85 35t35 85q0 50-35 85t-85 35q-50 0-85-35t-35-85q0-20 6.5-38.5T624-232l-57-71q-41 23-87.5 23T392-303l-56 71q11 15 17.5 33.5T360-160q0 50-35 85t-85 35Z"

    /// `pathData` as a path in viewBox units.
    static let glyph: CGPath = parse(pathData)

    /// The SVG path commands the glyph uses: M, L, V, Q, T and Z, absolute
    /// and relative.
    static func parse(_ data: String) -> CGPath {
        let path = CGMutablePath()
        let chars = Array(data.utf8)
        var i = 0
        var command: UInt8 = 0
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl: CGPoint?

        func skipSeparators() {
            while i < chars.count, chars[i] == 0x20 || chars[i] == 0x2C { i += 1 }
        }
        func number() -> CGFloat {
            skipSeparators()
            let from = i
            if i < chars.count, chars[i] == 0x2D || chars[i] == 0x2B { i += 1 }
            var dot = false
            while i < chars.count {
                let c = chars[i]
                if c >= 0x30 && c <= 0x39 {
                    i += 1
                } else if c == 0x2E && !dot {
                    dot = true
                    i += 1
                } else {
                    break
                }
            }
            return CGFloat(Double(String(decoding: chars[from..<i], as: UTF8.self)) ?? 0)
        }
        func point(relative: Bool) -> CGPoint {
            let x = number(), y = number()
            return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        }

        while true {
            skipSeparators()
            guard i < chars.count else { break }
            let c = chars[i]
            if (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) {
                command = c
                i += 1
            }
            let relative = command >= 0x61
            switch command | 0x20 {
            case 0x6D:  // m
                current = point(relative: relative)
                start = current
                path.move(to: current)
                command = relative ? 0x6C : 0x4C  // further pairs are lines
                lastControl = nil
            case 0x6C:  // l
                current = point(relative: relative)
                path.addLine(to: current)
                lastControl = nil
            case 0x76:  // v
                let y = number()
                current = CGPoint(x: current.x, y: relative ? current.y + y : y)
                path.addLine(to: current)
                lastControl = nil
            case 0x71:  // q
                let control = point(relative: relative)
                let end = point(relative: relative)
                path.addQuadCurve(to: end, control: control)
                current = end
                lastControl = control
            case 0x74:  // t
                let control = lastControl.map {
                    CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y)
                } ?? current
                let end = point(relative: relative)
                path.addQuadCurve(to: end, control: control)
                current = end
                lastControl = control
            case 0x7A:  // z
                path.closeSubpath()
                current = start
                lastControl = nil
            default:
                // A command the glyph doesn't use: stop rather than draw
                // something else.
                return path
            }
        }
        return path
    }
}
