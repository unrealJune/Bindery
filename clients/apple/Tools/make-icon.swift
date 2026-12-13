// Draws Bindery's app icon — the open book of the Android launcher and the web favicon —
// at every size the asset catalog wants.   swift Tools/make-icon.swift
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Bindery/Assets.xcassets/AppIcon.appiconset")

func book(in context: CGContext, size: CGFloat) {
    // The launcher's 108-unit artboard; the book sits in its middle 48 units.
    let scale = size / 62
    context.saveGState()
    context.translateBy(x: (size - 108 * scale) / 2, y: size - (size - 108 * scale) / 2 + 1.5 * scale)
    context.scaleBy(x: scale, y: -scale)
    context.setShadow(offset: CGSize(width: 0, height: -size * 0.012), blur: size * 0.04, color: CGColor(gray: 0, alpha: 0.28))

    let left = CGMutablePath()
    left.move(to: CGPoint(x: 30, y: 38))
    left.addCurve(to: CGPoint(x: 52, y: 41), control1: CGPoint(x: 38, y: 35), control2: CGPoint(x: 46, y: 36))
    left.addLine(to: CGPoint(x: 52, y: 73))
    left.addCurve(to: CGPoint(x: 30, y: 70), control1: CGPoint(x: 46, y: 68), control2: CGPoint(x: 38, y: 67))
    left.closeSubpath()

    let right = CGMutablePath()
    right.move(to: CGPoint(x: 78, y: 38))
    right.addCurve(to: CGPoint(x: 56, y: 41), control1: CGPoint(x: 70, y: 35), control2: CGPoint(x: 62, y: 36))
    right.addLine(to: CGPoint(x: 56, y: 73))
    right.addCurve(to: CGPoint(x: 78, y: 70), control1: CGPoint(x: 62, y: 68), control2: CGPoint(x: 70, y: 67))
    right.closeSubpath()

    context.beginTransparencyLayer(auxiliaryInfo: nil)
    context.setFillColor(CGColor(red: 0.878, green: 0.941, blue: 0.910, alpha: 1))
    context.addPath(left)
    context.fillPath()
    context.fill(CGRect(x: 52, y: 41, width: 4, height: 32))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.addPath(right)
    context.fillPath()
    context.endTransparencyLayer()
    context.restoreGState()
}

func render(pixels: Int, mac: Bool) -> Data {
    let size = CGFloat(pixels)
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

    // iOS masks the icon itself; a Mac icon carries its own shape and margin.
    let plate = mac ? CGRect(x: size * 0.098, y: size * 0.098, width: size * 0.804, height: size * 0.804) : CGRect(x: 0, y: 0, width: size, height: size)
    if mac {
        context.setShadow(offset: CGSize(width: 0, height: -size * 0.01), blur: size * 0.02, color: CGColor(gray: 0, alpha: 0.3))
        context.addPath(CGPath(roundedRect: plate, cornerWidth: plate.width * 0.225, cornerHeight: plate.width * 0.225, transform: nil))
        context.setFillColor(CGColor(red: 0.047, green: 0.345, blue: 0.376, alpha: 1))
        context.fillPath()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.addPath(CGPath(roundedRect: plate, cornerWidth: plate.width * 0.225, cornerHeight: plate.width * 0.225, transform: nil))
        context.clip()
    }

    let colors = [CGColor(red: 0.180, green: 0.561, blue: 0.576, alpha: 1), CGColor(red: 0.039, green: 0.220, blue: 0.259, alpha: 1)] as CFArray
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: plate.minX, y: plate.maxY), end: CGPoint(x: plate.maxX, y: plate.minY), options: [])

    // A soft light from the top, so the plate is not flat under glass.
    let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [CGColor(gray: 1, alpha: 0.22), CGColor(gray: 1, alpha: 0)] as CFArray, locations: [0, 1])!
    context.drawRadialGradient(glow, startCenter: CGPoint(x: plate.midX, y: plate.maxY), startRadius: 0,
                               endCenter: CGPoint(x: plate.midX, y: plate.maxY), endRadius: plate.width * 0.8, options: [])

    context.translateBy(x: plate.minX, y: plate.minY)
    book(in: context, size: plate.width)

    let image = NSBitmapImageRep(cgImage: context.makeImage()!)
    return image.representation(using: .png, properties: [:])!
}

try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
try render(pixels: 1024, mac: false).write(to: out.appendingPathComponent("icon-ios-1024.png"))

var images = [#"{ "filename": "icon-ios-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024" }"#]
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon-mac-\(points)@\(scale)x.png"
    try render(pixels: points * scale, mac: true).write(to: out.appendingPathComponent(name))
    images.append(#"{ "filename": "\#(name)", "idiom": "mac", "scale": "\#(scale)x", "size": "\#(points)x\#(points)" }"#)
}

let contents = "{\n  \"images\": [\n    \(images.joined(separator: ",\n    "))\n  ],\n  \"info\": { \"author\": \"xcode\", \"version\": 1 }\n}\n"
try contents.write(to: out.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
