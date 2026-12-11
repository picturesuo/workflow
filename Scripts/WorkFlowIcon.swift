// Draws WorkFlow's icon from vectors: every AppIcon.iconset image at its own
// pixel size, the README preview, and the menu bar template PDF.
//
// Usage: swift Scripts/WorkFlowIcon.swift <iconset dir> <preview png> <tray pdf>
// Scripts/generate-icon.sh runs it and packs the iconset into AppIcon.icns.

import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The wave W: one stroke with round caps, a flat arm at each end, two valleys
/// and a lower peak, with every turn rounded. Units are thousandths of the
/// mark's width from cap to cap; x runs from -500 to 500 and y points down,
/// with the arms' centerline at 0. The numbers were fitted to the reference
/// artwork (stroke 44 px on an 814 px wide mark) and agree with it to about
/// 1 px at that size.
enum WaveMark {
    static let stroke: CGFloat = 53.5
    static let armEnd: CGFloat = 500 - stroke / 2
    /// Corners of the centerline before rounding, left half; the right half
    /// mirrors it.
    static let shoulder = CGPoint(x: -373.5, y: 0)
    static let valley = CGPoint(x: -202, y: 367)
    static let peak = CGPoint(x: 0, y: -76.5)
    static let shoulderRadius: CGFloat = 80.5
    static let turnRadius: CGFloat = 60

    static var centerline: CGPath {
        let path = CGMutablePath()
        let mirror = { (point: CGPoint) in CGPoint(x: -point.x, y: point.y) }
        path.move(to: CGPoint(x: -armEnd, y: 0))
        path.addArc(tangent1End: shoulder, tangent2End: valley, radius: shoulderRadius)
        path.addArc(tangent1End: valley, tangent2End: peak, radius: turnRadius)
        path.addArc(tangent1End: peak, tangent2End: mirror(valley), radius: turnRadius)
        path.addArc(tangent1End: mirror(valley), tangent2End: mirror(shoulder), radius: turnRadius)
        path.addArc(tangent1End: mirror(shoulder), tangent2End: CGPoint(x: armEnd, y: 0), radius: shoulderRadius)
        path.addLine(to: CGPoint(x: armEnd, y: 0))
        return path
    }

    /// Strokes the mark `width` wide with its bounding box centered on
    /// `center`, in a context whose y axis points down. `minimumLineWidth` is
    /// in the context's units.
    static func draw(in context: CGContext, center: CGPoint, width: CGFloat, color: CGColor, minimumLineWidth: CGFloat = 0) {
        let scale = width / 1000
        let bounds = centerline.boundingBoxOfPath.insetBy(dx: -stroke / 2, dy: -stroke / 2)
        context.saveGState()
        context.translateBy(x: center.x - bounds.midX * scale, y: center.y - bounds.midY * scale)
        context.scaleBy(x: scale, y: scale)
        context.addPath(centerline)
        context.setStrokeColor(color)
        context.setLineWidth(max(stroke, minimumLineWidth / scale))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()
    }
}

/// The app icon on Apple's 1024 px macOS grid: an 824 px black tile with
/// continuous corners, so it matches other Dock icons and the shape macOS 26
/// fits icons to. As in the reference rounded-square artwork, a thin dark gray
/// rim keeps the tile apart from dark backgrounds and the mark spans 71.2% of
/// the tile's width.
enum AppIcon {
    static let canvas: CGFloat = 1024
    static let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    static let cornerRadius: CGFloat = 185.4
    static let rimWidth: CGFloat = 3
    static let markWidth: CGFloat = 0.712 * 824
    static let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
    static let rim = CGColor(srgbRed: 40 / 255, green: 40 / 255, blue: 40 / 255, alpha: 1)
    static let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    static func render(pixels: Int) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.translateBy(x: 0, y: CGFloat(pixels))
        context.scaleBy(x: CGFloat(pixels) / canvas, y: -CGFloat(pixels) / canvas)

        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: tile).cgPath
        context.addPath(shape)
        context.setFillColor(black)
        context.fillPath()
        // An inner rim: stroke twice its width and keep the half inside the tile.
        context.saveGState()
        context.addPath(shape)
        context.clip()
        context.addPath(shape)
        context.setStrokeColor(rim)
        context.setLineWidth(rimWidth * 2)
        context.strokePath()
        context.restoreGState()

        // No image draws the stroke thinner than one pixel, below which it
        // fades to a gray line; at 32 px, the smallest image, the true stroke
        // is just under one pixel.
        WaveMark.draw(
            in: context, center: CGPoint(x: tile.midX, y: tile.midY), width: markWidth, color: white,
            minimumLineWidth: canvas / CGFloat(pixels)
        )
        return context.makeImage()!
    }
}

/// The menu bar template: the mark alone on a 1536 px page. The app shows it
/// as a 48 pt template image, unscaled, in a square status item, so only a
/// middle strip as wide as the menu bar is thick (22 pt, 704 px of the page)
/// shows. The mark spans 20 pt, which keeps its round caps off the edges.
enum TrayTemplate {
    static let page = CGRect(x: 0, y: 0, width: 1536, height: 1536)
    static let markWidth: CGFloat = 640

    static func write(to url: URL) {
        var mediaBox = page
        let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil)!
        context.beginPDFPage(nil)
        context.translateBy(x: 0, y: page.height)
        context.scaleBy(x: 1, y: -1)
        WaveMark.draw(
            in: context, center: CGPoint(x: page.midX, y: page.midY), width: markWidth,
            color: CGColor(gray: 0, alpha: 1)
        )
        context.endPDFPage()
        context.closePDF()
    }
}

func writePNG(_ image: CGImage, to url: URL) {
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        FileHandle.standardError.write(Data("Unable to write \(url.path)\n".utf8))
        exit(1)
    }
}

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("Usage: WorkFlowIcon.swift <iconset dir> <preview png> <tray pdf>\n".utf8))
    exit(2)
}
let iconset = URL(fileURLWithPath: arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
// No 1x image at 16 or 32 pt: iconutil packs those two as ARGB images (ic04,
// ic05), and macOS 26 draws every size it takes from them, 16 to 32 px,
// shrunk inside a light gray frame. Without them it draws those sizes from
// the 32 px and larger PNG images, at full size and with no frame.
for points in [128, 256, 512] {
    writePNG(AppIcon.render(pixels: points), to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
}
for points in [16, 32, 128, 256, 512] {
    writePNG(AppIcon.render(pixels: points * 2), to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
writePNG(AppIcon.render(pixels: 1024), to: URL(fileURLWithPath: arguments[2]))
TrayTemplate.write(to: URL(fileURLWithPath: arguments[3]))
