#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

/// 生成 BarKit macOS 应用图标（Resources/AppIcon.icns）。
/// 遵循 macOS 图标网格规范：1024×1024 画布内居中 824×824 圆角方框，
/// 顶部呈现抽象菜单栏条与状态点，主体为 2×2 模块化网格，寓意 BarKit 多模块菜单栏工具箱。

func renderIcon(pixelSize: Int) throws -> Data {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "BarKitIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建位图上下文"])
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let scale = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    // 1. 主体圆角方框（Apple macOS 图标规范：100pt 边距，824×824 主体）
    let bodyRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyRadius: CGFloat = 186
    let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: bodyRadius, cornerHeight: bodyRadius, transform: nil)

    // 柔和外投影
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: CGColor(red: 0, green: 0.06, blue: 0.18, alpha: 0.34))
    ctx.addPath(bodyPath)
    ctx.setFillColor(CGColor(red: 0.08, green: 0.24, blue: 0.62, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 裁剪到主体区域绘制渐变与内容
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()

    // 主背景渐变（深邃蓝 → 亮蔚蓝）
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        CGColor(red: 0.07, green: 0.16, blue: 0.42, alpha: 1.0),
        CGColor(red: 0.11, green: 0.38, blue: 0.85, alpha: 1.0),
        CGColor(red: 0.16, green: 0.56, blue: 0.98, alpha: 1.0),
    ] as CFArray
    if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.58, 1.0]) {
        ctx.drawLinearGradient(
            bgGradient,
            start: CGPoint(x: 512, y: 100),
            end: CGPoint(x: 512, y: 924),
            options: []
        )
    }

    // 左上角柔和径向高光
    let glowColors = [
        CGColor(red: 0.45, green: 0.85, blue: 1.0, alpha: 0.30),
        CGColor(red: 0.45, green: 0.85, blue: 1.0, alpha: 0.0),
    ] as CFArray
    if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        ctx.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: 310, y: 800),
            startRadius: 0,
            endCenter: CGPoint(x: 310, y: 800),
            endRadius: 520,
            options: []
        )
    }

    // 2. 顶部菜单栏横条（象征 macOS MenuBar）
    let barRect = CGRect(x: 196, y: 734, width: 632, height: 84)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: 42, cornerHeight: 42, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: CGColor(red: 0.02, green: 0.08, blue: 0.24, alpha: 0.22))
    ctx.addPath(barPath)
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.addPath(barPath)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.35))
    ctx.setLineWidth(3)
    ctx.strokePath()

    // 菜单栏左侧药丸条
    let pillRect = CGRect(x: 238, y: 762, width: 176, height: 28)
    ctx.addPath(CGPath(roundedRect: pillRect, cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.82))
    ctx.fillPath()

    // 菜单栏右侧三个模块状态灯（绿 / 青白 / 琥珀）
    let dots: [(CGFloat, CGColor)] = [
        (694, CGColor(red: 0.28, green: 0.90, blue: 0.56, alpha: 1.0)),
        (742, CGColor(red: 0.52, green: 0.88, blue: 1.0, alpha: 1.0)),
        (790, CGColor(red: 1.0, green: 0.80, blue: 0.28, alpha: 1.0)),
    ]
    for (cx, color) in dots {
        let dotRect = CGRect(x: cx - 15, y: 761, width: 30, height: 30)
        ctx.setFillColor(color)
        ctx.fillEllipse(in: dotRect)
    }

    // 3. 主体 2×2 模块网格（象征多合一插件工具箱）
    let tileSize: CGFloat = 216
    let gap: CGFloat = 46
    let gridWidth = tileSize * 2 + gap
    let startX = (1024 - gridWidth) / 2
    let bottomY: CGFloat = 204
    let topY: CGFloat = bottomY + tileSize + gap

    let tiles: [(CGRect, Bool)] = [
        (CGRect(x: startX, y: topY, width: tileSize, height: tileSize), false),
        (CGRect(x: startX + tileSize + gap, y: topY, width: tileSize, height: tileSize), true),
        (CGRect(x: startX, y: bottomY, width: tileSize, height: tileSize), false),
        (CGRect(x: startX + tileSize + gap, y: bottomY, width: tileSize, height: tileSize), false),
    ]

    for (rect, isAccent) in tiles {
        let tilePath = CGPath(roundedRect: rect, cornerWidth: 52, cornerHeight: 52, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 24, color: CGColor(red: 0.02, green: 0.08, blue: 0.24, alpha: 0.26))
        ctx.addPath(tilePath)
        if isAccent {
            ctx.setFillColor(CGColor(red: 0.30, green: 0.90, blue: 0.72, alpha: 1.0))
        } else {
            ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.94))
        }
        ctx.fillPath()
        ctx.restoreGState()

        if isAccent {
            ctx.saveGState()
            ctx.addPath(tilePath)
            ctx.clip()
            let accentColors = [
                CGColor(red: 0.14, green: 0.76, blue: 0.68, alpha: 1.0),
                CGColor(red: 0.44, green: 0.96, blue: 0.80, alpha: 1.0),
            ] as CFArray
            if let grad = CGGradient(colorsSpace: colorSpace, colors: accentColors, locations: [0.0, 1.0]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: rect.minX, y: rect.minY),
                    end: CGPoint(x: rect.maxX, y: rect.maxY),
                    options: []
                )
            }
            ctx.restoreGState()
        }
    }

    // 4. 细微内高光描边
    ctx.addPath(bodyPath)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.28))
    ctx.setLineWidth(6)
    ctx.strokePath()

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "BarKitIcon", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法编码 PNG"])
    }
    return data
}

/// 直接打包标准 Apple ICNS 二进制容器（嵌入 PNG 块，支持 macOS 全分辨率与 Retina 显示）。
func buildICNS(entries: [(ostype: String, png: Data)]) -> Data {
    var body = Data()
    for (ostype, png) in entries {
        var typeBytes = Array(ostype.utf8)
        precondition(typeBytes.count == 4)
        body.append(&typeBytes, count: 4)
        var chunkLen = UInt32(8 + png.count).bigEndian
        withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
        body.append(png)
    }
    var icns = Data("icns".utf8)
    var totalLen = UInt32(8 + body.count).bigEndian
    withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
    icns.append(body)
    return icns
}

let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let resourcesDir = repoRoot.appendingPathComponent("Resources", isDirectory: true)
try FileManager.default.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

let specs: [(ostype: String, px: Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("ic11", 32),
    ("icp6", 64),
    ("ic12", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic13", 256),
    ("ic09", 512),
    ("ic14", 512),
    ("ic10", 1024),
]

var cache: [Int: Data] = [:]
var entries: [(String, Data)] = []
for (ostype, px) in specs {
    let png: Data
    if let existing = cache[px] {
        png = existing
    } else {
        png = try renderIcon(pixelSize: px)
        cache[px] = png
    }
    entries.append((ostype, png))
}

let outputICNS = resourcesDir.appendingPathComponent("AppIcon.icns")
try buildICNS(entries: entries).write(to: outputICNS)

if let preview = cache[512] {
    try preview.write(to: URL(fileURLWithPath: "/tmp/barkit_icon_preview.png"))
}
print("✅ 已生成 \(outputICNS.path)")
