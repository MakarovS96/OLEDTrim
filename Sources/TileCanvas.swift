import QuartzCore
import IOSurface

// Geometry is independent of the GPU output. Compute it on the capture
// queue while Metal writes the tiles, without touching any live CALayer.
struct Placement {
    let index: Int
    let frame: CGRect
    let image: IOSurfaceRef?

    init(_ patch: TilePatch, on target: Target) {
        index = patch.index
        image = patch.surface
        let scale = target.scale
        frame = CGRect(x: CGFloat(patch.x) / scale,
                       y: target.frame.height - CGFloat(patch.y + patch.height) / scale,
                       width: CGFloat(patch.width) / scale, height: CGFloat(patch.height) / scale)
    }
}

final class TileCanvas {
    private struct Visible {
        let layer: CALayer
        let frame: CGRect
        let image: IOSurfaceRef
    }

    private let root: CALayer
    private let scale: CGFloat
    private var visible: [Int: Visible] = [:]

    init(_ root: CALayer, scale: CGFloat) {
        self.root = root
        self.scale = scale
    }

    @MainActor func clear() {
        // Each feed has its own root. Never recycle a retired feed's images.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.sublayers = nil
        visible.removeAll()
        CATransaction.commit()
    }

    @MainActor func apply(_ updates: [Placement], pool: TilePool) {
        guard !updates.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var retired: [IOSurfaceRef] = []
        for update in updates {
            let old = visible[update.index]
            if let old, retired.count < TilePool.countLimit { retired.append(old.image) }
            guard let image = update.image else {
                visible.removeValue(forKey: update.index)?.layer.removeFromSuperlayer()
                continue
            }
            let tile = old?.layer ?? CALayer()
            if old == nil {
                tile.contentsScale = scale
                tile.magnificationFilter = .nearest
                tile.minificationFilter = .nearest
                root.addSublayer(tile)
            }
            if old?.frame != update.frame { tile.frame = update.frame }
            tile.contents = image
            visible[update.index] = Visible(layer: tile, frame: update.frame, image: image)
        }
        if !retired.isEmpty {
            CATransaction.setCompletionBlock { [weak pool, retired] in pool?.recycle(retired) }
        }
        CATransaction.commit()
    }
}
