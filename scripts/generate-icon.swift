#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// MARK: - CLI Argument Parsing

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: swift generate-icon.swift <output-AppIcon.icns>\n", stderr)
    exit(2)
}

let outputICNSPath = (CommandLine.arguments[1] as NSString).standardizingPath
let outputURL = URL(fileURLWithPath: outputICNSPath)

// MARK: - Icon Rendering

func drawMeshAudioIcon(pixelSize: Int) -> Data? {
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
    ) else {
        return nil
    }
    rep.size = NSSize(width: size, height: size)

    guard let nsContext = NSGraphicsContext(bitmapImageRep: rep) else {
        return nil
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsContext
    defer { NSGraphicsContext.restoreGraphicsState() }

    let cg = nsContext.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    cg.interpolationQuality = .high

    // Clear transparent background
    cg.clear(CGRect(x: 0, y: 0, width: size, height: size))

    // Apple HIG macOS icon proportions: ~824/1024 inner squircle with ~22.5% corner radius
    let inset = size * 0.098
    let iconRect = CGRect(
        x: inset,
        y: inset,
        width: size - inset * 2.0,
        height: size - inset * 2.0
    )
    let cornerRadius = iconRect.width * 0.225
    let squirclePath = CGPath(
        roundedRect: iconRect,
        cornerWidth: cornerRadius,
        cornerHeight: cornerRadius,
        transform: nil
    )

    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // 1. Subtle outer drop shadow under the squircle
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -size * 0.018),
        blur: size * 0.036,
        color: CGColor(colorSpace: colorSpace, components: [0.02, 0.04, 0.12, 0.42])
    )
    cg.setFillColor(CGColor(colorSpace: colorSpace, components: [0.06, 0.08, 0.20, 1.0])!)
    cg.addPath(squirclePath)
    cg.fillPath()
    cg.restoreGState()

    // 2. Clip inside squircle for background gradients & acoustic mesh rings
    cg.saveGState()
    cg.addPath(squirclePath)
    cg.clip()

    // Primary diagonal dark indigo -> royal indigo -> electric cyan gradient
    let bgColors: [CGColor] = [
        CGColor(colorSpace: colorSpace, components: [0.055, 0.075, 0.180, 1.0])!, // #0E132E
        CGColor(colorSpace: colorSpace, components: [0.130, 0.175, 0.425, 1.0])!, // #212D6C
        CGColor(colorSpace: colorSpace, components: [0.095, 0.460, 0.675, 1.0])!, // #1875AC
        CGColor(colorSpace: colorSpace, components: [0.110, 0.775, 0.900, 1.0])!  // #1CC6E6
    ]
    let bgLocations: [CGFloat] = [0.0, 0.42, 0.78, 1.0]
    if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors as CFArray, locations: bgLocations) {
        cg.drawLinearGradient(
            bgGradient,
            start: CGPoint(x: iconRect.minX, y: iconRect.minY),
            end: CGPoint(x: iconRect.maxX, y: iconRect.maxY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // Soft radial cyan glow behind the center emblem
    let center = CGPoint(x: iconRect.midX, y: iconRect.midY)
    let glowColors: [CGColor] = [
        CGColor(colorSpace: colorSpace, components: [0.35, 0.90, 1.00, 0.30])!,
        CGColor(colorSpace: colorSpace, components: [0.20, 0.65, 0.95, 0.08])!,
        CGColor(colorSpace: colorSpace, components: [0.10, 0.20, 0.50, 0.00])!
    ]
    if let glowGradient = CGGradient(colorsSpace: colorSpace, colors: glowColors as CFArray, locations: [0.0, 0.55, 1.0]) {
        cg.drawRadialGradient(
            glowGradient,
            startCenter: CGPoint(x: iconRect.midX + iconRect.width * 0.06, y: iconRect.midY + iconRect.height * 0.08),
            startRadius: 0,
            endCenter: center,
            endRadius: iconRect.width * 0.62,
            options: []
        )
    }

    // Stylized concentric acoustic mesh waves in the background
    if pixelSize >= 32 {
        let ringRadii: [CGFloat] = [0.30, 0.41, 0.52]
        let ringAlphas: [CGFloat] = [0.18, 0.12, 0.07]
        for (radiusFactor, alpha) in zip(ringRadii, ringAlphas) {
            let r = iconRect.width * radiusFactor
            cg.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.85, 0.97, 1.0, alpha])!)
            cg.setLineWidth(max(1.0, size * 0.0085))
            cg.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2.0, height: r * 2.0))
            cg.strokePath()
        }
    }

    // Subtle top sheen
    let sheenColors: [CGColor] = [
        CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.16])!,
        CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.00])!
    ]
    if let sheenGradient = CGGradient(colorsSpace: colorSpace, colors: sheenColors as CFArray, locations: [0.0, 1.0]) {
        cg.drawLinearGradient(
            sheenGradient,
            start: CGPoint(x: iconRect.midX, y: iconRect.maxY),
            end: CGPoint(x: iconRect.midX, y: iconRect.midY),
            options: []
        )
    }

    // 3. Foreground symbol: crisp SF Symbol `hifispeaker.2.fill`
    let symbolPointSize = iconRect.width * 0.45
    let symbolConfig = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .semibold)
        .applying(NSImage.SymbolConfiguration(paletteColors: [
            NSColor.white,
            NSColor(calibratedRed: 0.80, green: 0.96, blue: 1.0, alpha: 0.95)
        ]))

    if let baseSymbol = NSImage(systemSymbolName: "hifispeaker.2.fill", accessibilityDescription: "MeshAudio"),
       let configuredSymbol = baseSymbol.withSymbolConfiguration(symbolConfig) {
        let symSize = configuredSymbol.size
        let maxW = iconRect.width * 0.62
        let maxH = iconRect.height * 0.58
        let scale = min(maxW / max(symSize.width, 1.0), maxH / max(symSize.height, 1.0))
        let drawW = symSize.width * scale
        let drawH = symSize.height * scale
        let drawRect = CGRect(
            x: iconRect.midX - drawW * 0.5,
            y: iconRect.midY - drawH * 0.5,
            width: drawW,
            height: drawH
        )

        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: -size * 0.015),
            blur: size * 0.032,
            color: CGColor(colorSpace: colorSpace, components: [0.02, 0.05, 0.16, 0.48])
        )
        configuredSymbol.draw(
            in: drawRect,
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: false,
            hints: [.interpolation: NSImageInterpolation.high.rawValue]
        )
        cg.restoreGState()
    } else {
        // Vector fallback: two clean rounded speaker cabinets with woofer/tweeter drivers
        cg.saveGState()
        cg.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.95])!)
        let spkW = iconRect.width * 0.22
        let spkH = iconRect.height * 0.46
        let leftSpk = CGRect(x: iconRect.midX - spkW * 1.18, y: iconRect.midY - spkH * 0.5, width: spkW, height: spkH)
        let rightSpk = CGRect(x: iconRect.midX + spkW * 0.18, y: iconRect.midY - spkH * 0.5, width: spkW, height: spkH)
        cg.addPath(CGPath(roundedRect: leftSpk, cornerWidth: spkW * 0.22, cornerHeight: spkW * 0.22, transform: nil))
        cg.addPath(CGPath(roundedRect: rightSpk, cornerWidth: spkW * 0.22, cornerHeight: spkW * 0.22, transform: nil))
        cg.fillPath()
        cg.restoreGState()
    }

    cg.restoreGState() // End squircle clip

    // 4. Crisp subtle inner glass border
    cg.saveGState()
    let strokeWidth = max(1.0, size * 0.0045)
    let borderRect = iconRect.insetBy(dx: strokeWidth * 0.5, dy: strokeWidth * 0.5)
    let borderPath = CGPath(
        roundedRect: borderRect,
        cornerWidth: max(0.0, cornerRadius - strokeWidth * 0.5),
        cornerHeight: max(0.0, cornerRadius - strokeWidth * 0.5),
        transform: nil
    )
    cg.addPath(borderPath)
    cg.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.22])!)
    cg.setLineWidth(strokeWidth)
    cg.strokePath()
    cg.restoreGState()

    return rep.representation(using: .png, properties: [:])
}

