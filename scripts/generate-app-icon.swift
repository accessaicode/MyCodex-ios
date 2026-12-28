import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Original, deterministic vector artwork. Run from the repository root.
let size = 1024
let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
    bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
let colors = [CGColor(red: 0.08, green: 0.16, blue: 0.26, alpha: 1),
              CGColor(red: 0.03, green: 0.07, blue: 0.14, alpha: 1)] as CFArray
let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size), end: .zero, options: [])
func stroke(_ points: [CGPoint], color: CGColor, width: CGFloat) {
    context.beginPath(); context.move(to: points[0])
    for point in points.dropFirst() { context.addLine(to: point) }
    context.setLineWidth(width); context.setLineCap(.round); context.setLineJoin(.round)
    context.setStrokeColor(color); context.strokePath()
}
let white = CGColor(red: 0.94, green: 0.98, blue: 1, alpha: 1)
stroke([CGPoint(x: 346, y: 690), CGPoint(x: 174, y: 512), CGPoint(x: 346, y: 334)], color: white, width: 60)
stroke([CGPoint(x: 678, y: 690), CGPoint(x: 850, y: 512), CGPoint(x: 678, y: 334)], color: white, width: 60)
stroke([CGPoint(x: 562, y: 726), CGPoint(x: 462, y: 298)], color: CGColor(red: 0.35, green: 0.88, blue: 0.78, alpha: 1), width: 66)
let output = URL(fileURLWithPath: "MyCodex/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, context.makeImage()!, nil)
guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
