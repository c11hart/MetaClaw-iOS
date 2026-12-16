// Run with swift scripts/render-icon.swift at the repository root on macOS.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let size = 1024
let canvas = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                       bytesPerRow: 0, space: space,
                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func color(_ hex: Int) -> CGColor {
    let values = [16, 8, 0].map { CGFloat((hex >> $0) & 255) / 255 }
    return CGColor(colorSpace: space, components: values + [1])!
}
func gradient(_ colors: [Int], from start: CGPoint, to end: CGPoint) {
    let gradient = CGGradient(colorsSpace: space, colors: colors.map(color) as CFArray, locations: nil)!
    canvas.drawLinearGradient(gradient, start: start, end: end,
                              options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
let dark = CommandLine.arguments.contains("--dark")
gradient(dark ? [0x112641, 0x09182e, 0x020813] : [0x254b80, 0x122c54, 0x0b1731], from: CGPoint(x: 160, y: 1024), to: CGPoint(x: 830, y: 0))

// A circular speech bubble frames a voice waveform.
let center = CGPoint(x: 512, y: 533)
let bubble = CGMutablePath()
bubble.addArc(center: center, radius: 353, startAngle: -0.58 * .pi,
              endAngle: -0.76 * .pi, clockwise: false)
bubble.addLine(to: CGPoint(x: 218, y: 140))
bubble.addQuadCurve(to: CGPoint(x: 243, y: 118), control: CGPoint(x: 211, y: 105))
bubble.closeSubpath()
bubble.addEllipse(in: CGRect(x: 247, y: 268, width: 530, height: 530))
canvas.saveGState()
canvas.addPath(bubble)
canvas.clip(using: .evenOdd)
gradient(dark ? [0xe4f3ff, 0x91b6ec] : [0xffffff, 0xc5e2ff], from: CGPoint(x: 410, y: 740), to: CGPoint(x: 710, y: 96))
canvas.restoreGState()

let waveform = CGMutablePath()
for (i, height) in [92, 194, 328, 228, 116].enumerated() {
    let bounds = CGRect(x: 320 + 82 * i, y: 533 - height / 2, width: 56, height: height)
    waveform.addRoundedRect(in: bounds, cornerWidth: 28, cornerHeight: 28)
}
canvas.addPath(waveform)
canvas.clip()
gradient([0xffb38b, 0xff6659], from: CGPoint(x: 428, y: 690), to: CGPoint(x: 530, y: 395))

let image = canvas.makeImage()!
// ImageIO can append EXIF, even for an entirely new canvas. Keep only
// the pixel, color and structural chunks for a predictable public asset.
let encoded = NSMutableData()
let output = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(output, image, nil)
precondition(CGImageDestinationFinalize(output))
let png = encoded as Data
var asset = Data(png.prefix(8))
var offset = 8
while offset + 12 <= png.count {
    let count = png[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
    let type = String(decoding: png[(offset + 4)..<(offset + 8)], as: UTF8.self)
    let end = offset + count + 12
    if ["IHDR", "sRGB", "gAMA", "cHRM", "IDAT", "IEND"].contains(type) {
        asset.append(png[offset..<end])
    }
    offset = end
}
if dark {
    try asset.write(to: URL(fileURLWithPath: "docs/media/ClawLens-Dark.png"), options: .atomic)
} else {
    for set in ["AppIcon.appiconset", "AppIcon-Display.imageset"] {
        let url = URL(fileURLWithPath: "ClawLens/Assets.xcassets/\(set)/ClawLens.png")
        try asset.write(to: url, options: .atomic)
    }
}
