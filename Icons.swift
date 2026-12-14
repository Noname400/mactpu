// Render original artwork with Core Graphics; no external asset dependencies.
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    let rgb = [16, 8, 0].map { CGFloat((hex >> $0) & 255) / 255 }
    return CGColor(colorSpace: space, components: rgb + [alpha])!
}

func draw(_ size: Int, menu: Bool) -> CGImage {
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / (menu ? 766 : 1024)
    c.translateBy(x: CGFloat(size)/2, y: CGFloat(size)/2)
    c.scaleBy(x: scale, y: scale)
    let small = size <= 32
    func circle(_ r: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2*r, height: 2*r), transform: nil)
    }
    func fill(_ path: CGPath, _ colors: [CGColor], _ start: CGPoint = .zero, _ end: CGPoint = .zero) {
        c.saveGState(); defer { c.restoreGState() }
        c.addPath(path)
        if colors.count == 1 { c.setFillColor(colors[0]); c.fillPath(); return }
        c.clip()
        let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
        c.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    if !menu {
        let tile = CGPath(roundedRect: CGRect(x: -412, y: -412, width: 824, height: 824), cornerWidth: 188, cornerHeight: 188, transform: nil)
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -14*scale), blur: 25*scale, color: color(0x05132c, 0.36))
        fill(tile, [color(0x0a172b)])
        c.restoreGState()
        fill(tile, [color(0x35597a), color(0x122c48), color(0x070e20)], CGPoint(x: -180, y: 430), CGPoint(x: 170, y: -380))
        if !small {
            c.addPath(tile); c.setStrokeColor(color(0xaddfff, 0.45)); c.setLineWidth(4); c.strokePath()
            fill(circle(361), [color(0x061124), color(0x5e8baa)], CGPoint(x: 0, y: 180), CGPoint(x: 0, y: -380))
            fill(circle(355), [color(0x051122), color(0x133155)], CGPoint(x: 0, y: 300), CGPoint(x: 0, y: -330))
        }
    }
    let blade = CGMutablePath()
    blade.move(to: CGPoint(x: -38, y: 92))
    blade.addCurve(to: CGPoint(x: 74, y: 316), control1: CGPoint(x: -52, y: 222), control2: CGPoint(x: -10, y: 331))
    blade.addCurve(to: CGPoint(x: 233, y: 198), control1: CGPoint(x: 156, y: 301), control2: CGPoint(x: 215, y: 238))
    blade.addCurve(to: CGPoint(x: 193, y: 159), control1: CGPoint(x: 249, y: 161), control2: CGPoint(x: 224, y: 149))
    blade.addCurve(to: CGPoint(x: 39, y: 92), control1: CGPoint(x: 131, y: 177), control2: CGPoint(x: 72, y: 142))
    blade.addQuadCurve(to: CGPoint(x: -38, y: 92), control: CGPoint(x: 0, y: 108))
    blade.closeSubpath()
    for _ in 0..<5 {
        fill(blade, menu ? [color(0)] : [color(0x2875f2), color(0x14c9ed), color(0x67f6ef), color(0xe2ffff)], CGPoint(x: 10, y: 78), CGPoint(x: 105, y: 325))
        if !menu && !small {
            c.addPath(blade); c.setStrokeColor(color(0xe3feff, 0.52)); c.setLineWidth(3); c.strokePath()
        }
        c.rotate(by: 2 * .pi / 5)
    }
    fill(circle(menu ? 66 : 73), menu ? [color(0)] : [color(0xfff3ad), color(0xffae45), color(0xff5736)], CGPoint(x: -30, y: 67), CGPoint(x: 24, y: -70))
    return c.makeImage()!
}

for base in [16, 32, 128, 256, 512, 18] {
    for factor in [1, 2] {
        let name = base == 18 ? "FanTemplate" : "AppIcon.iconset/icon_\(base)x\(base)"
        let file = output.appendingPathComponent(name + (factor == 1 ? "" : "@2x") + ".png")
        let rep = NSBitmapImageRep(cgImage: draw(base * factor, menu: base == 18))
        rep.size = NSSize(width: base, height: base)
        try rep.representation(using: .png, properties: [:])!.write(to: file)
    }
}
