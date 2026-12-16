// Draws Bindery's app icon — an open book on the web wordmark's flip-dot board, its right-hand
// page caught mid-flip — for the Apple asset catalog, the Android launcher and the web, from one
// pattern. The web masthead draws the same book as live HTML: `FlipDot.Book` in Bindery.Host.
//   cd clients/apple && swift Tools/make-icon.swift
import AppKit

let out = URL(fileURLWithPath: "Bindery/Assets.xcassets/AppIcon.appiconset")
let android = URL(fileURLWithPath: "../android/app/src/main/res/drawable")
let web = URL(fileURLWithPath: "../../src/Bindery.Host/wwwroot")

// MARK: The pattern

// `#` a lit dot, `o` one caught half flipped, `c` the cover, `.` unlit.
let book = [
    ".####.####.",
    "c####.####c",
    "c####.###oc",
    "c####.##ooc",
    "c####.#oooc",
    "c####.ooooc",
    "ccccc.ccccc",
    "....ccc....",
]

// The same book in fewer dots, for sizes where the one above is a smudge.
let smallBook = [
    ".##.##.",
    "c##.##c",
    "c##.#oc",
    "c##.ooc",
    "ccccccc",
]

// The night board of `bindery.css`: `--board-face`, its rim, the unlit dot, `--dot-0`…`--dot-6`.
let face = 0x0D0D0D, rim = 0x2A2A2A, unlit = 0x191919, cover = 0x3A6F9E
let ramp = [0x66A6D9, 0x80BFE6, 0x94D1E0, 0xA6DED1, 0xBFE8D9, 0xE0F0E8, 0xF2F6F2]

struct Dot {
    var rect: CGRect
    var color: Int
    var kind: Character
}

/// The lit dots, in units of one dot pitch, with the middle of the book at the origin and y down.
func dots(_ pattern: [String], fill: CGFloat, half: CGFloat) -> [Dot] {
    let rows = pattern.count, columns = pattern[0].count
    return pattern.enumerated().flatMap { y, row in
        row.enumerated().compactMap { x, kind -> Dot? in
            guard kind != "." else { return nil }
            let height = kind == "o" ? half : fill
            let sweep = 0.85 * Double(x) / Double(columns - 1) + 0.15 * Double(y) / Double(rows - 1)
            return Dot(rect: CGRect(x: CGFloat(x) - CGFloat(columns) / 2 + (1 - fill) / 2,
                                    y: CGFloat(y) - CGFloat(rows) / 2 + (1 - height) / 2, width: fill, height: height),
                       color: kind == "c" ? cover : ramp[Int((sweep * 6).rounded())], kind: kind)
        }
    }
}

/// Every place on the board out to `reach` pitches, so the field runs under whatever mask is applied.
func field(_ pattern: [String], fill: CGFloat, reach: Int) -> [[CGRect]] {
    let dx = CGFloat(pattern[0].count % 2) / 2, dy = CGFloat(pattern.count % 2) / 2
    return (-reach...reach).map { y in
        (-reach...reach).map { x in
            CGRect(x: CGFloat(x) - dx + (1 - fill) / 2, y: CGFloat(y) - dy + (1 - fill) / 2, width: fill, height: fill)
        }
    }
}

// MARK: Drawing

enum Shape {
    case bleed      // Runs to every edge; the system masks it.
    case tinted     // `bleed` in grays, for the system to color.
    case maskable   // `bleed` with the book inside the web's 40%-radius safe circle.
    case board      // The web's own rounded board, for places that mask nothing.
    case mac        // A Mac icon carries its own shape, margin and shadow.
}

func color(_ hex: Int) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
}

/// Halfway from a dot's color to the board's: a half flipped dot where there is no room to halve it.
func dimmed(_ hex: Int) -> Int {
    [16, 8, 0].reduce(0) { $0 | (((hex >> $1 & 255) + (face >> $1 & 255)) / 2) << $1 }
}

func gray(_ dot: Dot) -> Int {
    dot.kind == "c" ? 0x707070 : 0xFFFFFF
}

/// Whole-pixel sizes for an icon too small to blur: a blurred dot is no dot at all.
struct Snapped {
    var pattern: [String]
    var pitch, fill, half: CGFloat

    init(width: CGFloat) {
        // Fewer, larger dots when small, unless even those would have to touch the edges.
        let fewer = width <= 32 && width >= 14
        pattern = fewer ? smallBook : book
        pitch = (width / CGFloat(pattern[0].count)).rounded(.down)
        fill = pitch <= 2 ? pitch : pitch - 1
        half = max(1, (fill * 0.4).rounded(.down))
    }

