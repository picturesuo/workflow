// Draws WorkFlow's icon from the ribbon W artwork: every AppIcon.iconset image
// at its own pixel size, the README preview, and the menu bar template PDF.
//
// Usage: swift Scripts/WorkFlowIcon.swift <artwork png> <iconset dir> <preview png> <tray pdf>
// Scripts/generate-icon.sh runs it and packs the iconset into AppIcon.icns.

import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The ivory ribbon W, lifted from `Resources/WorkFlowRibbonW.png`, the
/// original artwork: an ivory W on a charcoal rounded square, 1254 px. Only
/// the W is taken; each output draws its own tile around it, so the tile can
/// follow Apple's icon grid while the W keeps the artwork's shape, size on its
/// tile, and place.
struct RibbonMark {
    /// The W's coverage, 0 to 255 per artwork pixel, cropped to `crop`.
    private let coverage: [UInt8]
    /// The crop of the artwork that holds the W with its soft edges, in
    /// artwork pixels with y pointing down.
    private let crop: CGRect
    /// The W's bounding box (pixels at least half covered), same coordinates.
    let box: CGRect
    /// The W's width as a share of the artwork tile's width.
    let widthInTile: CGFloat
    /// How far the W's middle sits below the tile's middle, as a share of the
    /// tile's height. The artwork sets the W slightly low.
    let dropInTile: CGFloat

    /// The artwork's two colors, which are BrandPalette's ivory and charcoal.
    /// A pixel's coverage is where its gray level falls between them, so the
    /// artwork's antialiased edges carry over as partial coverage.
    private static let charcoalLevel: CGFloat = 24
    private static let ivoryLevel: CGFloat = (250 + 244 + 231) / 3.0

    init(artwork url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            FileHandle.standardError.write(Data("Unable to read \(url.path)\n".utf8))
            exit(1)
        }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }

        // Rows in `pixels` run top to bottom, so y points down.
        var full = [UInt8](repeating: 0, count: width * height)
        var tile = (minX: Int.max, maxX: Int.min, minY: Int.max, maxY: Int.min)
        var mark = tile
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let alpha = pixels[i + 3]
                if alpha > 127 {
                    tile = (min(tile.minX, x), max(tile.maxX, x), min(tile.minY, y), max(tile.maxY, y))
                }
                // The tile's own antialiased rim is charcoal over transparency,
                // never part of the W.
                guard alpha > 230 else { continue }
                let level = (CGFloat(pixels[i]) + CGFloat(pixels[i + 1]) + CGFloat(pixels[i + 2])) / 3
                let share = min(max((level - Self.charcoalLevel) / (Self.ivoryLevel - Self.charcoalLevel), 0), 1)
                full[y * width + x] = UInt8((share * 255).rounded())
                if share >= 0.5 {
                    mark = (min(mark.minX, x), max(mark.maxX, x), min(mark.minY, y), max(mark.maxY, y))
                }
            }
        }
        box = CGRect(x: mark.minX, y: mark.minY, width: mark.maxX - mark.minX + 1, height: mark.maxY - mark.minY + 1)
        let tileBox = CGRect(x: tile.minX, y: tile.minY, width: tile.maxX - tile.minX + 1, height: tile.maxY - tile.minY + 1)
        widthInTile = box.width / tileBox.width
        dropInTile = (box.midY - tileBox.midY) / tileBox.height

        // Keep a few pixels around the box for the soft edges.
        crop = box.insetBy(dx: -4, dy: -4).intersection(CGRect(x: 0, y: 0, width: width, height: height))
        var cropped = [UInt8](repeating: 0, count: Int(crop.width * crop.height))
        for y in 0..<Int(crop.height) {
            for x in 0..<Int(crop.width) {
                cropped[y * Int(crop.width) + x] = full[(y + Int(crop.minY)) * width + x + Int(crop.minX)]
            }
        }
        coverage = cropped
    }

    /// The W in one color, its alpha the coverage.
    func image(red: CGFloat, green: CGFloat, blue: CGFloat) -> CGImage {
        let width = Int(crop.width), height = Int(crop.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for (index, value) in coverage.enumerated() {
            let alpha = CGFloat(value) / 255
            pixels[index * 4] = UInt8((red * alpha * 255).rounded())
            pixels[index * 4 + 1] = UInt8((green * alpha * 255).rounded())
            pixels[index * 4 + 2] = UInt8((blue * alpha * 255).rounded())
            pixels[index * 4 + 3] = value
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )!
    }

    /// Draws `image` (from `image(red:green:blue:)`) so the W's bounding box is
    /// `width` wide with its middle at `center`, in a context whose y axis
    /// points up.
    func draw(_ image: CGImage, in context: CGContext, center: CGPoint, width: CGFloat) {
        let scale = width / box.width
        // Image rows run top down and the context's y runs up, so the crop's
        // bottom edge lands (crop.maxY - box.midY) below the center.
        let rect = CGRect(
            x: center.x - (box.midX - crop.minX) * scale,
            y: center.y - (crop.maxY - box.midY) * scale,
            width: crop.width * scale,
            height: crop.height * scale
        )
        context.saveGState()
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        context.restoreGState()
    }
}

