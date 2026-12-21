import AppKit
import CoreText

// Both samples use the same glyphs at the target's backing scale. The default
// 2x dimensions remain available to the standalone renderer checks.
struct TestStrip {
    static let size = NSSize(width: 302, height: 164)
    static let w = Int(size.width) * 2, h = Int(size.height) * 2
    static let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    let pixelWidth: Int
    let pixelHeight: Int
    let original: [UInt8]

    init(scale: CGFloat = 2) {
        let w = Int((Self.size.width * scale).rounded())
        let h = Int((Self.size.height * scale).rounded())
        pixelWidth = w
        pixelHeight = h
        var data = [UInt8](repeating: 0, count: w*h*4)
        data.withUnsafeMutableBytes { raw in
            let g = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                              bytesPerRow: w*4, space: Renderer.space, bitmapInfo: Self.flags)!
            g.scaleBy(x: CGFloat(w) / Self.size.width, y: CGFloat(h) / Self.size.height)
            g.setFillColor(NSColor(white: 0.055, alpha: 1).cgColor)
            g.fill(CGRect(x: 0, y: 0, width: 302, height: 164))
            g.setFillColor(NSColor(white: 0.94, alpha: 1).cgColor)
            g.fill(CGRect(x: 0, y: 0, width: 302, height: 60))
            func line(_ text: String, _ y: CGFloat, _ font: NSFont, _ color: NSColor) {
                g.textPosition = CGPoint(x: 16, y: y)
                let chars = NSAttributedString(string: text, attributes: [.font:font, .foregroundColor:color])
                CTLineDraw(CTLineCreateWithAttributedString(chars), g)
            }
            line("Thin lines and small text", 135, .systemFont(ofSize: 17, weight: .semibold), .white)
            line("Check the edges of E, H and 808.", 109, .systemFont(ofSize: 14), .white)
            line("let width = 16 * 90  // 0O1lI", 82, .monospacedSystemFont(ofSize: 13, weight: .regular),
                 NSColor(white: 0.78, alpha: 1))
            line("The quick brown fox jumps high.", 35, .systemFont(ofSize: 15), .black)
            line("Hh  Ee  Ff  0123456789  ≡  +  −", 13, .monospacedSystemFont(ofSize: 12, weight: .medium), .black)
        }
        original = data
    }

    func image(_ bytes: [UInt8]) -> NSImage {
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        let image = CGImage(width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: pixelWidth*4, space: Renderer.space, bitmapInfo: CGBitmapInfo(rawValue: Self.flags),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        return NSImage(cgImage: image, size: Self.size)
    }
}
