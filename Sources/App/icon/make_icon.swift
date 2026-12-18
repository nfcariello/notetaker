// make_icon.swift: draws the NoteTaker app icon (soundwave on a gradient)
// and writes a 1024x1024 PNG. Usage: swift make_icon.swift <output.png>
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write(Data("usage: make_icon.swift <output.png>\n".utf8))
    exit(64)
}
let outPath = args[1]
let size = 1024

guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let ctx = CGContext(data: nil, width: size, height: size,
                          bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
else {
    FileHandle.standardError.write(Data("failed to create context\n".utf8))
    exit(1)
}

// Background: rounded square on the standard macOS icon grid (824 pt artwork,
// 100 pt margin) with a soft drop shadow and an indigo -> blue gradient.
let inset = CGFloat(size) * 100 / 1024
let art = CGFloat(size) - 2 * inset
let corner = art * 0.225
let bgRect = CGRect(x: inset, y: inset, width: art, height: art)
let bgPath = CGPath(roundedRect: bgRect, cornerWidth: corner, cornerHeight: corner, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28,
              color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.30))
ctx.addPath(bgPath)
ctx.setFillColor(CGColor(red: 0.23, green: 0.39, blue: 0.94, alpha: 1))
ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(bgPath)
ctx.clip()
let colors = [
    CGColor(red: 0.30, green: 0.27, blue: 0.90, alpha: 1.0),   // indigo
    CGColor(red: 0.16, green: 0.51, blue: 0.98, alpha: 1.0),   // blue
] as CFArray
if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
    ctx.drawLinearGradient(gradient,
                           start: CGPoint(x: inset, y: inset + art), end: CGPoint(x: inset + art, y: inset),
                           options: [])
}
ctx.restoreGState()

// Soundwave: five rounded vertical bars, symmetric, white.
ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1.0))
let barWidth = art * 0.075
let gap = art * 0.045
let heights: [CGFloat] = [0.24, 0.42, 0.60, 0.42, 0.24].map { $0 * art / CGFloat(size) }
let totalWidth = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
var x = (CGFloat(size) - totalWidth) / 2
for h in heights {
    let barHeight = CGFloat(size) * h
    let y = (CGFloat(size) - barHeight) / 2
    let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
    let path = CGPath(roundedRect: rect, cornerWidth: barWidth / 2,
                      cornerHeight: barWidth / 2, transform: nil)
    ctx.addPath(path)
    ctx.fillPath()
    x += barWidth + gap
}

// Write PNG.
guard let image = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL,
                                                 UTType.png.identifier as CFString,
                                                 1, nil)
else {
    FileHandle.standardError.write(Data("failed to write image\n".utf8))
    exit(1)
}
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else {
    FileHandle.standardError.write(Data("failed to finalize image\n".utf8))
    exit(1)
}
print("wrote \(outPath)")