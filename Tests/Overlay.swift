import QuartzCore
import Metal

// Only the panel test and the full-frame comparison use a drawable layer.
// Live correction presents individual IOSurface tiles.
extension Renderer {
    @MainActor func makeOverlayLayer() -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.maximumDrawableCount = 2
        layer.framebufferOnly = false
        layer.allowsNextDrawableTimeout = true
        layer.pixelFormat = Self.format
        layer.isOpaque = false
        layer.colorspace = Self.space
        layer.presentsWithTransaction = false
        return layer
    }
}
