import AppKit
import QuartzCore

/// Subclass of CAMetalLayer with MoltenVK workarounds:
/// 1. Ignores 1x1 drawableSize changes that MoltenVK can emit during presentation,
///    which otherwise cause flicker or a stuck 1x1 surface.
/// 2. Updates `wantsExtendedDynamicRangeContent` on the main thread without blocking
///    mpv's render thread.
final class MetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.wantsExtendedDynamicRangeContent = newValue
                }
            }
        }
    }
}
