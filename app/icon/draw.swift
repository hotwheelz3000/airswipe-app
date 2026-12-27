// Draws the app's icon, the disk of the main screen (Orb in Runner/Orb.swift):
//   cd icon && swift draw.swift
// The pictures are in git, so this only has to run after a change here.
import AppKit

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ v: UInt32, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: a) }
func gradient(_ colors: [CGColor]) -> CGGradient { CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)! }

func draw(_ name: String, ground: UInt32, disk: [UInt32], light: UInt32) {
    // Without an alpha channel, which iOS doesn't want in an icon.
    let g = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    g.setFillColor(color(ground)); g.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    g.translateBy(x: 0, y: 1024); g.scaleBy(x: 1, y: -1) // y goes down
    let d: CGFloat = 0.7 * 1024, at = (1024 - d) / 2
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: at + x * d, y: at + y * d) }
    g.addEllipse(in: CGRect(x: at, y: at, width: d, height: d)); g.clip()
    g.drawLinearGradient(gradient(disk.map { color($0) }), start: point(0.13, 0.886), end: point(0.814, 0.157), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    g.drawRadialGradient(gradient([0.85, 0.731, 0.425, 0.119, 0].map { color(light, $0) }), startCenter: point(0.87, 0.1), startRadius: 0, endCenter: point(0.87, 0.1), endRadius: 0.54 * d, options: [])
    let png = NSBitmapImageRep(cgImage: g.makeImage()!).representation(using: .png, properties: [:])!
    try! png.write(to: URL(fileURLWithPath: "Assets.xcassets/AppIcon.appiconset/\(name).png"))
}

let disk: [UInt32] = [0xC6E2FF, 0xAED0FF, 0x93BAFF, 0x9FA0F7, 0xCC88C7, 0xFA726E, 0xFF6E37, 0xFF822F, 0xFF9638]
draw("light", ground: 0xFFFFFF, disk: disk, light: 0xFFC252)
draw("dark", ground: 0x0B1417, disk: disk, light: 0xFFC252)
// iOS colors this one itself, by how bright it is.
draw("tinted", ground: 0x000000, disk: [0x707070, 0xFFFFFF], light: 0xFFFFFF)
