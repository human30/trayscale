#!/usr/bin/env swift
// Generates a macOS AppIcon.iconset directory with Trayscale's 3x3 dot-matrix squircle icon.
import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: generate_icon.swift /path/to/AppIcon.iconset\n", stderr)
    exit(2)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

func renderIcon(pixels: Int) -> Data? {
    let dim = CGFloat(pixels)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { return nil }
    rep.size = NSSize(width: dim, height: dim)
    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx
    ctx.shouldAntialias = true

    let inset = dim * 0.08
    let rect = NSRect(x: inset, y: inset, width: dim - inset * 2, height: dim - inset * 2)
    let corner = dim * 0.20
    let bg = NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner)
    let topColor = NSColor(calibratedRed: 0.16, green: 0.19, blue: 0.25, alpha: 1.0)
    let bottomColor = NSColor(calibratedRed: 0.09, green: 0.11, blue: 0.16, alpha: 1.0)
    if let gradient = NSGradient(starting: topColor, ending: bottomColor) {
        gradient.draw(in: bg, angle: -90)
    } else {
        topColor.setFill()
        bg.fill()
    }
    NSColor.white.withAlphaComponent(0.14).setStroke()
    bg.lineWidth = max(1, dim * 0.012)
    bg.stroke()

    let coords: [CGFloat] = [0.29, 0.50, 0.71]
    let dotR = dim * 0.068
    for row in 0..<3 {
        for col in 0..<3 {
            let active = (row == 1) || (row == 0 && col == 1)
            NSColor.white.withAlphaComponent(active ? 0.96 : 0.28).setFill()
            let cx = dim * coords[col]
            let cy = dim * coords[row]
            NSBezierPath(ovalIn: NSRect(x: cx - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2)).fill()
        }
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in sizes {
    guard let png = renderIcon(pixels: px) else {
        fputs("Failed to render \(filename)\n", stderr)
        exit(1)
    }
    try png.write(to: outputDir.appendingPathComponent(filename), options: .atomic)
}
