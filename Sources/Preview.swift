import AppKit
import CoreText

// Both columns start from precisely the same glyph pixels. Do not resize either
// bitmap when drawing at 2x on the target display.
struct TestStrip {
    static let w = 604, h = 328
    static let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    let original: [UInt8]

    init() {
        let w = Self.w, h = Self.h
        var data = [UInt8](repeating: 0, count: w*h*4)
        data.withUnsafeMutableBytes { raw in
            let g = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                              bytesPerRow: w*4, space: Renderer.space, bitmapInfo: Self.flags)!
            g.scaleBy(x: 2, y: 2)
            g.setFillColor(NSColor(white: 0.055, alpha: 1).cgColor)
            g.fill(CGRect(x: 0, y: 0, width: 302, height: 164))
            g.setFillColor(NSColor(white: 0.94, alpha: 1).cgColor)
            g.fill(CGRect(x: 0, y: 0, width: 302, height: 60))
            func line(_ text: String, _ y: CGFloat, _ font: NSFont, _ color: NSColor) {
                g.textPosition = CGPoint(x: 16, y: y)
                let chars = NSAttributedString(string: text, attributes: [.font:font, .foregroundColor:color])
                CTLineDraw(CTLineCreateWithAttributedString(chars), g)
            }
            line("Тонкие линии и мелкий текст", 135, .systemFont(ofSize: 17, weight: .semibold), .white)
            line("Проверь края букв Д, Ш, Ё и цифр.", 109, .systemFont(ofSize: 14), .white)
            line("let pixels = 2048 × 1280", 82, .monospacedSystemFont(ofSize: 13, weight: .regular),
                 NSColor(white: 0.78, alpha: 1))
            line("Съешь ещё этих мягких булок.", 35, .systemFont(ofSize: 15), .black)
            line("Hh  Лл  Йй  0123456789  ≡  +  −", 13, .monospacedSystemFont(ofSize: 12, weight: .medium), .black)
        }
        original = data
    }

    func image(_ bytes: [UInt8]) -> NSImage {
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        let image = CGImage(width: Self.w, height: Self.h, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: Self.w*4, space: Renderer.space, bitmapInfo: CGBitmapInfo(rawValue: Self.flags),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        return NSImage(cgImage: image, size: NSSize(width: 302, height: 164))
    }
}
