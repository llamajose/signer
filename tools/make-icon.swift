// Renders Signer's 1024×1024 app icon: violet gradient + white signature glyph.
//   swift tools/make-icon.swift app/Signer/Assets.xcassets/AppIcon.appiconset/AppIcon.png
import AppKit

let size = 1024
let out = CommandLine.arguments.dropFirst().first ?? "AppIcon.png"
// RGBX (no alpha channel): app icons must be opaque.
guard let ctx = CGContext(
    data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { fatalError("context") }

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
let rect = NSRect(x: 0, y: 0, width: size, height: size)

// Background: deep indigo → soft violet, diagonal.
NSGradient(colors: [
    NSColor(srgbRed: 0.22, green: 0.16, blue: 0.55, alpha: 1),
    NSColor(srgbRed: 0.55, green: 0.42, blue: 0.96, alpha: 1),
])!.draw(in: rect, angle: 60)

// Soft highlight, top left.
NSGradient(colors: [NSColor(white: 1, alpha: 0.18), NSColor(white: 1, alpha: 0)])!
    .draw(in: NSBezierPath(ovalIn: NSRect(x: -200, y: 380, width: 1000, height: 900)), relativeCenterPosition: .zero)

// Glyph.
let config = NSImage.SymbolConfiguration(pointSize: 560, weight: .medium)
    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
guard let symbol = NSImage(systemSymbolName: "signature", accessibilityDescription: nil)?
    .withSymbolConfiguration(config) else { fatalError("symbol") }
let s = symbol.size
symbol.draw(in: NSRect(x: (CGFloat(size) - s.width) / 2, y: (CGFloat(size) - s.height) / 2 - 10,
                       width: s.width, height: s.height))
NSGraphicsContext.restoreGraphicsState()

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