/// The app icon on Apple's 1024 px macOS grid: an 824 px charcoal tile with
/// continuous corners, so it matches other Dock icons and the shape macOS 26
/// fits icons to. A thin gray rim keeps the tile apart from dark backgrounds.
/// The W keeps the artwork's width on its tile and its place, a little below
/// the middle.
enum AppIcon {
    static let canvas: CGFloat = 1024
    static let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    static let cornerRadius: CGFloat = 185.4
    static let rimWidth: CGFloat = 3
    /// BrandPalette's charcoal and ivory.
    static let charcoal = CGColor(srgbRed: 24 / 255, green: 24 / 255, blue: 24 / 255, alpha: 1)
    static let rim = CGColor(srgbRed: 40 / 255, green: 40 / 255, blue: 40 / 255, alpha: 1)
    static let ivory = (red: 250 / 255.0, green: 244 / 255.0, blue: 231 / 255.0)

    static func render(pixels: Int, mark: RibbonMark, ink: CGImage) -> CGImage {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.scaleBy(x: CGFloat(pixels) / canvas, y: CGFloat(pixels) / canvas)

        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: tile).cgPath
        context.addPath(shape)
        context.setFillColor(charcoal)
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

        mark.draw(
            ink, in: context,
            center: CGPoint(x: tile.midX, y: tile.midY - mark.dropInTile * tile.height),
            width: mark.widthInTile * tile.width
        )
        return context.makeImage()!
    }
}

/// The menu bar template: the W alone, in black, on a 1536 px page. The app
/// shows it as a 48 pt template image, unscaled, in a square status item, so
/// only a middle square as wide as the menu bar is thick (22 pt, 704 px of the
/// page) shows. The W spans 18 pt, which leaves 2 pt beside its corners.
enum TrayTemplate {
    static let page = CGRect(x: 0, y: 0, width: 1536, height: 1536)
    static let markWidth: CGFloat = 576

    static func write(to url: URL, mark: RibbonMark) {
        var mediaBox = page
        let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil)!
        context.beginPDFPage(nil)
        mark.draw(
            mark.image(red: 0, green: 0, blue: 0), in: context,
            center: CGPoint(x: page.midX, y: page.midY), width: markWidth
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
guard arguments.count == 5 else {
    FileHandle.standardError.write(Data("Usage: WorkFlowIcon.swift <artwork png> <iconset dir> <preview png> <tray pdf>\n".utf8))
    exit(2)
}
let mark = RibbonMark(artwork: URL(fileURLWithPath: arguments[1]))
let ink = mark.image(red: AppIcon.ivory.red, green: AppIcon.ivory.green, blue: AppIcon.ivory.blue)
let iconset = URL(fileURLWithPath: arguments[2], isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
// No 1x image at 16 or 32 pt: iconutil packs those two as ARGB images (ic04,
// ic05), and macOS 26 draws every size it takes from them, 16 to 32 px,
// shrunk inside a light gray frame. Without them it draws those sizes from
// the 32 px and larger PNG images, at full size and with no frame.
for points in [128, 256, 512] {
    writePNG(AppIcon.render(pixels: points, mark: mark, ink: ink), to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
}
for points in [16, 32, 128, 256, 512] {
    writePNG(AppIcon.render(pixels: points * 2, mark: mark, ink: ink), to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
writePNG(AppIcon.render(pixels: 1024, mark: mark, ink: ink), to: URL(fileURLWithPath: arguments[3]))
TrayTemplate.write(to: URL(fileURLWithPath: arguments[4]), mark: mark)
