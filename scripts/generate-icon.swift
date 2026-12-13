#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Renders Ormma's native macOS iconset adhering to Apple's 824/1024 grid (100px padding)
// with continuous superellipse (squircle) corners and size-adaptive legibility at 16/32 px.
guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output-iconset-dir> | --single <pixelSize> <output-png-path>\n", stderr)
    exit(1)
}

if CommandLine.arguments[1] == "--single" {
    guard CommandLine.arguments.count >= 4, let px = Int(CommandLine.arguments[2]), px >= 16 else {
        fputs("Usage: generate-icon.swift --single <pixelSize> <output-png-path>\n", stderr)
        exit(1)
    }
    let outURL = URL(fileURLWithPath: CommandLine.arguments[3])
    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let png = renderIcon(pixelSize: px) else {
        fputs("Failed to render PNG\n", stderr)
        exit(1)
    }
    try png.write(to: outURL)
    print("Generated \(px)x\(px) icon at \(outURL.path)")
    exit(0)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

/// Approximates Apple's continuous corner squircle curve (superellipse n ≈ 4.6) inside `rect`.
func continuousSquirclePath(in rect: CGRect) -> CGPath {
    let path = CGMutablePath()
    let cx = rect.midX
    let cy = rect.midY
    let rx = rect.width / 2.0
    let ry = rect.height / 2.0
    let n: CGFloat = 4.6
    let steps = 180

    for i in 0...steps {
        let theta = (CGFloat(i) / CGFloat(steps)) * 2.0 * .pi
        let cosT = cos(theta)
        let sinT = sin(theta)
        let x = cx + rx * (cosT >= 0 ? 1 : -1) * pow(abs(cosT), 2.0 / n)
        let y = cy + ry * (sinT >= 0 ? 1 : -1) * pow(abs(sinT), 2.0 / n)
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

func renderIcon(pixelSize: Int) -> Data? {
    let size = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Apple macOS icon grid: 824 px tile inside 1024 px canvas (inset = 100 / 1024 ≈ 9.77%).
    let inset = size * (100.0 / 1024.0)
    let tileRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let tilePath = continuousSquirclePath(in: tileRect)
    let isSmall = pixelSize <= 32

    // Soft macOS Dock drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.016), blur: size * 0.036, color: CGColor(gray: 0, alpha: 0.28))
    ctx.addPath(tilePath)
    ctx.setFillColor(CGColor(red: 0.985, green: 0.976, blue: 0.955, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Warm archival paper gradient tile
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let colors = [
        CGColor(red: 0.996, green: 0.990, blue: 0.974, alpha: 1.0),
        CGColor(red: 0.936, green: 0.910, blue: 0.862, alpha: 1.0)
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: size * 0.5, y: size),
            end: CGPoint(x: size * 0.5, y: 0),
            options: []
        )
    }

    // Crisp rim border (stronger at 16/32 px for legibility in Finder lists)
    ctx.addPath(tilePath)
    ctx.setStrokeColor(CGColor(red: 0.615, green: 0.325, blue: 0.075, alpha: isSmall ? 0.34 : 0.18))
    ctx.setLineWidth(max(1.0, size * (isSmall ? 0.03 : 0.012)))
    ctx.strokePath()

    // Three stacked memory stones with stronger contrast at small sizes
    let stones: [(y: CGFloat, w: CGFloat, h: CGFloat, alpha: CGFloat)] = isSmall
        ? [
            (0.20, 0.62, 0.165, 0.50),
            (0.42, 0.46, 0.160, 0.78),
            (0.64, 0.30, 0.155, 1.00)
          ]
        : [
            (0.22, 0.58, 0.145, 0.38),
            (0.425, 0.43, 0.140, 0.70),
            (0.63, 0.27, 0.135, 1.00)
          ]

    for stone in stones {
        let sw = tileRect.width * stone.w
        let sh = tileRect.height * stone.h
        let sx = tileRect.midX - sw / 2.0
        let sy = tileRect.minY + tileRect.height * stone.y
        let rect = CGRect(x: sx, y: sy, width: sw, height: sh)
        let path = CGPath(roundedRect: rect, cornerWidth: sh * 0.5, cornerHeight: sh * 0.5, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(CGColor(red: 0.620, green: 0.330, blue: 0.080, alpha: stone.alpha))
        ctx.fillPath()
    }

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    return rep.representation(using: .png, properties: [:])
}

let specs: [(name: String, px: Int)] = [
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

for spec in specs {
    if let png = renderIcon(pixelSize: spec.px) {
        try png.write(to: iconsetURL.appendingPathComponent(spec.name))
    }
}
print("Generated iconset at \(iconsetURL.path)")
