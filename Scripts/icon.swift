// Reproducible vector Donet icon; run from the repository root.
import AppKit
import ImageIO
import UniformTypeIdentifiers

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ value: Int) -> CGColor {
    CGColor(colorSpace: space, components: [Double((value >> 16) & 255) / 255,
        Double((value >> 8) & 255) / 255, Double(value & 255) / 255, 1])!
}
func paint(_ context: CGContext, pixels: Int) {
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: -scale)
    context.translateBy(x: 0, y: -1024)
    // Geometric, high-contrast D: no raster art, font dependency or animation.
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 184, cornerHeight: 184, transform: nil)
    context.addPath(tile); context.setFillColor(color(0x23292F)); context.fillPath()
    let outline = CGPath(roundedRect: CGRect(x: 105, y: 105, width: 814, height: 814),
                         cornerWidth: 178, cornerHeight: 178, transform: nil)
    context.addPath(outline); context.setStrokeColor(color(0x3B4650)); context.setLineWidth(max(4.5, 1024 / CGFloat(pixels) * 0.55)); context.strokePath()
    let d = CGMutablePath()
    d.move(to: .init(x: 294, y: 285)); d.addLine(to: .init(x: 471, y: 285))
    d.addQuadCurve(to: .init(x: 741, y: 512), control: .init(x: 741, y: 285))
    d.addQuadCurve(to: .init(x: 471, y: 739), control: .init(x: 741, y: 739))
    d.addLine(to: .init(x: 294, y: 739)); d.closeSubpath()
    d.move(to: .init(x: 397, y: 388)); d.addLine(to: .init(x: 470, y: 388))
    d.addQuadCurve(to: .init(x: 634, y: 512), control: .init(x: 634, y: 388))
    d.addQuadCurve(to: .init(x: 470, y: 636), control: .init(x: 634, y: 636))
    d.addLine(to: .init(x: 397, y: 636)); d.closeSubpath()
    context.addPath(d); context.setFillColor(color(0xF3F2EA)); context.fillPath(using: .evenOdd)
    // Quiet blue accent balances the deliberately offset monogram.
    if pixels >= 32 {
        let accent = CGPath(roundedRect: CGRect(x: 690, y: 721, width: 58, height: 58), cornerWidth: 16, cornerHeight: 16, transform: nil)
        context.addPath(accent); context.setFillColor(color(0x6A9DC3)); context.fillPath()
    }
}
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let iconset = root.appendingPathComponent(".build/Donet.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    for factor in 1...2 {
        let size = pt * factor
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        paint(context, pixels: size)
        let file = "icon_\(pt)x\(pt)" + (factor == 2 ? "@2x.png" : ".png")
        let output = CGImageDestinationCreateWithURL(iconset.appendingPathComponent(file) as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(output, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(output))
    }
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", "-o", root.appendingPathComponent("Resources/Donet.icns").path, iconset.path]
try iconutil.run(); iconutil.waitUntilExit(); exit(iconutil.terminationStatus)
