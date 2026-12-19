import AppKit

// The same three registration bars as the calibration window, at every macOS icon size.
let dest = URL(fileURLWithPath: CommandLine.arguments[1])
for n in [16, 32, 128, 256, 512] {
    for factor in [1,2] {
        let size = n*factor
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        let g = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = g
        let k = CGFloat(size) / 1024
        g.cgContext.scaleBy(x: k, y: k)
        let base = NSBezierPath(roundedRect: CGRect(x:98, y:98, width:828, height:828), xRadius:190, yRadius:190)
        NSGradient(starting: NSColor(calibratedRed:0.16,green:0.18,blue:0.24,alpha:1),
                   ending: NSColor(calibratedWhite:0.04,alpha:1))!.draw(in:base,angle:-80)
        NSColor(white:0.27,alpha:1).setStroke()
        base.lineWidth = 6
        base.stroke()
        for (i,color) in [NSColor(calibratedRed:1,green:0.42,blue:0.68,alpha:1), NSColor.white,
                           NSColor(calibratedRed:0.30,green:0.94,blue:0.77,alpha:1)].enumerated() {
            color.setFill()
            let rect = CGRect(x: 340 - i*64, y:628 - i*173, width:472, height:114)
            NSBezierPath(roundedRect:rect,xRadius:57,yRadius:57).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = factor == 1 ? "" : "@2x"
        let png = rep.representation(using:.png,properties:[:])!
        try png.write(to:dest.appendingPathComponent("icon_\(n)x\(n)\(suffix).png"))
    }
}