    /// The lit dots in pixels, the top left of the pattern at the origin.
    func pixels() -> [Dot] {
        pattern.enumerated().flatMap { y, row in
            let colors = dots(pattern, fill: 1, half: 1).filter { Int($0.rect.minY + CGFloat(pattern.count) / 2) == y }
            return zip(row.enumerated().filter { $0.element != "." }, colors).map { place, dot in
                let height = dot.kind == "o" ? half : fill
                return Dot(rect: CGRect(x: CGFloat(place.offset) * pitch, y: CGFloat(y) * pitch + ((fill - height) / 2).rounded(.down),
                                        width: fill, height: height),
                           color: dot.kind == "o" && fill == 1 ? dimmed(dot.color) : dot.color, kind: dot.kind)
            }
        }
    }

    var size: CGSize {
        CGSize(width: CGFloat(pattern[0].count) * pitch - (pitch - fill), height: CGFloat(pattern.count) * pitch - (pitch - fill))
    }
}

func render(pixels: Int, _ shape: Shape) -> Data {
    let size = CGFloat(pixels), masked = shape == .mac || shape == .board
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: (masked ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!

    let inset = shape == .mac ? size * 0.098 : 0
    let plate = CGRect(x: 0, y: 0, width: size, height: size).insetBy(dx: inset, dy: inset)
    let corner = plate.width * (shape == .mac ? 0.225 : 0.125)
    let outline = CGPath(roundedRect: plate, cornerWidth: corner, cornerHeight: corner, transform: nil)
    if masked {
        if shape == .mac { context.setShadow(offset: CGSize(width: 0, height: -size * 0.01), blur: size * 0.02, color: CGColor(gray: 0, alpha: 0.3)) }
        context.addPath(outline)
        context.setFillColor(color(face))
        context.fillPath()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.addPath(outline)
        context.clip()
    }
    context.setFillColor(color(shape == .tinted ? 0 : face))
    context.fill(plate)

    // Draw from the top left, as the pattern is written.
    context.translateBy(x: 0, y: size)
    context.scaleBy(x: 1, y: -1)
    func draw(_ rect: CGRect, _ hex: Int, radius: CGFloat = 0) {
        context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.setFillColor(color(hex))
        context.fillPath()
    }

    if pixels <= 64 {
        let snapped = Snapped(width: plate.width)
        let x = ((size - snapped.size.width) / 2).rounded(.down), y = ((size - snapped.size.height) / 2).rounded(.down)
        snapped.pixels().forEach { draw($0.rect.offsetBy(dx: x, dy: y), $0.color) }
    } else {
        let pitch = plate.width / (shape == .maskable ? 16.5 : 13.5)
        context.translateBy(x: size / 2, y: size / 2)
        context.scaleBy(x: pitch, y: pitch)
        field(book, fill: 0.74, reach: 10).joined().forEach { draw($0, unlit, radius: 0.15) }
        dots(book, fill: 0.74, half: 0.34).forEach {
            draw($0.rect, shape == .tinted ? gray($0) : $0.color, radius: min(0.15, $0.rect.height / 2))
        }
        if masked {
            // A rim, so the board keeps its edge on a dark ground.
            context.concatenate(context.ctm.inverted())
            context.addPath(outline)
            context.setStrokeColor(color(rim))
            context.setLineWidth(size * 0.012)
            context.strokePath()
        }
    }

    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

// MARK: Apple

try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
try render(pixels: 1024, .bleed).write(to: out.appendingPathComponent("icon-ios-1024.png"))
try render(pixels: 1024, .tinted).write(to: out.appendingPathComponent("icon-ios-tinted-1024.png"))

// The board is already a night one, so the dark icon is the same picture, said out loud: without
// an entry the system makes up a dark version of its own.
let ios = #""idiom": "universal", "platform": "ios", "size": "1024x1024""#
var images = [
    #"{ "filename": "icon-ios-1024.png", \#(ios) }"#,
    #"{ "appearances": [{ "appearance": "luminosity", "value": "dark" }], "filename": "icon-ios-1024.png", \#(ios) }"#,
    #"{ "appearances": [{ "appearance": "luminosity", "value": "tinted" }], "filename": "icon-ios-tinted-1024.png", \#(ios) }"#,
]
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon-mac-\(points)@\(scale)x.png"
    try render(pixels: points * scale, .mac).write(to: out.appendingPathComponent(name))
    images.append(#"{ "filename": "\#(name)", "idiom": "mac", "scale": "\#(scale)x", "size": "\#(points)x\#(points)" }"#)
}

let contents = "{\n  \"images\": [\n    \(images.joined(separator: ",\n    "))\n  ],\n  \"info\": { \"author\": \"xcode\", \"version\": 1 }\n}\n"
try contents.write(to: out.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

// MARK: Web

try render(pixels: 180, .bleed).write(to: web.appendingPathComponent("apple-touch-icon.png"))
try render(pixels: 192, .board).write(to: web.appendingPathComponent("icons/icon-192.png"))
try render(pixels: 512, .board).write(to: web.appendingPathComponent("icons/icon-512.png"))
try render(pixels: 512, .maskable).write(to: web.appendingPathComponent("icons/icon-maskable-512.png"))

func little(_ value: Int, bytes: Int) -> Data { Data((0..<bytes).map { UInt8(value >> (8 * $0) & 255) }) }

let frames = [16, 32, 48].map { (size: $0, png: render(pixels: $0, .board)) }
var ico = little(0, bytes: 2) + little(1, bytes: 2) + little(frames.count, bytes: 2)
var offset = 6 + 16 * frames.count
for frame in frames {
    ico += Data([UInt8(frame.size), UInt8(frame.size), 0, 0]) + little(1, bytes: 2) + little(32, bytes: 2)
    ico += little(frame.png.count, bytes: 4) + little(offset, bytes: 4)
    offset += frame.png.count
}
frames.forEach { ico += $0.png }
try ico.write(to: web.appendingPathComponent("favicon.ico"))

func hexText(_ hex: Int) -> String { String(format: "#%06x", hex) }

let tab = Snapped(width: 32)
let tabX = ((32 - tab.size.width) / 2).rounded(.down), tabY = ((32 - tab.size.height) / 2).rounded(.down)
let tabDots = tab.pixels().map { dot in
    let r = dot.rect.offsetBy(dx: tabX, dy: tabY)
    return "<rect x=\"\(Int(r.minX))\" y=\"\(Int(r.minY))\" width=\"\(Int(r.width))\" height=\"\(Int(r.height))\" rx=\"\(dot.kind == "o" ? 0.5 : 0.6)\" fill=\"\(hexText(dot.color))\"/>\n"
}
try """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
<!-- Written by clients/apple/Tools/make-icon.swift; change the pattern there. -->
<rect width="32" height="32" rx="4" fill="\(hexText(face))"/>
\(tabDots.joined())</svg>

""".write(to: web.appendingPathComponent("favicon.svg"), atomically: true, encoding: .utf8)

// MARK: Android

// An adaptive icon is 108dp with only the middle 66dp circle promised; at this pitch the book fits it.
let launcherPitch: CGFloat = 5

func number(_ value: CGFloat) -> String {
    let text = String(format: "%.2f", value)
    return text.replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
}

func pathData(_ rects: [CGRect]) -> String {
    rects.map { unit in
        let w = unit.width * launcherPitch, h = unit.height * launcherPitch, r = min(w * 0.2, h / 2)
        let x = 54 + unit.minX * launcherPitch, y = 54 + unit.minY * launcherPitch, n = number
        let a = "a\(n(r)),\(n(r)) 0 0 1 "
        return "M\(n(x + r)),\(n(y))h\(n(w - 2 * r))\(a)\(n(r)),\(n(r))v\(n(h - 2 * r))\(a)\(n(-r)),\(n(r))h\(n(2 * r - w))\(a)\(n(-r)),\(n(-r))v\(n(2 * r - h))\(a)\(n(r)),\(n(-r))z"
    }.joined()
}

func vector(_ name: String, _ paths: [(color: String, data: String)]) throws {
    // A ramp color no dot landed on has no path. Android throws on an empty one, and the whole icon with it.
    let body = paths.filter { !$0.data.isEmpty }.map { "    <path\n        android:fillColor=\"\($0.color)\"\n        android:pathData=\"\($0.data)\" />\n" }.joined()
    let xml = """
    <?xml version="1.0" encoding="utf-8"?>
    <!-- Written by clients/apple/Tools/make-icon.swift; change the pattern there. -->
    <vector xmlns:android="http://schemas.android.com/apk/res/android"
        android:width="108dp"
        android:height="108dp"
        android:viewportWidth="108"
        android:viewportHeight="108">
    \(body)</vector>

    """
    try xml.write(to: android.appendingPathComponent("\(name).xml"), atomically: true, encoding: .utf8)
}

func argb(_ hex: Int, alpha: Int = 255) -> String { String(format: "#%02X%06X", alpha, hex) }

let lit = dots(book, fill: 0.74, half: 0.34)
try vector("ic_launcher_background",
           [(argb(face), "M0,0h108v108h-108z")] + field(book, fill: 0.74, reach: 11).map { (argb(unlit), pathData($0)) })
try vector("ic_launcher_foreground", ([cover] + ramp).map { hex in (argb(hex), pathData(lit.filter { $0.color == hex }.map(\.rect))) })
// A themed icon is tinted by its alpha alone, so the cover is told from the pages by being fainter.
try vector("ic_launcher_monochrome", [
    (argb(0xFFFFFF, alpha: 140), pathData(lit.filter { $0.kind == "c" }.map(\.rect))),
    (argb(0xFFFFFF), pathData(lit.filter { $0.kind != "c" }.map(\.rect))),
])
