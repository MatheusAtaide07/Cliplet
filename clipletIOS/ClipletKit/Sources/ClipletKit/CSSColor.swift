import Foundation

/// The subset of CSS color syntax that Linux's `csscolorparser` accepts and people actually copy:
/// hex (`#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`), `rgb()`/`rgba()`, `hsl()`/`hsla()`,
/// `hwb()`/`hwba()`, `transparent` and the 148 CSS named colors.
///
/// Gap: `lab()`, `lch()`, `oklab()` and `oklch()`, which csscolorparser also takes, are not
/// parsed here, so on iOS they are classified as text.
public struct CSSColor: Equatable, Sendable {
    /// Channels in 0...1.
    public var r, g, b, a: Double

    /// Lowercase `#rrggbb`, or `#rrggbbaa` when not fully opaque (like csscolorparser's
    /// `to_css_hex`).
    public var hex: String {
        var bytes = [Self.byte(r), Self.byte(g), Self.byte(b)]
        let a8 = Self.byte(a)
        if a8 != 255 { bytes.append(a8) }
        return "#" + bytes.hexString
    }

    private static func byte(_ v: Double) -> UInt8 {
        UInt8((min(max(v, 0), 1) * 255).rounded())
    }

    public static func parse(_ input: String) -> CSSColor? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.isEmpty { return nil }
        if s == "transparent" { return CSSColor(r: 0, g: 0, b: 0, a: 0) }
        if let rgb = namedColors[s] { return fromRGB24(rgb) }
        if s.hasPrefix("#") { return parseHex(String(s.dropFirst())) }
        if let open = s.firstIndex(of: "("), s.hasSuffix(")") {
            let name = s[..<open].trimmingCharacters(in: .whitespaces)
            let inner = s[s.index(after: open)..<s.index(before: s.endIndex)]
            return parseFunction(name, String(inner))
        }
        return nil
    }

    private static func fromRGB24(_ v: UInt32) -> CSSColor {
        CSSColor(r: Double((v >> 16) & 0xFF) / 255,
                 g: Double((v >> 8) & 0xFF) / 255,
                 b: Double(v & 0xFF) / 255,
                 a: 1)
    }

    private static func parseHex(_ h: String) -> CSSColor? {
        guard [3, 4, 6, 8].contains(h.count), h.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }
        let digits = h.map { Double(Int(String($0), radix: 16)!) }
        if h.count <= 4 {
            // #rgb / #rgba: each digit is doubled (f → ff), i.e. d * 17 / 255.
            return CSSColor(r: digits[0] / 15, g: digits[1] / 15, b: digits[2] / 15,
                            a: h.count == 4 ? digits[3] / 15 : 1)
        }
        func pair(_ i: Int) -> Double { (digits[i] * 16 + digits[i + 1]) / 255 }
        return CSSColor(r: pair(0), g: pair(2), b: pair(4), a: h.count == 8 ? pair(6) : 1)
    }

    /// `name(a, b, c[, d])` or `name(a b c[ / d])`.
    private static func parseFunction(_ name: String, _ inner: String) -> CSSColor? {
        let args = inner
            .split(whereSeparator: { $0 == "," || $0 == "/" || $0.isWhitespace })
            .map(String.init)
        guard args.count == 3 || args.count == 4 else { return nil }
        var alpha = 1.0
        if args.count == 4 {
            guard let a = number(args[3], percentScale: 1) else { return nil }
            alpha = a
        }
        alpha = min(max(alpha, 0), 1)

        switch name {
        case "rgb", "rgba":
            guard let r = number(args[0], percentScale: 255),
                  let g = number(args[1], percentScale: 255),
                  let b = number(args[2], percentScale: 255)
            else { return nil }
            return CSSColor(r: r / 255, g: g / 255, b: b / 255, a: alpha).clamped()
        case "hsl", "hsla":
            guard let h = hue(args[0]),
                  let s = number(args[1], percentScale: 1, bareIsPercent: true),
                  let l = number(args[2], percentScale: 1, bareIsPercent: true)
            else { return nil }
            let (r, g, b) = hslToRGB(h, min(max(s, 0), 1), min(max(l, 0), 1))
            return CSSColor(r: r, g: g, b: b, a: alpha)
        case "hwb", "hwba":
            guard let h = hue(args[0]),
                  let w0 = number(args[1], percentScale: 1, bareIsPercent: true),
                  let k0 = number(args[2], percentScale: 1, bareIsPercent: true)
            else { return nil }
            let w = min(max(w0, 0), 1), k = min(max(k0, 0), 1)
            if w + k >= 1 {
                let gray = w / (w + k)
                return CSSColor(r: gray, g: gray, b: gray, a: alpha)
            }
            let (r, g, b) = hslToRGB(h, 1, 0.5)
            let f = 1 - w - k
            return CSSColor(r: r * f + w, g: g * f + w, b: b * f + w, a: alpha)
        default:
            return nil
        }
    }

    /// A number, or a percentage scaled to `percentScale` (`50%` → 0.5 × scale). With
    /// `bareIsPercent`, a bare number is read as a percentage too (CSS Color 4 hsl/hwb).
    private static func number(_ token: String, percentScale: Double, bareIsPercent: Bool = false) -> Double? {
        if token.hasSuffix("%") {
            guard let v = Double(token.dropLast()), v.isFinite else { return nil }
            return v / 100 * percentScale
        }
        guard let v = Double(token), v.isFinite else { return nil }
        return bareIsPercent ? v / 100 * percentScale : v
    }

    /// Hue in degrees; also `deg`, `grad`, `rad` and `turn` units.
    private static func hue(_ token: String) -> Double? {
        let units: [(String, Double)] = [("deg", 1), ("grad", 0.9), ("rad", 180 / .pi), ("turn", 360)]
        for (unit, factor) in units where token.hasSuffix(unit) {
            guard let v = Double(token.dropLast(unit.count)), v.isFinite else { return nil }
            return v * factor
        }
        guard let v = Double(token), v.isFinite else { return nil }
        return v
    }

    private func clamped() -> CSSColor {
        func c(_ v: Double) -> Double { min(max(v, 0), 1) }
        return CSSColor(r: c(r), g: c(g), b: c(b), a: c(a))
    }

    private static func hslToRGB(_ hDeg: Double, _ s: Double, _ l: Double) -> (Double, Double, Double) {
        let h = (hDeg.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 360
        if s == 0 { return (l, l, l) }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        func channel(_ t0: Double) -> Double {
            var t = t0
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6 { return p + (q - p) * 6 * t }
            if t < 1.0 / 2 { return q }
            if t < 2.0 / 3 { return p + (q - p) * (2.0 / 3 - t) * 6 }
            return p
        }
        return (channel(h + 1.0 / 3), channel(h), channel(h - 1.0 / 3))
    }

    static let namedColors: [String: UInt32] = [
        "aliceblue": 0xF0F8FF, "antiquewhite": 0xFAEBD7, "aqua": 0x00FFFF, "aquamarine": 0x7FFFD4,
        "azure": 0xF0FFFF, "beige": 0xF5F5DC, "bisque": 0xFFE4C4, "black": 0x000000,
        "blanchedalmond": 0xFFEBCD, "blue": 0x0000FF, "blueviolet": 0x8A2BE2, "brown": 0xA52A2A,
        "burlywood": 0xDEB887, "cadetblue": 0x5F9EA0, "chartreuse": 0x7FFF00, "chocolate": 0xD2691E,
        "coral": 0xFF7F50, "cornflowerblue": 0x6495ED, "cornsilk": 0xFFF8DC, "crimson": 0xDC143C,
        "cyan": 0x00FFFF, "darkblue": 0x00008B, "darkcyan": 0x008B8B, "darkgoldenrod": 0xB8860B,
        "darkgray": 0xA9A9A9, "darkgreen": 0x006400, "darkgrey": 0xA9A9A9, "darkkhaki": 0xBDB76B,
        "darkmagenta": 0x8B008B, "darkolivegreen": 0x556B2F, "darkorange": 0xFF8C00,
        "darkorchid": 0x9932CC, "darkred": 0x8B0000, "darksalmon": 0xE9967A,
        "darkseagreen": 0x8FBC8F, "darkslateblue": 0x483D8B, "darkslategray": 0x2F4F4F,
        "darkslategrey": 0x2F4F4F, "darkturquoise": 0x00CED1, "darkviolet": 0x9400D3,
        "deeppink": 0xFF1493, "deepskyblue": 0x00BFFF, "dimgray": 0x696969, "dimgrey": 0x696969,
        "dodgerblue": 0x1E90FF, "firebrick": 0xB22222, "floralwhite": 0xFFFAF0,
        "forestgreen": 0x228B22, "fuchsia": 0xFF00FF, "gainsboro": 0xDCDCDC,
        "ghostwhite": 0xF8F8FF, "gold": 0xFFD700, "goldenrod": 0xDAA520, "gray": 0x808080,
        "green": 0x008000, "greenyellow": 0xADFF2F, "grey": 0x808080, "honeydew": 0xF0FFF0,
        "hotpink": 0xFF69B4, "indianred": 0xCD5C5C, "indigo": 0x4B0082, "ivory": 0xFFFFF0,
        "khaki": 0xF0E68C, "lavender": 0xE6E6FA, "lavenderblush": 0xFFF0F5, "lawngreen": 0x7CFC00,
        "lemonchiffon": 0xFFFACD, "lightblue": 0xADD8E6, "lightcoral": 0xF08080,
        "lightcyan": 0xE0FFFF, "lightgoldenrodyellow": 0xFAFAD2, "lightgray": 0xD3D3D3,
        "lightgreen": 0x90EE90, "lightgrey": 0xD3D3D3, "lightpink": 0xFFB6C1,
        "lightsalmon": 0xFFA07A, "lightseagreen": 0x20B2AA, "lightskyblue": 0x87CEFA,
        "lightslategray": 0x778899, "lightslategrey": 0x778899, "lightsteelblue": 0xB0C4DE,
        "lightyellow": 0xFFFFE0, "lime": 0x00FF00, "limegreen": 0x32CD32, "linen": 0xFAF0E6,
        "magenta": 0xFF00FF, "maroon": 0x800000, "mediumaquamarine": 0x66CDAA,
        "mediumblue": 0x0000CD, "mediumorchid": 0xBA55D3, "mediumpurple": 0x9370DB,
        "mediumseagreen": 0x3CB371, "mediumslateblue": 0x7B68EE, "mediumspringgreen": 0x00FA9A,
        "mediumturquoise": 0x48D1CC, "mediumvioletred": 0xC71585, "midnightblue": 0x191970,
        "mintcream": 0xF5FFFA, "mistyrose": 0xFFE4E1, "moccasin": 0xFFE4B5,
        "navajowhite": 0xFFDEAD, "navy": 0x000080, "oldlace": 0xFDF5E6, "olive": 0x808000,
        "olivedrab": 0x6B8E23, "orange": 0xFFA500, "orangered": 0xFF4500, "orchid": 0xDA70D6,
        "palegoldenrod": 0xEEE8AA, "palegreen": 0x98FB98, "paleturquoise": 0xAFEEEE,
        "palevioletred": 0xDB7093, "papayawhip": 0xFFEFD5, "peachpuff": 0xFFDAB9, "peru": 0xCD853F,
        "pink": 0xFFC0CB, "plum": 0xDDA0DD, "powderblue": 0xB0E0E6, "purple": 0x800080,
        "rebeccapurple": 0x663399, "red": 0xFF0000, "rosybrown": 0xBC8F8F, "royalblue": 0x4169E1,
        "saddlebrown": 0x8B4513, "salmon": 0xFA8072, "sandybrown": 0xF4A460, "seagreen": 0x2E8B57,
        "seashell": 0xFFF5EE, "sienna": 0xA0522D, "silver": 0xC0C0C0, "skyblue": 0x87CEEB,
        "slateblue": 0x6A5ACD, "slategray": 0x708090, "slategrey": 0x708090, "snow": 0xFFFAFA,
        "springgreen": 0x00FF7F, "steelblue": 0x4682B4, "tan": 0xD2B48C, "teal": 0x008080,
        "thistle": 0xD8BFD8, "tomato": 0xFF6347, "turquoise": 0x40E0D0, "violet": 0xEE82EE,
        "wheat": 0xF5DEB3, "white": 0xFFFFFF, "whitesmoke": 0xF5F5F5, "yellow": 0xFFFF00,
        "yellowgreen": 0x9ACD32,
    ]
}