// MARK: - Iconset Assembly & iconutil

func generateICNS(at outputURL: URL) -> Int32 {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent(
        "MeshAudioIcon-\(UUID().uuidString)",
        isDirectory: true
    )
    let iconsetURL = tempRoot.appendingPathComponent("AppIcon.iconset", isDirectory: true)

    defer {
        try? fm.removeItem(at: tempRoot)
    }

    do {
        try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    } catch {
        fputs("Failed to create directories: \(error)\n", stderr)
        return 1
    }

    let iconSpecs: [(filename: String, pixels: Int)] = [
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

    for spec in iconSpecs {
        guard let pngData = drawMeshAudioIcon(pixelSize: spec.pixels) else {
            fputs("Failed to render icon at \(spec.pixels)x\(spec.pixels)\n", stderr)
            return 1
        }
        let fileURL = iconsetURL.appendingPathComponent(spec.filename)
        do {
            try pngData.write(to: fileURL)
        } catch {
            fputs("Failed to write \(spec.filename): \(error)\n", stderr)
            return 1
        }
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    process.arguments = ["-c", "icns", "-o", outputURL.path, iconsetURL.path]

    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        fputs("Failed to launch iconutil: \(error)\n", stderr)
        return 1
    }

    guard process.terminationStatus == 0 else {
        fputs("iconutil exited with status \(process.terminationStatus)\n", stderr)
        return 1
    }

    print("Generated icon: \(outputURL.path)")
    return 0
}

exit(generateICNS(at: outputURL))
