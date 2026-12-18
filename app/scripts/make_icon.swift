#!/usr/bin/env swift
// Generate Airborne's macOS AppIcon.icns: an aeroplane seen from above, climbing
// up and to the right across a sky gradient tile, with a soft trail behind it.
// The tile follows the macOS icon grid (824 px continuous-corner tile on a
// 1024 px canvas, transparent margin, soft drop shadow). The trail is left out
// at the smallest sizes so the plane stays legible there.
// Usage: swift app/scripts/make_icon.swift [output.icns]
import AppKit
import CoreGraphics
import Foundation

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "app/Resources/AppIcon.icns"

func color(_ hex: UInt32, alpha: CGFloat = 1.0) -> CGColor {
    CGColor(
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        components: [
            CGFloat((hex >> 16) & 0xFF) / 255.0,
            CGFloat((hex >> 8) & 0xFF) / 255.0,
            CGFloat(hex & 0xFF) / 255.0,
            alpha,
        ]
    )!
}

// Rounded rect with continuous (smoothed) corners, built the way design tools
// do corner smoothing: each corner is a short circular arc eased into the
// straight edges by two cubic curves. Coordinates are y-down.
func continuousRoundedRect(_ rect: CGRect, radius r: CGFloat, smoothing xi: CGFloat = 0.6) -> CGPath {
    let deg = CGFloat.pi / 180
    let p = min((1 + xi) * r, min(rect.width, rect.height) / 2)
    let arcMeasure = 90 * (1 - xi) * deg
    let arcSection = sin(arcMeasure / 2) * r * sqrt(2)
    let alpha = (90 * deg - arcMeasure) / 2
    let p3p4 = r * tan(alpha / 2)
    let beta = 45 * xi * deg
    let c = p3p4 * cos(beta)
    let d = c * tan(beta)
    let b = (p - arcSection - c - d) / 3
    let a = 2 * b

    // One corner (top right) in a frame centred on the rect, then rotated
    // a quarter turn at a time for the other three.
    let hw = rect.width / 2
    let hh = rect.height / 2
    let path = CGMutablePath()
    let centre = CGAffineTransform(translationX: rect.midX, y: rect.midY)
    path.move(to: CGPoint(x: -hw + p, y: -hh), transform: centre)
    for k in 0..<4 {
        let t = CGAffineTransform(rotationAngle: CGFloat(k) * .pi / 2).concatenating(centre)
        // Width and height swap on the odd corners.
        let w = k % 2 == 0 ? hw : hh
        let h = k % 2 == 0 ? hh : hw
        path.addLine(to: CGPoint(x: w - p, y: -h), transform: t)
        path.addCurve(
            to: CGPoint(x: w - p + a + b + c, y: -h + d),
            control1: CGPoint(x: w - p + a, y: -h),
            control2: CGPoint(x: w - p + a + b, y: -h),
            transform: t
        )
        path.addArc(
            center: CGPoint(x: w - r, y: -h + r),
            radius: r,
            startAngle: -90 * deg + alpha,
            endAngle: -alpha,
            clockwise: false,
            transform: t
        )
        path.addCurve(
            to: CGPoint(x: w, y: -h + p),
            control1: CGPoint(x: w, y: -h + p - a - b),
            control2: CGPoint(x: w, y: -h + p - a),
            transform: t
        )
    }
    path.closeSubpath()
    return path
}

// The aeroplane's outline: the same one the pointer companion uses (PlaneShape in
// app/Sources/FreefallClient/UI/BuddyViews.swift). One side, from the nose back to the
// tail: u along the body, v out along the wing, c a curve's control point.
let planeSide: [(u: CGFloat, v: CGFloat, c: (u: CGFloat, v: CGFloat)?)] = [
    (5.4, 2.7, (1.2, 2.7)),  // rounded nose
    (13.0, 2.8, nil),  // body
    (20.4, 9.8, nil),  // wing, front edge
    (23.2, 9.5, (22.6, 11.4)),  // wing tip
    (22.4, 2.8, nil),  // wing, back edge
    (26.0, 2.1, nil),  // rear body
    (28.2, 4.9, nil),  // tail, front edge
    (29.7, 4.7, (29.5, 5.8)),  // tail tip
    (29.0, 0, nil),  // tail, back edge
]
let planeLength: CGFloat = 29.7

/// The outline with the nose at (1, 0) and the tail at (-1, 0). `half` keeps one wing's side only.
func planePath(_ t: CGAffineTransform, half: Bool = false) -> CGPath {
    func p(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
        CGPoint(x: 1 - 2 * u / planeLength, y: 2 * v / planeLength).applying(t)
    }
    let path = CGMutablePath()
    path.move(to: p(0, 0))
    for a in planeSide {
        if let c = a.c { path.addQuadCurve(to: p(a.u, a.v), control: p(c.u, c.v)) } else { path.addLine(to: p(a.u, a.v)) }
    }
    if !half {
        for i in planeSide.indices.reversed() {
            let to = i == 0 ? p(0, 0) : p(planeSide[i - 1].u, -planeSide[i - 1].v)
            if let c = planeSide[i].c { path.addQuadCurve(to: to, control: p(c.u, -c.v)) } else { path.addLine(to: to) }
        }
    }
    path.closeSubpath()
    return path
}

func drawIcon(size px: Int) -> NSBitmapImageRep {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!

    // Flip to a top-left origin so the geometry below reads y-down.
    ctx.translateBy(x: 0, y: s)
    ctx.scaleBy(x: 1, y: -1)

    // macOS icon grid: 824/1024 tile, corner radius 185/1024.
    let u = s / 1024.0
    let box = CGRect(x: 100 * u, y: 100 * u, width: 824 * u, height: 824 * u)
    let tile = continuousRoundedRect(box, radius: 185 * u)

    // Soft drop shadow under the tile (the shadow offset is in device space, y-up).
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * u), blur: 28 * u, color: color(0x000000, alpha: 0.30))
    ctx.addPath(tile)
    ctx.setFillColor(color(0x1257C7))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()

    // Sky: deep blue at the bottom left to light cyan at the top right.
    let sky = CGGradient(
        colorsSpace: cs,
        colors: [color(0x0B2F7A), color(0x1C6FDB), color(0x5CCBF6)] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        sky,
        start: CGPoint(x: box.minX, y: box.maxY),
        end: CGPoint(x: box.maxX, y: box.minY),
        options: []
    )

    // The aeroplane, modelled nose along +x, then rotated to climb up and right.
    let heading: CGFloat = 38 * .pi / 180
    // At 16 and 32 px the plane is drawn larger and the trail, shadow and cockpit
    // are left out, so it keeps a clear silhouette.
    let small = px <= 32
    let span = (px <= 16 ? 335 : small ? 318 : 290) * u
    let anchor = small ? CGPoint(x: 512 * u, y: 512 * u) : CGPoint(x: 548 * u, y: 486 * u)
    let planeT = CGAffineTransform(scaleX: span, y: span)
        .concatenating(CGAffineTransform(rotationAngle: -heading))
        .concatenating(CGAffineTransform(translationX: anchor.x, y: anchor.y))
    let outline = planePath(planeT)

    // Trail: a soft arc rising from the lower left into the tail, fading out.
    if !small {
        // It meets the tail along the plane's heading, so plane and trail
        // read as one climbing line.
        let tail = CGPoint(x: -0.93, y: 0).applying(planeT)
        let lead = 240 * u
        let start = CGPoint(x: 150 * u, y: 800 * u)
        let trail = CGMutablePath()
        trail.move(to: start)
        trail.addQuadCurve(
            to: tail,
            control: CGPoint(x: tail.x - lead * cos(heading), y: tail.y + lead * sin(heading))
        )
        ctx.saveGState()
        ctx.addPath(trail)
        ctx.setLineWidth(24 * u)
        ctx.setLineCap(.round)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let fade = CGGradient(
            colorsSpace: cs,
            colors: [color(0xFFFFFF, alpha: 0.0), color(0xFFFFFF, alpha: 0.45)] as CFArray,
            locations: [0.0, 1.0]
        )!
        ctx.drawLinearGradient(fade, start: start, end: tail, options: [])
        ctx.restoreGState()
    }

    // Soft shadow under the plane to lift it off the sky.
    if !small {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -14 * u), blur: 30 * u, color: color(0x061C4D, alpha: 0.35))
        ctx.addPath(outline)
        ctx.setFillColor(color(0xFFFFFF))
        ctx.fillPath()
        ctx.restoreGState()
    }

    ctx.addPath(outline)
    ctx.setFillColor(color(0xFFFFFF))
    ctx.fillPath()

    if !small {
        // The lower side sits in light shade, which gives the body some depth.
        ctx.addPath(planePath(planeT, half: true))
        ctx.setFillColor(color(0xDCE8F9))
        ctx.fillPath()

        // The cockpit window, just behind the nose.
        ctx.addPath(CGPath(ellipseIn: CGRect(x: 0.36, y: -0.07, width: 0.30, height: 0.14), transform: [planeT]))
        ctx.setFillColor(color(0x1C6FDB))
        ctx.fillPath()
    }

    ctx.restoreGState()  // unclip tile
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let fm = FileManager.default
let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Airborne-\(ProcessInfo.processInfo.processIdentifier).iconset")
try? fm.removeItem(at: tmpDir)
try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)

// iconset names: icon_<pt>x<pt>.png and the 2x variant with an "@2x" suffix.
let specs: [(String, Int)] = [16, 32, 128, 256, 512].flatMap { pt in
    [1, 2].map { scale in ("icon_\(pt)x\(pt)\(scale == 2 ? "@" + "2x" : "").png", pt * scale) }
}

for (name, px) in specs {
    let rep = drawIcon(size: px)
    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: tmpDir.appendingPathComponent(name))
}

let outURL = URL(fileURLWithPath: outPath)
try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", tmpDir.path, "-o", outURL.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(1)
}

// Keep a 512px preview copy only if AIRBORNE_ICON_PREVIEW is set.
if let preview = ProcessInfo.processInfo.environment["AIRBORNE_ICON_PREVIEW"], !preview.isEmpty {
    try? fm.removeItem(atPath: preview)
    try fm.copyItem(at: tmpDir.appendingPathComponent("icon_512x512.png"), to: URL(fileURLWithPath: preview))
}

try? fm.removeItem(at: tmpDir)
print("wrote \(outURL.path)")
